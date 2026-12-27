import Foundation
import SegmentStore
import WireProtocol

/// One of the person's watches, for a screen that lists them.
public struct WatchSummary: Equatable, Sendable, Identifiable {
    public let id: WatchID
    /// The name given in this app, otherwise the watch's own, or nil while neither is known.
    public var name: String?
    /// Which board it is, as far as it has said. `hardware.shape` is nil while that is unknown.
    public var hardware: WatchHardware
    /// The exact firmware build, or nil when it has not been read since the app was started.
    public var firmwareRevision: String?
    public var isConnected: Bool
    /// It is capturing, and what it captures arrives here.
    public var isRecording: Bool
    /// Its background audio is switched off on the watch, so it cannot record until that is
    /// turned on.
    public var isSwitchedOff: Bool
    /// Nil when it has not said.
    public var isCharging: Bool?
    /// 0 to 100, or nil when it has not been read. Kept while the watch is away.
    public var batteryPercent: Int?
    /// The one that records, and that the rest of the app speaks for.
    public var isInUse: Bool
    /// Chosen to take over, and about to: the one in use goes on recording until it does.
    public var isTakingOver: Bool
    /// Putting it on is enough to have it record: it and the one in use can both say whether they
    /// are worn.
    public var recordsWhenWorn: Bool
}

/// Keeps the list for the screens, from what each watch's link and session say.
///
/// Every input arrives through an observation, so this never asks anything, and it publishes only
/// when a row changed.
final class WatchList: Sendable {
    let rows = StateSubject<[WatchSummary]>([])

    /// What only the receiver knows about a watch.
    struct Live: Sendable {
        var isLinked = false
        var session = ReceiverSessionState.disconnected
        var serviceState: Int?
        var batteryPercent: Int?
        var firmwareRevision: String?
        var isCharging: Bool?
        /// Its firmware can say whether it is worn.
        var tellsWhenWorn = false
    }

    private struct State: Sendable {
        var known: [KnownWatch] = []
        var active = ActiveWatch(id: .first)
        var live: [WatchID: Live] = [:]
        /// The one being asked, which is not on the list until it accepts.
        var asking: WatchID?
    }

    private let state = Locked(State())

    func set(known: [KnownWatch]) { change { $0.known = known } }
    func set(active: ActiveWatch) { change { $0.active = active } }
    func set(asking: WatchID?) { change { $0.asking = asking } }

    func update(_ id: WatchID, _ change: (inout Live) -> Void) {
        self.change { change(&$0.live[id, default: Live()]) }
    }

    func remove(_ id: WatchID) { change { $0.live[id] = nil } }

    private func change(_ change: (inout State) -> Void) {
        state.withLock { state in
            change(&state)
            // Inside the lock: two changes racing must not publish in the other order.
            rows.value = state.known.compactMap { Self.row($0, in: state) }
        }
    }

    private static func row(_ watch: KnownWatch, in state: State) -> WatchSummary? {
        guard watch.peripheralId != nil, watch.id != state.asking else { return nil }
        let live = state.live[watch.id] ?? Live()
        return WatchSummary(
            id: watch.id, name: watch.displayName, hardware: watch.hardware ?? WatchHardware(),
            firmwareRevision: live.firmwareRevision, isConnected: live.isLinked,
            isRecording: live.session.isStreaming
                && live.serviceState == Int(ServiceState.streaming.rawValue),
            isSwitchedOff: live.session.deniedStatus == .deniedDisabled,
            isCharging: live.isCharging, batteryPercent: live.batteryPercent,
            isInUse: watch.id == state.active.id, isTakingOver: watch.id == state.active.next,
            recordsWhenWorn: watch.id != state.active.id && live.tellsWhenWorn
                && state.live[state.active.id]?.tellsWhenWorn == true)
    }
}
