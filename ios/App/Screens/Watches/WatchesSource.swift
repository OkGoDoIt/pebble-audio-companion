import Foundation

/// Everything the two-watch screens ask of the app, in plain values.
@MainActor
protocol WatchesSource: AnyObject {
    /// The watches added to this phone. When none is recording, the first is the one that did last.
    var watches: [WatchDisplay] { get }

    /// The build a watch reports, for the Firmware row on its page. Nil when it has not said.
    func firmware(of id: WatchDisplay.ID) -> String?
    /// Overrules which watch records.
    func record(from id: WatchDisplay.ID)
    func rename(_ id: WatchDisplay.ID, to name: String)
    /// Rebuilds that watch's link. True when it is connected at the end.
    func reconnect(_ id: WatchDisplay.ID) async -> Bool
    func remove(_ id: WatchDisplay.ID)

    /// Watches around, for as long as someone listens. Everything a look turns up, added or not:
    /// what may be a row is `FoundWatch.addable`.
    func look() -> AsyncStream<WatchLook>
    /// Asks one watch, and ends at `.added` or `.stopped`. Ending the stream early takes the
    /// question back.
    func ask(_ watch: FoundWatch) -> AsyncStream<WatchAnswer>
}

enum WatchLook: Equatable, Sendable {
    /// `needsFirmware`: one was seen that needs the audio firmware before it can be added.
    case found([FoundWatch], needsFirmware: Bool = false)
    /// Bluetooth is off, or not allowed: there is no looking until that changes.
    case blocked(OnboardingFailure)
}

enum WatchAnswer: Equatable, Sendable {
    case added
    case stopped(AddWatchStop)
}

/// Where the screens find their watches.
@MainActor
enum WatchesSources {
    /// The real one. Nil until the watch registry has an adapter to this protocol, and while it is
    /// nil the app is what it is with one watch, without a link to add another.
    static var live: (any WatchesSource)?

    static var current: (any WatchesSource)? {
        #if DEBUG
        if AppComposition.usesDemoData { return DemoWatches.shared }
        #endif
        return live
    }

    /// Review builds can open Settings with the Add a Watch sheet already up.
    static var opensAdding: Bool {
        #if DEBUG
        return AppComposition.usesDemoData && DemoWatches.opensAdding
        #else
        return false
        #endif
    }

    /// The watch in use and the rest, once there is more than one.
    static var inUse: WatchesInUse? { current.flatMap { WatchesInUse($0.watches) } }
}
