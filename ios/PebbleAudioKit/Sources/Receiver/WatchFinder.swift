#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

/// Looks for watches to add, while the person is on the screen that shows them and not otherwise.
///
/// Everything here runs on the central's queue. It never touches a watch that is on the list: those
/// connections belong to their links. See `WatchSearch` for the rules.
final class WatchFinder: NSObject, CBPeripheralDelegate, @unchecked Sendable {
    let found = StateSubject<WatchesToAdd>(WatchesToAdd())
    private(set) var isLooking = false

    private unowned let central: WatchCentral
    private var search = WatchSearch()
    private var peripherals: [UUID: CBPeripheral] = [:]
    /// Watches this connected to and let go of. Their callbacks can still arrive, and must not be
    /// taken for a link's.
    private var letGo: Set<UUID> = []
    /// What the watch being checked has answered so far.
    private var answer = Answer()
    /// Invalidates the timer of a search that has ended.
    private var generation = 0

    private struct Answer {
        var hasAudio: Bool?
        var hardware = WatchHardware()
        var readsLeft = 0
    }

    private static let tickMs = 2_000

    init(central: WatchCentral) {
        self.central = central
    }

    func start() {
        guard !isLooking else { return }
        isLooking = true
        search = WatchSearch()
        peripherals.removeAll()
        if found.value != WatchesToAdd() { found.value = WatchesToAdd() }
        central.log("looking for watches to add")
        generation += 1
        tick(generation)
    }

    /// What was found stays published, so the screen can go on naming it while one is asked.
    func stop() {
        guard isLooking else { return }
        isLooking = false
        generation += 1
        if let id = search.checking?.id { release(id) }
        central.updateScan()
        central.log("stopped looking for watches to add")
    }

    /// Whether a callback about this one is for the finder: it is being checked, or was.
    func isInvolved(with peripheral: CBPeripheral) -> Bool {
        isChecking(peripheral) || letGo.contains(peripheral.identifier)
    }

    private func isChecking(_ peripheral: CBPeripheral) -> Bool {
        isLooking && search.checking?.id == peripheral.identifier
    }

    func saw(_ peripheral: CBPeripheral, _ peer: WatchPeer, _ advertised: WatchHardware?) {
        guard isLooking else { return }
        peripherals[peripheral.identifier] = peripheral
        search.saw(peer, hardware: advertised, atMs: nowMs())
        step()
    }

    // --- one check -----------------------------------------------------------------------------

    func connected(_ peripheral: CBPeripheral) {
        // It came through just as the check was given up.
        guard isChecking(peripheral) else { return release(peripheral.identifier) }
        peripheral.delegate = self
        peripheral.discoverServices([
            AudioCompanionGattIds.serviceUUID.raw,
            AudioCompanionGattIds.deviceInformationServiceUUID.raw,
        ])
    }

    /// Whether it failed to connect, dropped, or was let go: this check is over, with what it had
    /// answered by then.
    func disconnected(_ peripheral: CBPeripheral) {
        letGo.remove(peripheral.identifier)
        finish(peripheral.identifier)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isChecking(peripheral) else { return }
        guard error == nil else { return finish(peripheral.identifier) }
        let services = peripheral.services ?? []
        let hasAudio = services.contains { $0.uuid == AudioCompanionGattIds.serviceUUID }
        answer.hasAudio = hasAudio
        // Which watch it is: one paired to the phone does not advertise, so this is the only way to
        // tell. Asked of one without the audio firmware too, because its model decides which
        // firmware it is offered. None of these reads needs the watch to be paired.
        guard let information = services.first(where: {
            $0.uuid == AudioCompanionGattIds.deviceInformationServiceUUID
        }) else { return finish(peripheral.identifier) }
        peripheral.discoverCharacteristics(Self.identityUUIDs.map(\.raw), for: information)
    }

    private static let identityUUIDs = [
        AudioCompanionGattIds.hardwareRevisionCharacteristicUUID,
        AudioCompanionGattIds.modelNumberCharacteristicUUID,
        AudioCompanionGattIds.serialNumberCharacteristicUUID,
    ]

    func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        guard isChecking(peripheral) else { return }
        let offered = (service.characteristics ?? []).filter { characteristic in
            Self.identityUUIDs.contains { $0 == characteristic.uuid }
        }
        if error == nil, !offered.contains(where: {
            $0.uuid == AudioCompanionGattIds.hardwareRevisionCharacteristicUUID
        }) {
            answer.hardware.note(revision: nil, offersAudio: answer.hasAudio == true)
        }
        answer.readsLeft = offered.count
        guard !offered.isEmpty else { return finish(peripheral.identifier) }
        for characteristic in offered { peripheral.readValue(for: characteristic) }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard isChecking(peripheral) else { return }
        if error == nil {
            let text = WatchHardware.text(characteristic.value.map([UInt8].init) ?? [])
            switch characteristic.uuid {
            case AudioCompanionGattIds.hardwareRevisionCharacteristicUUID:
                answer.hardware.note(revision: text, offersAudio: answer.hasAudio == true)
            case AudioCompanionGattIds.modelNumberCharacteristicUUID:
                if !text.isEmpty { answer.hardware.modelNumber = text }
            default:
                answer.hardware.serialHash = WatchHardware.hash(serial: text)
            }
        }
        answer.readsLeft -= 1
        if answer.readsLeft <= 0 { finish(peripheral.identifier) }
    }

    private func finish(_ id: UUID) {
        guard search.checking?.id == id else { return }
        let answer = answer
        self.answer = Answer()
        release(id)
        search.saw(
            WatchPeer(id: id, serialHash: answer.hardware.serialHash), hardware: answer.hardware,
            atMs: nowMs())
        search.checked(id, hasAudio: answer.hasAudio, atMs: nowMs())
        if let hasAudio = answer.hasAudio {
            central.log("a watch to add \(hasAudio ? "has" : "does not have") the audio service"
                + ((answer.hardware.revision ?? answer.hardware.modelNumber).map { " (\($0))" } ?? ""))
        }
        step()
    }

    /// Drops this app's hold on a watch that was only being checked. The phone's own connection to
    /// it, and any other app's, stay as they are.
    private func release(_ id: UUID) {
        guard let peripheral = peripherals[id], !central.isLinked(peripheral) else { return }
        letGo.insert(id)
        peripheral.delegate = nil
        central.manager?.cancelPeripheralConnection(peripheral)
    }

    // --- pace ----------------------------------------------------------------------------------

    private func tick(_ current: Int) {
        guard isLooking, current == generation else { return }
        if central.manager?.state == .poweredOn {
            // Asked for again each time: a watch paired to the phone does not advertise, so this
            // is the only way one that has just come back shows up.
            let connected = central.connectedWatches()
            for peripheral in connected {
                peripherals[peripheral.identifier] = peripheral
                search.saw(peripheral.peer, atMs: nowMs())
            }
            search.connected(
                Set(connected.map(\.identifier)),
                busy: letGo.union([search.checking?.id].compactMap { $0 }))
            central.updateScan()
            if let late = search.expired(atMs: nowMs()) { finish(late) }
        }
        step()
        central.queue.asyncAfter(deadline: .now() + .milliseconds(Self.tickMs)) { [weak self] in
            self?.tick(current)
        }
    }

    private func step() {
        guard isLooking else { return }
        let known = central.registry.watches.value
        let result = WatchesToAdd.choose(seen: search.seen, known: known)
        if found.value != result { found.value = result }
        guard let manager = central.manager, manager.state == .poweredOn,
            let id = search.next(atMs: nowMs(), known: known), let peripheral = peripherals[id]
        else { return }
        letGo.remove(id)
        answer = Answer()
        manager.connect(peripheral, options: nil)
    }

    private func nowMs() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }
}
#endif
