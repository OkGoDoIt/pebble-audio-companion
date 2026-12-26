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
    /// Invalidates the timer of a search that has ended.
    private var generation = 0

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

    func saw(_ peripheral: CBPeripheral, _ peer: WatchPeer) {
        guard isLooking else { return }
        peripherals[peripheral.identifier] = peripheral
        search.saw(peer, atMs: nowMs())
        step()
    }

    // --- one check -----------------------------------------------------------------------------

    func connected(_ peripheral: CBPeripheral) {
        // It came through just as the check was given up.
        guard isChecking(peripheral) else { return release(peripheral.identifier) }
        peripheral.delegate = self
        peripheral.discoverServices([AudioCompanionGattIds.serviceUUID.raw])
    }

    /// Whether it failed to connect, dropped, or was let go: this check is over, with no answer.
    func disconnected(_ peripheral: CBPeripheral) {
        letGo.remove(peripheral.identifier)
        finish(peripheral.identifier, hasAudio: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isChecking(peripheral) else { return }
        let services = peripheral.services ?? []
        finish(
            peripheral.identifier,
            hasAudio: error == nil
                ? services.contains { $0.uuid == AudioCompanionGattIds.serviceUUID } : nil)
    }

    private func finish(_ id: UUID, hasAudio: Bool?) {
        guard search.checking?.id == id else { return }
        release(id)
        search.checked(id, hasAudio: hasAudio, atMs: nowMs())
        if let hasAudio { central.log("a watch to add \(hasAudio ? "has" : "does not have") the audio service") }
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
            for peripheral in central.connectedWatches() {
                peripherals[peripheral.identifier] = peripheral
                search.saw(peripheral.peer, atMs: nowMs())
            }
            central.updateScan()
            if let late = search.expired(atMs: nowMs()) { finish(late, hasAudio: nil) }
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
        manager.connect(peripheral, options: nil)
    }

    private func nowMs() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }
}
#endif
