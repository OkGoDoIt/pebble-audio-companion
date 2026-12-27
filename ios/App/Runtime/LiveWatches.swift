import Foundation
import Observation
import Receiver
import SegmentStore
import StatusUI

/// The watches the receiver knows, for the screens. The one file that knows both sides: the
/// registry and the central on one, `WatchDisplay` and `FoundWatch` on the other.
///
/// Not in use yet. `WatchesSources.live` takes one of these once the receiver can say what each
/// watch is doing and do what `Actions` asks; until then the app has no way to add a watch and
/// shows none.
@MainActor
@Observable
final class LiveWatches: WatchesSource {
    /// What a watch is doing, from the receiver.
    struct Facts: Equatable, Sendable {
        var state: WatchDisplay.State = .notConnected
        var battery: Int?
        var firmware: String?
    }

    /// What the screens can ask of the receiver.
    struct Actions {
        var record: (WatchID) -> Void
        var rename: (WatchID, String) -> Void
        var reconnect: (WatchID) async -> Bool
        var remove: (WatchID) -> Void
        /// By this phone's Bluetooth identifier: it has no other before it is added.
        var ask: (UUID) -> AsyncStream<WatchAnswer>
    }

    private(set) var watches: [WatchDisplay] = []

    @ObservationIgnored private let registry: WatchRegistry
    @ObservationIgnored private let central: WatchCentral
    @ObservationIgnored private let actions: Actions
    @ObservationIgnored private var facts: [WatchID: Facts] = [:]
    @ObservationIgnored private var following: [Task<Void, Never>] = []

    init(registry: WatchRegistry, central: WatchCentral, actions: Actions) {
        self.registry = registry
        self.central = central
        self.actions = actions
        refresh()
        following = [
            Task { [weak self] in
                guard let stream = self?.registry.watches.stream() else { return }
                for await _ in stream { self?.refresh() }
            },
            Task { [weak self] in
                guard let stream = self?.registry.active.stream() else { return }
                for await _ in stream { self?.refresh() }
            },
        ]
    }

    deinit { following.forEach { $0.cancel() } }

    /// What one watch is doing, whenever the receiver has news of it.
    func note(_ new: Facts, of id: WatchID) {
        guard facts[id] != new else { return }
        facts[id] = new
        refresh()
    }

    /// Publishes only a change: the registry says more often than anything on screen moves.
    private func refresh() {
        let now = Self.displays(
            of: registry.watches.value, active: registry.active.value, facts: facts)
        if watches != now { watches = now }
    }

    // MARK: Asked by the screens

    func firmware(of id: WatchDisplay.ID) -> String? { facts[WatchID(rawValue: id)]?.firmware }
    func record(from id: WatchDisplay.ID) { actions.record(WatchID(rawValue: id)) }
    func rename(_ id: WatchDisplay.ID, to name: String) {
        actions.rename(WatchID(rawValue: id), name)
    }
    func reconnect(_ id: WatchDisplay.ID) async -> Bool {
        await actions.reconnect(WatchID(rawValue: id))
    }
    func remove(_ id: WatchDisplay.ID) { actions.remove(WatchID(rawValue: id)) }

    func look() -> AsyncStream<WatchLook> {
        let central = self.central
        let registry = self.registry
        let (looks, continuation) = AsyncStream.makeStream(of: WatchLook.self)
        let say: @Sendable () -> Void = {
            continuation.yield(
                LiveWatches.look(
                    central.watchesToAdd.value, fault: central.radioFault.value,
                    known: registry.watches.value))
        }
        let found = Task { for await _ in central.watchesToAdd.stream() { say() } }
        let radio = Task { for await _ in central.radioFault.stream() { say() } }
        continuation.onTermination = { _ in
            found.cancel()
            radio.cancel()
            central.stopLooking()
        }
        central.startLooking()
        return looks
    }

    func ask(_ watch: FoundWatch) -> AsyncStream<WatchAnswer> {
        guard let peripheral = UUID(uuidString: watch.id) else {
            return AsyncStream { $0.finish() }
        }
        return actions.ask(peripheral)
    }

    // MARK: From one side to the other

    /// The watches that accepted this phone, the one in use first. The registry also keeps an empty
    /// first place, and one still being asked; neither has been added.
    nonisolated static func displays(
        of known: [KnownWatch], active: ActiveWatch, facts: [WatchID: Facts]
    ) -> [WatchDisplay] {
        let added = known.filter(\.hasAccepted)
        let ordered = added.filter { $0.id == active.id } + added.filter { $0.id != active.id }
        let names = shortNames(ordered.map(\.name))
        return zip(ordered, names).map { watch, name in
            let facts = facts[watch.id] ?? Facts()
            return WatchDisplay(
                id: watch.id.rawValue, name: name, shape: watch.hardware?.shape ?? .rectangular,
                state: facts.state, battery: facts.battery,
                // Nil until one watch has taken over from another: not on a first launch, and not
                // on the first one after an update.
                since: watch.id == active.id
                    ? active.sinceMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } : nil)
        }
    }

    nonisolated static func look(
        _ toAdd: WatchesToAdd, fault: ConnectFailureKind?, known: [KnownWatch]
    ) -> WatchLook {
        switch fault {
        case .bluetoothOff: return .blocked(.bluetoothOff)
        case .bluetoothUnauthorized: return .blocked(.bluetoothDenied)
        default: break
        }
        // Against the added ones too, so two of a kind can be told apart here as well.
        let added = known.filter(\.hasAccepted)
        let names = shortNames(toAdd.candidates.map(\.name) + added.map(\.name))
        return .found(
            zip(toAdd.candidates, names).map { candidate, name in
                FoundWatch(
                    // An added watch goes by its own id, so the list knows it for one.
                    id: added.first { $0.peripheralId == candidate.id }?.id.rawValue
                        ?? candidate.id.uuidString,
                    name: name, shape: nil, reach: nil)
            },
            needsFirmware: toAdd.sawWatchWithoutAudio)
    }

    /// A watch calls itself "Pebble Round 2 4C1D". The last four characters are there to tell two
    /// of a kind apart, so they are said only when there are two. A name the person gave is left
    /// as it is.
    nonisolated static func shortNames(_ names: [String?]) -> [String] {
        let full = names.map { name in
            let said = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return said.isEmpty ? StatusCopy.genericDeviceName : said
        }
        let short = full.map { name in
            name.wholeMatch(of: /(Pebble .*\S) [0-9A-F]{4}/).map { String($0.1) } ?? name
        }
        return zip(full, short).map { full, kind in
            short.filter { $0 == kind }.count > 1 ? full : kind
        }
    }
}
