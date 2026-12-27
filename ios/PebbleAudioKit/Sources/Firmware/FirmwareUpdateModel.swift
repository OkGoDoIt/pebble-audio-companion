import Foundation
import Observation

/// Why a check or a download did not work, in the small number of kinds the screen has distinct
/// sentences for. The wording lives in the app (`Copy+Firmware.swift`), the way
/// `WatchLinkFault` and `TranscriptionFailureKind` already split fact from phrasing.
public enum FirmwareFailure: Sendable, Equatable {
    case offline
    case server(status: Int)
    /// The document downloaded but this app cannot read it. Points at the publisher, not the
    /// person, and the screen says so.
    case badFeed
    /// The bytes did not match the published digest. The file has already been deleted.
    case checksum
    case storage
    case cancelled

    init(_ error: any Error) {
        switch error {
        case let error as FirmwareFeedError:
            switch error {
            case .notConfigured: self = .badFeed
            case .insecureURL, .malformed: self = .badFeed
            case .http(let status): self = .server(status: status)
            case .network: self = .offline
            }
        case let error as FirmwareDownloadError:
            switch error {
            case .http(let status): self = .server(status: status)
            case .network: self = .offline
            case .checksumMismatch, .sizeMismatch: self = .checksum
            case .storage: self = .storage
            }
        case is CancellationError:
            self = .cancelled
        default:
            self = .offline
        }
    }
}

/// What the screen is doing about the feed.
public enum FirmwareCheckState: Sendable, Equatable {
    case idle
    case checking
    case loaded(FirmwareAvailability, checkedAt: Date, fromCache: Bool)
    case failed(FirmwareFailure)
}

/// What the screen is doing about the `.pbz`.
public enum FirmwareDownloadState: Sendable, Equatable {
    /// Named `idle` rather than `none` so a `switch` over it can never be read — by a person or
    /// by type inference at a call site that made it optional — as `Optional.none`.
    case idle
    case downloading(received: Int64, total: Int64)
    /// Downloaded **and verified**. Nothing reaches this state without matching its digest.
    case ready(URL)
    case failed(FirmwareFailure)

    public var isBusy: Bool {
        if case .downloading = self { return true }
        return false
    }

    public var verifiedFile: URL? {
        if case .ready(let url) = self { return url }
        return nil
    }
}

/// The firmware screen's whole behaviour, in the kit so it can be tested with `swift test`
/// rather than only in a simulator.
///
/// It coordinates four things and owns no UI: read the configured feed, decide what (if
/// anything) is on offer, fetch and verify the image, and remember what was handed over. The
/// hand-off itself is the one step it cannot do — see `SettingsFirmwareScreen`, which owns the
/// share sheet, because iOS has no way for one app to push a document into another without the
/// person choosing the destination.
@MainActor
@Observable
public final class FirmwareUpdateModel {
    public private(set) var check: FirmwareCheckState = .idle
    public private(set) var download: FirmwareDownloadState = .idle
    /// What this app last handed to the Pebble app for this watch, if anything.
    public private(set) var lastHandoff: FirmwareHandoff?
    /// Whether the watch is known only because its owner said which one it is, and so could have
    /// been mistaken. A watch that names itself later settles it.
    public private(set) var isHardwareAnswered = false
    /// Entries in the last feed that might have been for this watch, and that this app could not
    /// read and dropped.
    ///
    /// Surfaced rather than swallowed: dropping a release with a bad digest is the right call,
    /// but doing it silently would show someone a short list of builds and let them conclude
    /// nothing newer had been published.
    public private(set) var feedRejectedCount = 0

    /// Nil when no feed is configured. Everything else on this type is inert in that case, and
    /// Settings does not draw the row at all — see `FirmwareFeedSource`.
    public let source: URL?

    @ObservationIgnored private let fetcher: any FirmwareFeedFetching
    @ObservationIgnored private let downloader: any FirmwareAssetDownloading
    @ObservationIgnored private let staging: FirmwareStagingArea
    @ObservationIgnored private let handoffLog: any FirmwareHandoffLogging
    @ObservationIgnored private let cache: FirmwareFeedCache?
    /// The watch everything here is about. Supplied by the app layer
    /// (`SettingsDataSources.current.watch.identity`).
    @ObservationIgnored private let currentWatch: @MainActor () -> ConnectedWatchIdentity
    /// The answer for a watch the app cannot tell from others yet. There is nothing to remember
    /// it by, so it lasts as long as this model.
    @ObservationIgnored private var answerForUnnamedWatch: FirmwareHardware?
    /// The build last asked for, and the watch it was for. What leaves this app is that file,
    /// whichever watch has connected by the time the person has picked where it goes.
    @ObservationIgnored private var requested: (release: FirmwareRelease, watch: ConnectedWatchIdentity)?
    /// The feed the current answer was decided from, kept so `reevaluate()` can decide again
    /// when what is known about the watch changes, without another fetch.
    @ObservationIgnored private var lastFeed: FirmwareFeed?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    /// Retires a superseded download; see `startDownload`.
    @ObservationIgnored private var downloadGeneration = 0

    public init(
        source: URL? = FirmwareFeedSource.resolved(),
        fetcher: (any FirmwareFeedFetching)? = nil,
        downloader: any FirmwareAssetDownloading = URLSessionFirmwareDownloader(),
        staging: FirmwareStagingArea = FirmwareStagingArea(),
        handoffLog: any FirmwareHandoffLogging = UserDefaultsFirmwareHandoffLog(),
        cache: FirmwareFeedCache? = FirmwareFeedCache(),
        watch: @escaping @MainActor () -> ConnectedWatchIdentity = { ConnectedWatchIdentity() }
    ) {
        self.source = source
        let cachingClient = cache.map { CachingFirmwareFeedClient(cache: $0) }
        self.fetcher = fetcher ?? cachingClient ?? URLSessionFirmwareFeedClient()
        self.downloader = downloader
        self.staging = staging
        self.handoffLog = handoffLog
        self.cache = cache
        self.currentWatch = watch
        if source == nil { check = .loaded(.notConfigured, checkedAt: Date(), fromCache: false) }
        readWatch()
    }

    public var isConfigured: Bool { source != nil }

    // MARK: The watch

    /// The watch, with its owner's answer standing in where it has not named itself.
    private var watch: ConnectedWatchIdentity {
        var watch = currentWatch()
        if watch.hardware == nil { watch.rememberedHardware = answer(for: watch)?.hwrev }
        return watch
    }

    private func answer(for watch: ConnectedWatchIdentity) -> FirmwareHardware? {
        watch.watchId == nil ? answerForUnnamedWatch : handoffLog.answer(for: watch)
    }

    /// The person's answer to "Which watch do you have?". Nil asks again.
    public func chooseWatch(_ hardware: FirmwareHardware?) {
        let watch = currentWatch()
        // What was sent on another answer was another watch's file, which the Pebble app refused.
        // Both watches' builds carry the same version, so remembering it would call this watch
        // up to date.
        if let before = answer(for: watch), before != hardware { handoffLog.forget(for: self.watch) }
        if watch.watchId == nil {
            answerForUnnamedWatch = hardware
        } else {
            handoffLog.setAnswer(hardware, for: watch)
        }
        reevaluate()
    }

    /// Takes in what is remembered about the watch as it stands now. Writes only what changed:
    /// a screen watching this model must not be redrawn by its own question.
    private func readWatch() {
        let answered = currentWatch().hardware == nil && watch.hardware != nil
        if answered != isHardwareAnswered { isHardwareAnswered = answered }
        let handoff = handoffLog.last(for: watch)
        if handoff != lastHandoff { lastHandoff = handoff }
    }

    /// What this app believes is on the watch, and why.
    ///
    /// The watch's own word wins when it exists: the exact build it reports through its Device
    /// Information Service. The fallback is this app's memory of what it handed over, which is a
    /// much weaker claim and is labelled as one everywhere.
    public var known: KnownFirmware? {
        if let reported = currentWatch().firmwareRevision, let version = FirmwareVersion(reported) {
            return KnownFirmware(version: version, source: .watchReported)
        }
        return lastHandoff?.known
    }

    /// The current answer, or nil while nothing has been checked yet.
    public var availability: FirmwareAvailability? {
        if case .loaded(let availability, _, _) = check { return availability }
        return nil
    }

    // MARK: Checking

    /// Fetches the feed and re-decides. Safe to call on every appearance: it is a few kilobytes,
    /// and a screen that can be stale is a screen that tells people to install what they already
    /// have.
    public func refresh() async {
        guard let source else {
            check = .loaded(.notConfigured, checkedAt: Date(), fromCache: false)
            return
        }
        check = .checking
        do {
            let feed = try await fetcher.fetch(from: source)
            load(feed, checkedAt: Date(), fromCache: false)
        } catch {
            // Offline is not the same as "there is no firmware". If a feed was read before, show
            // that one, stamped with when it was read, rather than an error the person cannot
            // act on.
            if let entry = cache?.load(sourceURL: source) {
                load(entry.feed, checkedAt: entry.fetchedAt, fromCache: true)
            } else {
                feedRejectedCount = 0
                check = .failed(FirmwareFailure(error))
            }
        }
    }

    private func load(_ feed: FirmwareFeed, checkedAt: Date, fromCache: Bool) {
        lastFeed = feed
        readWatch()
        let watch = watch
        let rejected = feed.rejectedCount(for: watch.hardware)
        if rejected != feedRejectedCount { feedRejectedCount = rejected }
        let decided = FirmwareUpdateCheck.evaluate(
            feed: feed, hardware: watch.hardware, installed: known?.version
        )
        let next = FirmwareCheckState.loaded(decided, checkedAt: checkedAt, fromCache: fromCache)
        if next != check { check = next }
        dropDownloadForAnotherRelease()
    }

    /// Decides again against the feed already read. For when the watch reports its build or its
    /// hardware after the feed arrived — the usual order on a fresh connection — reports a new
    /// build after a flash, or is not the same watch any more. Without a feed only what is
    /// remembered about the watch changes.
    public func reevaluate() {
        guard let lastFeed, case .loaded(_, let checkedAt, let fromCache) = check else {
            readWatch()
            return
        }
        load(lastFeed, checkedAt: checkedAt, fromCache: fromCache)
    }

    /// A file fetched for one watch must not be what the next one is sent. The verified file
    /// stays on disk under its own name, so coming back to that watch does not fetch it again.
    private func dropDownloadForAnotherRelease() {
        guard download != .idle, let requested, requested.release.id != availability?.release?.id
        else { return }
        cancelDownload()
    }

    // MARK: Downloading

    /// Fetches and verifies the offered release. Does not hand anything over — that needs a
    /// second, explicit action.
    public func startDownload() {
        guard let release = availability?.release, downloadTask == nil else { return }
        requested = (release, watch)
        // A verified copy from an earlier visit is still verified: `FirmwareStagingArea`'s
        // invariant is that nothing unverified is ever left there.
        if let existing = staging.existingDownload(for: release) {
            download = .ready(existing)
            return
        }
        download = .downloading(received: 0, total: release.sizeBytes ?? 0)
        // Every download carries a generation, and a late finisher only writes state if its
        // generation is still the current one. Without it, a cancel-then-retry lets the first
        // task's teardown clear the SECOND task's handle, after which Cancel silently does
        // nothing and two downloads can be in flight at once.
        downloadGeneration &+= 1
        let generation = downloadGeneration
        downloadTask = Task { [weak self, downloader, staging] in
            do {
                try staging.prepare()
                staging.removeAll(except: release)
                let destination = staging.location(for: release)
                let file = try await downloader.download(release, to: destination) { received, total in
                    Task { @MainActor in
                        guard let self, self.downloadGeneration == generation,
                            self.download.isBusy
                        else { return }
                        self.download = .downloading(
                            received: received, total: total > 0 ? total : (release.sizeBytes ?? 0)
                        )
                    }
                }
                await MainActor.run { self?.finish(generation, with: .ready(file)) }
            } catch is CancellationError {
                await MainActor.run { self?.finish(generation, with: .idle) }
            } catch {
                await MainActor.run {
                    self?.finish(generation, with: .failed(FirmwareFailure(error)))
                }
            }
        }
    }

    private func finish(_ generation: Int, with state: FirmwareDownloadState) {
        guard generation == downloadGeneration else { return }
        downloadTask = nil
        download = state
    }

    public func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        // Bumping the generation retires the cancelled task, so nothing it does on its way out
        // can write over the state a retry has already set.
        downloadGeneration &+= 1
        download = .idle
    }

    /// Throws the staged file away — the "never mind" that leaves nothing behind for a stray tap
    /// to install later.
    public func discardDownload() {
        cancelDownload()
        staging.removeAll(except: nil)
        download = .idle
    }

    // MARK: Hand-off

    /// Called once the Open In menu (or the Files export) has finished with the person having
    /// chosen a destination.
    ///
    /// `openedIn` is the bundle id iOS reports through
    /// `documentInteractionController(_:willBeginSendingToApplication:)`. Everything after that
    /// is invisible to us — whether the Pebble app accepted the board, whether the watch was in
    /// range, whether the flash finished — so this records only what was observed. The staged
    /// file is kept: iOS copies it into the receiving app, and deleting it here would break a
    /// retry when the watch was out of range.
    public func recordHandoff(
        at date: Date = Date(),
        destination: FirmwareHandoffDestination = .openedInApp,
        openedIn: String? = nil
    ) {
        guard let requested else { return }
        let handoff = FirmwareHandoff(
            release: requested.release, at: date, destination: destination, openedIn: openedIn
        )
        handoffLog.record(handoff, for: requested.watch)
        // Re-decide against the new belief, so the screen stops offering what was just sent.
        // A Files export forms no belief (`FirmwareHandoff.known`), so it correctly leaves the
        // offer standing — and so does a watch that is still reporting the old build, because
        // the watch's own word outranks this app's memory of what it sent.
        reevaluate()
    }

    /// Drops the memory of the last hand-off — for when it is wrong (the install was cancelled,
    /// or the watch was flashed from a Mac instead).
    public func forgetHandoff() {
        handoffLog.forget(for: watch)
        reevaluate()
    }
}
