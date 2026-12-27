#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation
import SegmentStore

/// The phone's one Core Bluetooth central, shared by a link per watch.
///
/// There can be only one: iOS restores a relaunched app's connections to the central with the
/// matching restore identifier, and hands back all of them at once. So the radio, its state,
/// restoration, scanning, and the sorting of every callback to the link it is about live here.
/// Everything about one watch's connection stays in `CoreBluetoothAudioGattLink`.
public final class WatchCentral: NSObject, @unchecked Sendable {
    public let registry: WatchRegistry
    /// The queue Core Bluetooth delivers on and all link state lives on. It used to be
    /// `DispatchQueue.main`, which put every notification, connect dance and watchdog on the UI
    /// thread — free serialization, paid for in scroll hitches whenever the watch was streaming.
    let queue = DispatchQueue(label: "audio-companion.gatt-link")

    /// Why the radio cannot be used, or nil when it can or has not said yet.
    public let radioFault = StateSubject<ConnectFailureKind?>(nil)

    private let restoreIdentifier: String?
    private(set) var manager: CBCentralManager?
    private var links: [WatchID: CoreBluetoothAudioGattLink] = [:]
    private var isForeground = false
    /// The links that are scanning for their watch.
    private var scanners: Set<WatchID> = []
    private var isScanning = false
    private var finder: WatchFinder!

    /// Where the central and its links narrate themselves, in addition to NSLog.
    ///
    /// NSLog alone needs a cable and Xcode, which is no use to the person actually holding the
    /// phone in the failure. Set this from the composition root so the same transitions land in
    /// Settings > Diagnostics > Detailed Logs, where they can be read and shared from the device.
    public var logSink: ReceiverLog = .silent

    /// Called on the queue for every inbound notification, before it is handed on.
    ///
    /// The seam for the background-activity assertion, which lives above this module. It has to be
    /// taken HERE, synchronously inside the Core Bluetooth callback: everything downstream is
    /// asynchronous, and the whole risk is being suspended in the gap between this delegate
    /// returning and the cooperative pool getting round to persisting the frame.
    public var onInboundNotification: @Sendable () -> Void = {}

    /// Called on the queue when iOS relaunched this process to restore the central's state —
    /// `willRestoreState`, whether or not it carries a peripheral. The launch-side truth about a
    /// Core Bluetooth wake: the `bluetoothCentrals` launch option that used to carry it is
    /// deprecated in iOS 26, and Apple's guidance is exactly this — reinstantiate the central from
    /// its restore identifier and let `willRestoreState` speak. Set BEFORE
    /// `prepareForRestoration()`; the callback can arrive within a millisecond of the central
    /// being created.
    public var onStateRestored: @Sendable () -> Void = {}

    /// State restoration is opt-in via `restoreIdentifier` (pass nil to disable, e.g. for tools).
    public init(
        registry: WatchRegistry,
        restoreIdentifier: String? = AudioCompanionGattIds.restoreIdentifier
    ) {
        self.registry = registry
        self.restoreIdentifier = restoreIdentifier
        super.init()
        finder = WatchFinder(central: self)
    }

    // --- links ---------------------------------------------------------------------------------

    /// The link for one watch, made on first use. The central must outlive it.
    public func link(for watch: WatchID) -> CoreBluetoothAudioGattLink {
        queue.sync { makeLink(for: watch) }
    }

    private func makeLink(for watch: WatchID) -> CoreBluetoothAudioGattLink {
        if let link = links[watch] { return link }
        let link = CoreBluetoothAudioGattLink(central: self, watch: watch)
        link.isForeground = isForeground
        links[watch] = link
        return link
    }

    /// Lets go of a watch that was removed: its connection, and its link.
    public func removeLink(for watch: WatchID) {
        queue.async { [self] in
            guard let link = links[watch] else { return }
            link.retire()
            links[watch] = nil
        }
    }

    /// Creates the central manager without dialling anything.
    ///
    /// LOAD-BEARING for state restoration. iOS delivers `willRestoreState` only to a
    /// `CBCentralManager` created with the matching restore identifier **during the launch
    /// cycle**. The manager used to be built lazily inside `connect()`, and `connect()` is reached
    /// only from an explicit user gesture — so on a relaunch no manager existed when iOS wanted to
    /// hand back its state, `willRestoreState` was never called, and the restoration path was dead
    /// code. Call this from the composition root, synchronously, at launch.
    ///
    /// No link wants a connection yet, so this cannot start dialling on its own and cannot prompt
    /// the watch (plan 4.2): only `connect()`/`resync()` express intent.
    ///
    /// Synchronous, as belt-and-braces rather than as a bug fix. The `async` this replaces was
    /// almost certainly fine — the queue is a private serial one with nothing else on it at
    /// launch, so the block ran microseconds later, and Core Bluetooth does not push
    /// `willRestoreState` at a single missable instant: it delivers it as the first delegate
    /// callback to whichever manager is instantiated with the matching restore identifier, with no
    /// documented deadline tied to `didFinishLaunchingWithOptions` returning. But this method's
    /// whole reason to exist is an ordering guarantee, and `sync` is the version that states the
    /// guarantee instead of relying on a queue happening to be idle. Safe here because it is
    /// called once, from the composition root, before any delegate callback can exist.
    public func prepareForRestoration() {
        queue.sync { [self] in
            guard manager == nil else { return }
            // Every watch's link has to be there to be handed its connection back.
            for watch in registry.watches.value { _ = makeLink(for: watch.id) }
            _ = readyManager()
            log("prepared central for state restoration")
        }
    }

    /// The process's single manager. Made on the queue, so there is exactly one even when several
    /// `connect()`s race in at launch.
    func readyManager() -> CBCentralManager {
        if let manager { return manager }
        var options: [String: Any] = [:]
        #if os(iOS)
        if let restoreIdentifier {
            options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier
        }
        #endif
        let made = CBCentralManager(delegate: self, queue: queue, options: options)
        manager = made
        return made
    }

    /// Whether a person is currently looking at the app. See
    /// `CoreBluetoothAudioGattLink.isForeground` for the one thing it decides.
    public func setForeground(_ value: Bool) {
        queue.async { [self] in
            guard isForeground != value else { return }
            isForeground = value
            for link in links.values { link.isForeground = value }
            log("foreground=\(value)")
        }
    }

    // --- looking for watches to add -------------------------------------------------------------

    /// What looking has turned up. Empty until `startLooking()`.
    public var watchesToAdd: StateSubject<WatchesToAdd> { finder.found }

    /// Looks for watches that can be added until `stopLooking()`. Only for as long as the screen
    /// that shows them is open: it scans, and it connects to what it finds.
    public func startLooking() {
        queue.async { [self] in
            _ = readyManager()
            finder.start()
        }
    }

    public func stopLooking() {
        queue.async { [self] in finder.stop() }
    }

    // --- scanning ------------------------------------------------------------------------------

    /// One scan serves everyone who wants one, so a link that finds its watch cannot end the scan
    /// another is waiting on.
    func setScanning(_ wanted: Bool, for watch: WatchID) {
        if wanted {
            scanners.insert(watch)
            // Restarted: a scan reports each watch once, and this link has not heard of the ones
            // already reported.
            isScanning = false
        } else {
            guard scanners.remove(watch) != nil else { return }
        }
        updateScan()
    }

    func updateScan() {
        guard let manager, manager.state == .poweredOn else {
            // The radio dropped the scan, if there was one.
            isScanning = false
            return
        }
        let wanted = finder.isLooking || !scanners.isEmpty
        guard wanted != isScanning else { return }
        isScanning = wanted
        if wanted {
            manager.scanForPeripherals(withServices: Self.watchServiceUUIDs.map(\.raw), options: nil)
        } else {
            manager.stopScan()
        }
    }

    // --- what is connected ----------------------------------------------------------------------

    /// Services only a watch offers.
    static let watchServiceUUIDs = [
        AudioCompanionGattIds.serviceUUID, AudioCompanionGattIds.pebblePairingServiceUUID,
    ]
    /// Services headphones and keyboards offer too.
    static let commonServiceUUIDs = [
        AudioCompanionGattIds.deviceInformationServiceUUID, AudioCompanionGattIds.batteryServiceUUID,
    ]

    /// The peripherals the phone holds a connection to, whichever app asked for it.
    func connectedPeripherals(offering services: [GattUUID]) -> [CBPeripheral] {
        guard let manager else { return [] }
        var seen = Set<UUID>()
        return services.flatMap { manager.retrieveConnectedPeripherals(withServices: [$0.raw]) }
            .filter { seen.insert($0.identifier).inserted }
    }

    func connectedWatches() -> [CBPeripheral] {
        let sure = connectedPeripherals(offering: Self.watchServiceUUIDs)
        let known = Set(sure.map(\.identifier))
        return sure + connectedPeripherals(offering: Self.commonServiceUUIDs)
            .filter { $0.peer.isLikelyWatch && !known.contains($0.identifier) }
    }

    /// The link this peripheral belongs to. One that is already using it comes first; otherwise it
    /// goes to whoever would recognize it, the ones that know their watch before one that is
    /// looking for any.
    private func owner(of peripheral: CBPeripheral) -> CoreBluetoothAudioGattLink? {
        if let link = links.values.first(where: { $0.isUsing(peripheral) }) { return link }
        let free = links.values.filter { $0.isOurs(peripheral) }
        return free.first(where: \.isBound) ?? free.first(where: \.wantConnected)
    }

    /// Whether some link's watch is this one, so nobody else may connect to it or let it go.
    func isLinked(_ peripheral: CBPeripheral) -> Bool {
        links.values.contains { $0.isUsing(peripheral) }
            || registry.watches.value.contains { $0.peripheralId == peripheral.identifier }
    }

    // --- log -----------------------------------------------------------------------------------

    func log(_ message: String) {
        NSLog("[AudioGattLink] %@", message)
        logSink("link: \(message)")
    }
}

extension WatchCentral: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // Defense in depth: bind to the first manager we see and ignore any stray callback from
        // a different instance, so a transient/orphaned manager cannot tear down a healthy link.
        if manager == nil { manager = central }
        guard central === manager else {
            log("ignoring state \(central.state.rawValue) from non-current central")
            return
        }
        let fault: ConnectFailureKind?
        switch central.state {
        case .poweredOff: fault = .bluetoothOff
        case .unauthorized: fault = .bluetoothUnauthorized
        case .unsupported: fault = .bluetoothUnavailable
        default: fault = nil
        }
        if radioFault.value != fault { radioFault.value = fault }
        for link in links.values { link.radioStateChanged(central) }
        updateScan()
    }

    #if os(iOS)
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if manager == nil { manager = central }
        guard central === manager else { return }
        onStateRestored()
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard !restored.isEmpty else { return }
        for link in links.values {
            // By identifier first, so one that knows its watch only by name, or not at all, cannot
            // take another's.
            let own = restored.first { registry.watch(link.watch)?.peripheralId == $0.identifier }
                ?? (link.isBound || links.count == 1
                    ? restored.first { link.isOurs($0) && !isLinked($0) } : nil)
            // The only link goes looking for its watch even when none of these is it, as it always
            // has. With several, one whose watch was not connected waits to be asked.
            guard own != nil || links.count == 1 else { continue }
            link.restore(own, of: restored.count, central)
        }
    }
    #endif

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertised = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            .flatMap(WatchHardware.init(manufacturerData:))
        // The advertisement carries a name even when the peripheral object has not resolved one
        // yet, which is the usual case on the very first pairing — exactly when Settings most
        // needs to name the watch it just found.
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let peer = WatchPeer(
            id: peripheral.identifier, name: name ?? peripheral.name, serialHash: advertised?.serialHash)
        for watch in scanners {
            guard let link = links[watch],
                link.discovered(peripheral, peer, advertisedName: name, advertised, rssi: RSSI, central)
            else { continue }
            return
        }
        finder.saw(peripheral, peer, advertised)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if finder.isInvolved(with: peripheral), !isLinked(peripheral) {
            finder.connected(peripheral)
        } else if let link = owner(of: peripheral) {
            link.connected(peripheral)
        } else {
            log("didConnectPeripheral \(peripheral.name ?? "?"): nobody's watch; letting it go")
            central.cancelPeripheralConnection(peripheral)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        if finder.isInvolved(with: peripheral), !isLinked(peripheral) {
            finder.disconnected(peripheral)
        } else {
            owner(of: peripheral)?.failedToConnect(peripheral, error: error)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        if finder.isInvolved(with: peripheral), !isLinked(peripheral) {
            finder.disconnected(peripheral)
        } else if let link = owner(of: peripheral) {
            link.disconnected(peripheral, error: error)
        } else {
            log("didDisconnectPeripheral \(peripheral.name ?? "?"): nobody's watch; ignored")
        }
    }
}

extension CBPeripheral {
    var peer: WatchPeer { WatchPeer(id: identifier, name: name) }
}
#endif
