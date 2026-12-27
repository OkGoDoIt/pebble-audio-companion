import Foundation

/// Everything the two-watch screens ask of the app, in plain values.
@MainActor
protocol WatchesSource: AnyObject {
    /// The watches added to this phone, the one in use first. It is the one recording, and when none
    /// is, the one that did last.
    var watches: [WatchDisplay] { get }

    /// The build a watch reports, for the Firmware row on its page. Nil when it has not said.
    func firmware(of id: WatchDisplay.ID) -> String?
    /// Overrules which watch records.
    func record(from id: WatchDisplay.ID)
    /// An empty name goes back to what the watch calls itself.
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
    /// The real one, `LiveWatches`, set when the app's parts are put together.
    static var live: (any WatchesSource)?

    /// Whether a watch takes over by itself when it is put on. It does not yet: a watch is chosen on
    /// its page. While this is false, nothing on screen says that wearing one is enough.
    static let followTheWrist = false

    static var current: (any WatchesSource)? {
        #if DEBUG
        if AppComposition.usesDemoData { return DemoWatches.shared }
        #endif
        return live
    }

    /// The page the app's own links to the watch open: the one in use. A screenshot can ask for the
    /// other one's.
    static func pageOpened(_ watches: WatchesInUse) -> WatchDisplay.ID {
        #if DEBUG
        if AppComposition.usesDemoData, DemoWatches.opensOther { return watches.others[0].id }
        #endif
        return watches.lead.id
    }

    /// Review builds can open the watch's page with the Add a Watch sheet already up.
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
