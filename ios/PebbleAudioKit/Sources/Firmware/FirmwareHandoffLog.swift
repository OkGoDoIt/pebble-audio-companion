import Foundation

/// Where a `.pbz` went when it left this app.
public enum FirmwareHandoffDestination: String, Codable, Sendable, Equatable {
    /// An app was chosen from the Open In menu. `FirmwareHandoff.openedIn` names it —
    /// `UIDocumentInteractionControllerDelegate`'s `willBeginSendingToApplication` reports the
    /// chosen bundle id, so for once iOS does tell us where a file went.
    case openedInApp
    /// Saved to Files, to be opened from there. The route that survives every share-sheet
    /// change Apple has made since iOS 16.
    case savedToFiles
}

/// One firmware this app handed over.
///
/// A record of a hand-off, **not** of an install. iOS reports which app the person chose, and
/// nothing after that: not whether the Pebble app accepted the board, not whether the watch was
/// in range, not whether the transfer finished. So this is the weakest claim that is still
/// useful — "this build was sent to this app on this date" — and every surface that shows it
/// says exactly that.
public struct FirmwareHandoff: Codable, Sendable, Equatable {
    public let releaseId: String
    public let version: String
    public let board: String
    public let handedOffAt: Date
    public let destination: FirmwareHandoffDestination
    /// Bundle id of the app the person picked, when there was one.
    public let openedIn: String?

    public init(
        releaseId: String,
        version: String,
        board: String,
        handedOffAt: Date,
        destination: FirmwareHandoffDestination = .openedInApp,
        openedIn: String? = nil
    ) {
        self.releaseId = releaseId
        self.version = version
        self.board = board
        self.handedOffAt = handedOffAt
        self.destination = destination
        self.openedIn = openedIn
    }

    public init(
        release: FirmwareRelease,
        at date: Date = Date(),
        destination: FirmwareHandoffDestination = .openedInApp,
        openedIn: String? = nil
    ) {
        self.init(
            releaseId: release.id,
            version: release.version.raw,
            board: release.board.id,
            handedOffAt: date,
            destination: destination,
            openedIn: openedIn
        )
    }

    // Older records predate `destination`/`openedIn`; they decode as an app hand-off with an
    // unknown app, which is what they meant.
    private enum CodingKeys: String, CodingKey {
        case releaseId, version, board, handedOffAt, destination, openedIn
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        releaseId = try c.decode(String.self, forKey: .releaseId)
        version = try c.decode(String.self, forKey: .version)
        board = try c.decode(String.self, forKey: .board)
        handedOffAt = try c.decode(Date.self, forKey: .handedOffAt)
        destination = try c.decodeIfPresent(FirmwareHandoffDestination.self, forKey: .destination)
            ?? .openedInApp
        openedIn = try c.decodeIfPresent(String.self, forKey: .openedIn)
    }

    /// The hand-off as a belief about what is installed, tagged with where the belief came from
    /// so nothing downstream can mistake it for the watch's own word.
    ///
    /// Only an app hand-off forms a belief. Saving a `.pbz` to Files says nothing whatsoever
    /// about the watch — the person may never open it — and treating it as an install would
    /// make the screen stop offering the very update they were part-way through getting.
    public var known: KnownFirmware? {
        guard destination == .openedInApp else { return nil }
        return FirmwareVersion(version).map {
            KnownFirmware(version: $0, source: .handedOff(handedOffAt))
        }
    }
}

/// What this app remembers about each watch between launches: the build it last handed over for
/// it, and which watch its owner said it is.
///
/// Kept per watch, because a build sent to one says nothing about another.
public protocol FirmwareHandoffLogging: Sendable {
    func last(for watch: ConnectedWatchIdentity) -> FirmwareHandoff?
    func record(_ handoff: FirmwareHandoff, for watch: ConnectedWatchIdentity)
    func forget(for watch: ConnectedWatchIdentity)

    /// The answer to "Which watch do you have?".
    func answer(for watch: ConnectedWatchIdentity) -> FirmwareHardware?
    /// Nil takes the answer back, so the question is asked again.
    func setAnswer(_ hardware: FirmwareHardware?, for watch: ConnectedWatchIdentity)
}

/// `UserDefaults`, because these are a few small facts that have to survive a relaunch and are
/// worthless if they survive an app reinstall.
///
/// `@unchecked Sendable` because `UserDefaults` is documented as thread-safe but is not marked
/// `Sendable`; nothing else is stored here.
public final class UserDefaultsFirmwareHandoffLog: FirmwareHandoffLogging, @unchecked Sendable {
    /// The one record kept before there was a second kind of watch. Every build this app could
    /// send then was a Pebble Time 2's, so a Time 2 with no record of its own reads it.
    public static let singleRecordKey = "firmwareLastHandoff"
    public static let recordsKey = "firmwareHandoffsByWatch"
    public static let answersKey = "firmwareWatchAnswers"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Where a watch's record lives. A watch that cannot be told from others of its kind yet
    /// shares one record with them.
    private func key(_ watch: ConnectedWatchIdentity) -> String? {
        watch.watchId ?? watch.hardware?.hwrev
    }

    private var records: [String: FirmwareHandoff] {
        get {
            defaults.data(forKey: Self.recordsKey)
                .flatMap { try? JSONDecoder().decode([String: FirmwareHandoff].self, from: $0) } ?? [:]
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Self.recordsKey)
        }
    }

    public func last(for watch: ConnectedWatchIdentity) -> FirmwareHandoff? {
        if let key = key(watch), let own = records[key] { return own }
        guard watch.hardware == .obelixPVT else { return nil }
        return defaults.data(forKey: Self.singleRecordKey)
            .flatMap { try? JSONDecoder().decode(FirmwareHandoff.self, from: $0) }
    }

    public func record(_ handoff: FirmwareHandoff, for watch: ConnectedWatchIdentity) {
        guard let key = key(watch) else { return }
        records[key] = handoff
    }

    public func forget(for watch: ConnectedWatchIdentity) {
        if let key = key(watch) { records[key] = nil }
        if watch.hardware == .obelixPVT { defaults.removeObject(forKey: Self.singleRecordKey) }
    }

    public func answer(for watch: ConnectedWatchIdentity) -> FirmwareHardware? {
        guard let id = watch.watchId else { return nil }
        return FirmwareHardware(defaults.dictionary(forKey: Self.answersKey)?[id] as? String)
    }

    public func setAnswer(_ hardware: FirmwareHardware?, for watch: ConnectedWatchIdentity) {
        guard let id = watch.watchId else { return }
        var answers = defaults.dictionary(forKey: Self.answersKey) ?? [:]
        answers[id] = hardware?.hwrev
        defaults.set(answers, forKey: Self.answersKey)
    }
}
