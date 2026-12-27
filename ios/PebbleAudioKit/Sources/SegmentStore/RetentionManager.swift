import Foundation
import WireProtocol

// Port of `core/storage/.../RetentionManager.kt`.

/// Platform seam for free-space queries (NSFileManager in the app; fakes in tests).
public protocol FreeSpaceProvider: Sendable {
    func freeBytes() -> Int64
}

public struct RetentionConfig: Sendable {
    /// Total cap for stored audio (default 2 GB).
    public var maxTotalBytes: Int64
    /// Maximum segment age (default 30 days).
    public var maxAgeMs: Int64
    /// Below this much free device storage the LOW_STORAGE receiver flag is set (2 GB).
    public var lowStorageFloorBytes: Int64
    /// Below this much free device storage we ask the watch to pause (1 GB).
    ///
    /// The floors are the ONLY thing standing between a filling phone and a failed write, now
    /// that the byte cap is opt-in (`RuntimeSettingsDefaults.retentionMaxBytes`): nothing is
    /// deleted on the user's behalf, so the honest response to a phone that is nearly full is to
    /// pause capture — a reversible, surfaced state (Today says "Paused: phone storage low"), and
    /// the watch records the pause as a gap with its reason. They were 500 MB / 200 MB, which
    /// on a 512 GB phone is the last 0.04%: iOS itself gets unreliable well above that, and the
    /// free-space reading counts purgeable caches the system may or may not reclaim in time. At
    /// about 90 MB of audio a day, 1 GB is eleven days of margin; the failed-write path
    /// (`SegmentStore.appendFrames`) is the backstop, not the plan.
    public var pauseFloorBytes: Int64

    public init(
        maxTotalBytes: Int64 = 2 * 1024 * 1024 * 1024,
        maxAgeMs: Int64 = 30 * 24 * 60 * 60 * 1000,
        lowStorageFloorBytes: Int64 = RetentionConfig.defaultLowStorageFloorBytes,
        pauseFloorBytes: Int64 = RetentionConfig.defaultPauseFloorBytes
    ) {
        self.maxTotalBytes = maxTotalBytes
        self.maxAgeMs = maxAgeMs
        self.lowStorageFloorBytes = lowStorageFloorBytes
        self.pauseFloorBytes = pauseFloorBytes
    }

    public static let defaultLowStorageFloorBytes: Int64 = 2 * 1024 * 1024 * 1024
    public static let defaultPauseFloorBytes: Int64 = 1 * 1024 * 1024 * 1024
}

/// Retention policy over the segment store (plan 6.2): user-configurable cap, delete oldest
/// fully-transcribed audio first, never delete the open segment, and surface low-storage /
/// pause-requested flags into the CHECKPOINT messages via `ReceiverPolicy`.
public final class RetentionManager: ReceiverPolicy, Sendable {
    private let store: SegmentStore
    private let freeSpace: FreeSpaceProvider
    private let nowMs: @Sendable () -> Int64
    private let configProvider: @Sendable () -> RetentionConfig
    /// Says what a sweep took and under which cap, so a support report can answer "where did my
    /// conversations go?". The SIZE cap is opt-in now (`RuntimeSettingsDefaults.retentionMaxBytes`
    /// is 0 = no limit, and the Storage screen names the rule), so a line here is always about a
    /// limit the user chose — but it is still the only record of which recordings it took.
    private let log: @Sendable (String) -> Void

    /// The policy in force right now. Read through the provider on every use so a settings
    /// change ("Keep audio for N days") takes effect on the next pass, not the next launch.
    private var config: RetentionConfig { configProvider() }

    public convenience init(
        store: SegmentStore,
        freeSpace: FreeSpaceProvider,
        nowMs: @escaping @Sendable () -> Int64,
        config: RetentionConfig = RetentionConfig(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.init(
            store: store, freeSpace: freeSpace, nowMs: nowMs, config: { config }, log: log)
    }

    /// Live-policy variant: the app passes a closure over its settings so the user-configurable
    /// cap is honoured without rebuilding the manager.
    public init(
        store: SegmentStore,
        freeSpace: FreeSpaceProvider,
        nowMs: @escaping @Sendable () -> Int64,
        config: @escaping @Sendable () -> RetentionConfig,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.freeSpace = freeSpace
        self.nowMs = nowMs
        self.configProvider = config
        self.log = log
    }

    /// Applies age and size caps. Returns the segment ids deleted.
    ///
    /// `limit` bounds ONE call. The caller runs a delete cascade over every id returned — which
    /// touches the transcript, follow-ups, AI outputs, recaps and the search index, and regroups
    /// — so an unbounded sweep after a big policy change (365 days down to 7, with months of
    /// audio on disk) would hold its caller open for minutes. Bounded, the backlog drains over
    /// consecutive sweeps instead, exactly as the enrichment backlog does. The default is
    /// unbounded, for the startup and maintenance paths that are not inside the pipeline.
    public func enforce(limit: Int = .max) async throws -> [String] {
        var deleted: [String] = []
        guard limit > 0 else { return deleted }
        let openIds = await store.openSegmentIds

        // Age cap first. Audio the migration importer recovered from `quarantine/` is exempt:
        // it is older than the window by definition (that is why it was orphaned long enough to
        // outlive its sidecar), so applying the age rule would delete it again on the first
        // sweep after recovery. Nothing is done behind the user's back — the retention SETTING
        // is untouched and still governs every other segment, the size cap below still applies
        // to recovered audio, and a manual delete still removes it.
        let now = nowMs()
        var segments = await store.listSegments()
        for meta in segments
        where !openIds.contains(meta.segmentId) && !meta.isRecovered
            && now - meta.receivedAtMs > config.maxAgeMs
        {
            try await store.deleteSegment(meta.segmentId)
            deleted.append(meta.segmentId)
            if deleted.count >= limit {
                logAgeSweep(deleted.count)
                return deleted
            }
        }
        logAgeSweep(deleted.count)

        // Size cap: delete oldest fully-transcribed first, then oldest untranscribed, and
        // recovered audio last of all; the open segment is never deleted.
        //
        // The cap is on what this phone holds, so a recording whose audio has moved to iCloud is
        // not a candidate: deleting it frees nothing here. They used to be, and being the oldest
        // transcribed audio they went first, every one of them, without the total moving.
        //
        // The store's own total settles the usual case, a library under its cap. Asking the file
        // system about every log took a look at 7,640 files on every launch to learn that nothing
        // had to go. Recovery has already checked those sizes against the files, and a total that
        // is over is still measured file by file below before anything is deleted.
        var openBytes: Int64 = 0
        for id in openIds { openBytes += await store.logSizeBytes(id) }
        if await store.closedAudioBytesOnPhone() + openBytes <= config.maxTotalBytes {
            return deleted
        }
        segments = await store.listSegments()
        var localBytes: [String: Int64] = [:]
        for meta in segments {
            localBytes[meta.segmentId] = await store.logSizeBytes(meta.segmentId)
        }
        var total = localBytes.values.reduce(0, +)
        if total <= config.maxTotalBytes { return deleted }
        let overCapBy = total - config.maxTotalBytes
        let candidates = segments
            .enumerated()
            .filter { !openIds.contains($0.element.segmentId) && localBytes[$0.element.segmentId, default: 0] > 0 }
            .sorted { a, b in
                // Recovered audio is evicted LAST. The age cap already exempts it (see above);
                // letting the size cap take it first would undo a migration recovery the user
                // deliberately performed — audio that exists nowhere else, and that is older than
                // everything around it, so an "oldest first" rule would target it immediately. It
                // is still evictable: this is an ordering, not a second exemption, so a spool over
                // the cap with nothing but recovered audio in it still shrinks.
                if a.element.isRecovered != b.element.isRecovered {
                    return b.element.isRecovered  // not-recovered first
                }
                if a.element.isFullyTranscribed != b.element.isFullyTranscribed {
                    return a.element.isFullyTranscribed  // transcribed first
                }
                if a.element.receivedAtMs != b.element.receivedAtMs {
                    return a.element.receivedAtMs < b.element.receivedAtMs
                }
                return a.offset < b.offset  // stable, matching Kotlin's sortedWith
            }
            .map(\.element)
        let beforeSizeCap = deleted.count
        for meta in candidates {
            if total <= config.maxTotalBytes || deleted.count >= limit { break }
            total -= localBytes[meta.segmentId, default: 0]
            try await store.deleteSegment(meta.segmentId)
            deleted.append(meta.segmentId)
        }
        let bySize = deleted.count - beforeSizeCap
        if bySize > 0 {
            // The size cap is opt-in, so this is a limit the user set — but it is still the only
            // record of WHICH recordings it took.
            log(
                "retention: size cap evicted \(bySize) segment(s) — spool was "
                    + "\(overCapBy / (1024 * 1024)) MB over the \(config.maxTotalBytes / (1024 * 1024)) MB cap"
            )
        }
        return deleted
    }

    private func logAgeSweep(_ count: Int) {
        guard count > 0 else { return }
        let days = config.maxAgeMs / 86_400_000
        log("retention: age cap evicted \(count) segment(s) older than \(days) day(s)")
    }

    /// The free-space reading, remembered for a while.
    ///
    /// `URL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])` is not a
    /// stat call: it asks CacheDelete to size every purgeable cache on the volume, tens of
    /// milliseconds of work in another process and this one. It was being asked on every
    /// checkpoint (twice, for the flags and the hint) and on every diagnostics refresh -- a
    /// 45-second CPU profile of the backgrounded app showed 6% of a core inside it. Free space
    /// does not change meaningfully inside half a minute, and every consumer of this value is a
    /// hint or a floor with hundreds of megabytes of margin.
    public static let freeSpaceCacheMs: Int64 = 30_000
    private let freeSpaceCache = FreeSpaceCache()

    private func freeBytes() -> Int64 {
        freeSpaceCache.value(nowMs: nowMs(), ttlMs: Self.freeSpaceCacheMs) { freeSpace.freeBytes() }
    }

    public var lowStorage: Bool { freeBytes() < config.lowStorageFloorBytes }
    public var pauseRequested: Bool { freeBytes() < config.pauseFloorBytes }

    public func receiverFlags() -> UInt32 {
        var flags: UInt32 = 0
        if lowStorage { flags |= ProtocolConstants.receiverFlagLowStorage }
        if pauseRequested { flags |= ProtocolConstants.receiverFlagPauseRequested }
        return flags
    }

    public func freeStorageHintKb() -> UInt32 {
        let kb = freeBytes() / 1024
        if kb >= Int64(UInt32.max) { return UInt32.max }
        return UInt32(max(kb, 0))
    }
}

/// A value remembered for `ttlMs` of the injected clock. Thread-safe; the reader runs outside the
/// lock so a slow query never serialises callers behind it.
final class FreeSpaceCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: Int64?
    private var cachedAtMs: Int64 = 0

    func value(nowMs: Int64, ttlMs: Int64, read: () -> Int64) -> Int64 {
        let hit: Int64? = lock.withLock {
            guard let cached, nowMs - cachedAtMs < ttlMs, nowMs >= cachedAtMs else { return nil }
            return cached
        }
        if let hit { return hit }
        let fresh = read()
        lock.withLock {
            cached = fresh
            cachedAtMs = nowMs
        }
        return fresh
    }
}
