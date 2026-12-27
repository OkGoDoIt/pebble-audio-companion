import Foundation
import WireProtocol

// Port of `core/storage/.../SegmentStore.kt` (line-by-line behavioral port; the KMP class was
// single-writer with suspend entry points — here the actor provides the same serialization).

/// One decoded frame-log record (same shape as a STREAM_DATA frame entry).
public struct FrameRecord: Equatable, Sendable {
    public let sequence: UInt32
    public let sampleIndex: UInt64
    /// The recording: the first microphone's Speex frame.
    public let payload: [UInt8]
    /// The second microphone's, for the same 20 ms; empty when the watch recorded one. Kept for
    /// testing ways to use both (`tools/dual_mic`); nothing in the app listens to it.
    public let secondPayload: [UInt8]

    public init(
        sequence: UInt32, sampleIndex: UInt64, payload: [UInt8], secondPayload: [UInt8] = []
    ) {
        self.sequence = sequence
        self.sampleIndex = sampleIndex
        self.payload = payload
        self.secondPayload = secondPayload
    }
}

/// Refusals the store must never answer with a quiet no-op, because the receiver reads "nothing
/// happened" as "already durable" and checkpoints on it.
public enum SegmentStoreError: Error, Equatable {
    /// Frames or a gap arrived with no segment open to hold them.
    case noOpenSegment(streamId: UInt32)
    /// Frames or a gap arrived for a different stream than the open segment's.
    case streamMismatch(expected: UInt32, got: UInt32)
    /// Asked to rewrite the audio of a segment that is still being recorded. A delete that was
    /// told "done" here would have destroyed nothing.
    case segmentIsOpen(segmentId: String)
    /// Asked to rewrite the audio of a segment the store has no metadata for.
    case unknownSegment(segmentId: String)
    /// The replacement payload is empty or longer than a frame record can carry.
    case invalidSilenceFrame(byteCount: Int)
    /// Asked to rewrite audio that is in iCloud and not downloaded. The caller fetches it
    /// (`ColdAudioTier.fetch`) and tries again; a quiet no-op would leave audio behind a
    /// delete that reported success.
    case audioNotOnPhone(segmentId: String)
    /// A frame-log append, sidecar write or flush failed because the volume is full (ENOSPC /
    /// EDQUOT). Nothing from the failed write is stored or claimed: the receiver fails the
    /// connection on it, the watch keeps the audio, and the sidecar catches up on the next write
    /// that succeeds.
    case storageFull(segmentId: String)
    /// A frame-log append, sidecar write or flush failed for any other reason (I/O error, a
    /// handle the OS closed). Same consequences as `storageFull`.
    case writeFailed(segmentId: String, reason: String)
}

/// The last write the store could not complete, kept so Diagnostics can say so. The connection
/// that hit it was failed and nothing from it was acknowledged (see `appendFrames`); this is the
/// record of it, cleared by the next frame-log append that succeeds (a sidecar write going
/// through says nothing about room for audio).
public struct StoreWriteFailure: Equatable, Sendable {
    public var atMs: Int64
    public var segmentId: String
    /// "frame log append", "sidecar write" or "flush".
    public var operation: String
    public var reason: String
    public var isStorageFull: Bool

    public init(
        atMs: Int64, segmentId: String, operation: String, reason: String, isStorageFull: Bool
    ) {
        self.atMs = atMs
        self.segmentId = segmentId
        self.operation = operation
        self.reason = reason
        self.isStorageFull = isStorageFull
    }
}

/// Where a segment's audio is once the sidecar says it left the phone (`SegmentMeta.coldStorage`).
/// Implemented by `ColdAudioLocator` in CompanionRuntime over the app's iCloud Drive container;
/// the store only asks it questions.
public protocol ColdAudioLocating: Sendable {
    /// The cold copy's URL, or nil while the container is unreachable (no iCloud account, or
    /// iCloud Drive off for this app).
    func coldLogURL(segmentId: String) -> URL?
    /// Whether the cold copy's bytes are on this phone right now and readable.
    func isLocallyAvailable(_ url: URL) -> Bool
    /// Deletes the cold copy — from iCloud, so from every device.
    func removeColdCopy(at url: URL) throws
}

public struct SegmentStoreConfig: Sendable {
    /// Rotate the open segment after this much wall time (plan 6.2: 15 min).
    public var rotateAfterMs: Int64
    /// ... or after this many frame-log bytes (plan 6.2: 16 MB).
    public var rotateAfterBytes: Int64
    /// Reattach a RESUME stream to a recently interrupted Library segment within this window.
    public var continueInterruptedWithinMs: Int64

    public init(
        rotateAfterMs: Int64 = 15 * 60 * 1000,
        rotateAfterBytes: Int64 = 16 * 1024 * 1024,
        continueInterruptedWithinMs: Int64 = 10 * 60 * 1000
    ) {
        self.rotateAfterMs = rotateAfterMs
        self.rotateAfterBytes = rotateAfterBytes
        self.continueInterruptedWithinMs = continueInterruptedWithinMs
    }
}

/// File-backed segment storage (implementation plan Section 6.2, Decision E — encoded
/// retention). Layout under `root`:
///
/// - `segments/<segment_id>.spxlog` — append-only frame log of
///   `{u32 seq, u64 sample_index, u16 len, u8 speex[len]}` records, little-endian: the same
///   record shape as the firmware spool and the STREAM_DATA frame entry. `speex` is one frame,
///   or two when the watch recorded its second microphone as well (`SpeexFramePair`), so both
///   microphones are kept, moved to iCloud, backed up and deleted as one.
/// - `segments/<segment_id>.meta.json` — written via temp file + atomic rename.
/// - `quarantine/` — orphan files swept aside by `recover()`.
/// - `segments_index.bin` — the recovery index (`RecoveryIndex`): every sidecar as `recover()`
///   last left it, with the size and modification time of the sidecar and the size of its log.
///   The next launch trusts an entry only while both files are exactly as recorded, and reads
///   everything else. A cache, never the truth: absent, unreadable or stale, recovery reads the
///   sidecars.
///
/// One writer per watch: each watch's receiver session drives its own recording through
/// `sink(for:)`, matching ReceiverSession's sequential message handling, and the actor serializes
/// them with each other and with cross-task reads. Every watch that is streaming has at most one
/// recording open. The writing methods take the watch; leaving it out means the first one, which
/// is every watch there is on most phones.
public actor SegmentStore {

    public static let logSuffix = ".spxlog"
    public static let metaSuffix = ".meta.json"

    /// u32 seq + u64 sample_index + u16 len.
    public static let recordHeaderBytes = 14

    /// Flush the open segment's sidecar meta every ~5 s of audio (250 × 20 ms frames).
    public static let openMetaFlushFrames = 250

    private let fm = FileManager.default
    private let root: URL
    private let nowMs: @Sendable () -> Int64
    /// IANA id of the phone's time zone right now, stamped on every newly opened segment.
    private let timeZoneId: @Sendable () -> String
    private let config: SegmentStoreConfig
    /// Which watch was in use when. What a gap is about depends on it (`labelled`).
    private let watchUse: @Sendable () -> WatchUseTimeline
    private let log: @Sendable (String) -> Void

    private let segmentsDir: URL
    private let quarantineDir: URL

    /// Each watch's newest reading of its stream's capture clock (`noteStreamTime`).
    private var streamClocks: [WatchID: (streamId: UInt32, reading: WatchClockMeta)] = [:]

    /// What each watch has said on its present connection about which one it is.
    private var captureSources: [WatchID: CapturedByMeta] = [:]

    private final class OpenSegment {
        let watch: WatchID
        var meta: SegmentMeta
        let handle: FileHandle
        var logBytes: Int64
        let openedAtMs: Int64
        let start: StreamStart
        let provenance: SegmentProvenance?
        var framesSinceMetaWrite: Int = 0
        /// Bytes appended since the last fsync. Only ever read to decide whether a flush has work.
        var dirtyBytes = 0

        init(
            watch: WatchID,
            meta: SegmentMeta,
            handle: FileHandle,
            logBytes: Int64,
            openedAtMs: Int64,
            start: StreamStart,
            provenance: SegmentProvenance?
        ) {
            self.watch = watch
            self.meta = meta
            self.handle = handle
            self.logBytes = logBytes
            self.openedAtMs = openedAtMs
            self.start = start
            self.provenance = provenance
        }
    }

    /// The recording each streaming watch has open.
    private var openByWatch: [WatchID: OpenSegment] = [:]
    private var segmentCounter = 0

    /// Process-lifetime in-memory index of segment metadata, keyed by id. The read source of
    /// truth; the `*.meta.json` files are the durable mirror. Without this, `listSegments()`/
    /// `readMeta()` re-list the directory and re-parse every sidecar from disk on every call —
    /// and they are called constantly (diagnostics refresh, the UI durable reload, RESUME
    /// continuation lookups), which makes launch and steady-state O(library)-file-reads and
    /// starves the app. Nil until first built (lazily on first read, or by `recover()`).
    private var metaIndex: [String: SegmentMeta]?

    private struct LoadedRecoveryIndex {
        var index: RecoveryIndex
        /// Read from the file older builds wrote, so it is replaced whatever has changed.
        var isLegacy: Bool
    }
    /// Held only between the first read of the library and the end of `recover()`.
    private var loadedRecoveryIndex: LoadedRecoveryIndex?
    private var audioOnPhoneBytes: Int64?
    private var newlyClosedIds: Set<String> = []

    public init(
        root: URL,
        nowMs: @escaping @Sendable () -> Int64,
        timeZoneId: @escaping @Sendable () -> String = { TimeZone.current.identifier },
        config: SegmentStoreConfig = SegmentStoreConfig(),
        watchUse: @escaping @Sendable () -> WatchUseTimeline = { .firstWatchOnly },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.root = root
        self.nowMs = nowMs
        self.timeZoneId = timeZoneId
        self.config = config
        self.watchUse = watchUse
        self.log = log
        self.segmentsDir = root.appendingPathComponent("segments", isDirectory: true)
        self.quarantineDir = root.appendingPathComponent("quarantine", isDirectory: true)
    }

    /// The recordings open right now, one for each watch that is streaming.
    public var openSegmentIds: Set<String> { Set(openByWatch.values.map(\.meta.segmentId)) }

    /// The recording one watch has open, or nil.
    public func openSegmentId(of watch: WatchID) -> String? { openByWatch[watch]?.meta.segmentId }

    /// The first watch's open recording. Shorthand for the tests; anything that asks "is this
    /// recording still being written" wants `openSegmentIds`.
    package var openSegmentId: String? { openSegmentId(of: .first) }

    private func openSegment(withId segmentId: String) -> OpenSegment? {
        openByWatch.values.first { $0.meta.segmentId == segmentId }
    }

    private func isOpen(_ segmentId: String) -> Bool { openSegment(withId: segmentId) != nil }

    /// The way in for one watch's audio. See `WatchSegmentSink`.
    public nonisolated func sink(for watch: WatchID) -> WatchSegmentSink {
        WatchSegmentSink(store: self, watch: watch)
    }

    /// The directory this store lives under — the same root the transcript store, the upload
    /// job records and the staged upload bodies hang off. Immutable, so readable from anywhere.
    public nonisolated var rootURL: URL { root }

    // --- paths --------------------------------------------------------------------------------

    private nonisolated func logURL(_ segmentId: String) -> URL {
        segmentsDir.appendingPathComponent("\(segmentId)\(Self.logSuffix)", isDirectory: false)
    }

    private nonisolated func metaURL(_ segmentId: String) -> URL {
        segmentsDir.appendingPathComponent("\(segmentId)\(Self.metaSuffix)", isDirectory: false)
    }

    // --- receiving, per watch (see `WatchSegmentSink`) ----------------------------------------

    /// Opens a recording for a stream one watch just announced. Whatever that watch had open is
    /// closed first; another watch's recording is not touched.
    @discardableResult
    package func openSegment(
        start: StreamStart, receivedAtMs: Int64, provenance: SegmentProvenance?,
        watch: WatchID = .first
    ) throws -> StreamContinuation? {
        let resume = (start.flags & ProtocolConstants.streamStartFlagResume) != 0
        if resume, let open = openByWatch[watch], open.meta.streamId == start.streamId {
            if canContinue(open.meta, start: start, provenance: provenance, watch: watch) {
                // The live stream was re-announced without the phone ever seeing the segment
                // close (a receiver-side reattach after a transport blip). Keep appending to the
                // open segment; superseding it here would make reattachment impossible, because
                // only Interrupted segments are continuation candidates.
                return storedExtent(ofStream: start.streamId, watch: watch)
            }
            log(
                "audio-companion: RESUME for open stream \(start.streamId) cannot continue in "
                    + "place (\(describeContinueMismatch(open.meta, start: start, provenance: provenance, watch: watch))); superseding"
            )
        }
        try closeSegmentInternal(.from(.superseded), watch: watch)
        if try tryContinueInterruptedSegment(
            start: start, receivedAtMs: receivedAtMs, provenance: provenance, watch: watch
        ) { return storedExtent(ofStream: start.streamId, watch: watch) }
        // A RESUME that could not continue a segment still continues the STREAM: the watch's
        // sequence numbers carry on from audio that is already stored in an earlier segment, and
        // its rewind re-sends the tail of it. Say where that audio ends, so the receiver can hold
        // the reconnect to account; and give the new segment the same dedupe floor a rotation
        // successor gets, so the re-sent tail is never stored twice.
        let prior = resume ? storedExtent(ofStream: start.streamId, watch: watch) : nil
        try openSegmentInternal(
            start: start, receivedAtMs: receivedAtMs, provenance: provenance, watch: watch,
            dedupeFloorSequence: prior.map { $0.nextSequence &- 1 })
        return prior
    }

    /// Where this stream's stored audio ends: one past its highest stored sequence, and every
    /// gap already recorded beyond that. Nil when the store holds no frame of it.
    ///
    /// Stream-wide rather than per segment on purpose. The segment a RESUME reattaches can be an
    /// empty rotation successor whose predecessor holds the last frame; and a reattach that
    /// failed still continues the same sequence space. One lookup over the in-memory index, once
    /// per RESUME.
    private func storedExtent(ofStream streamId: UInt32, watch: WatchID) -> StreamContinuation? {
        var metas = ensureIndex().values.filter { $0.streamId == streamId && $0.watchId == watch.stored }
        if let open = openByWatch[watch], open.meta.streamId == streamId {
            // The live meta, not the last flushed copy: its counters move on every append.
            metas.removeAll { $0.segmentId == open.meta.segmentId }
            metas.append(open.meta)
        }
        var holder: SegmentMeta?
        for meta in metas where meta.lastSequence != nil && meta.lastSampleIndexExclusive != nil {
            if let best = holder?.lastSequence, best >= meta.lastSequence! { continue }
            holder = meta
        }
        guard let holder, let last = holder.lastSequence, last < UInt32.max,
            let nextSampleIndex = holder.lastSampleIndexExclusive
        else { return nil }
        let next = last + 1
        let recorded = metas.flatMap(\.gaps)
            .filter { $0.missingFrameCount > 0 && $0.endExclusive > UInt64(next) }
            .sorted { $0.firstMissingSequence < $1.firstMissingSequence }
            .map {
                StreamContinuation.RecordedRange(
                    firstSequence: $0.firstMissingSequence, frameCount: $0.missingFrameCount,
                    firstSampleIndex: $0.firstMissingSampleIndex)
            }
        return StreamContinuation(
            nextSequence: next, nextSampleIndex: nextSampleIndex, recordedRanges: recorded,
            continuesSameSegment: openByWatch[watch]?.meta.segmentId == holder.segmentId)
    }

    private func tryContinueInterruptedSegment(
        start: StreamStart,
        receivedAtMs: Int64,
        provenance: SegmentProvenance?,
        watch: WatchID
    ) throws -> Bool {
        let resume = (start.flags & ProtocolConstants.streamStartFlagResume) != 0
        if !resume { return false }
        if !fm.fileExists(atPath: segmentsDir.path) {
            log(
                "audio-companion: RESUME for stream \(start.streamId) found no stored segments; "
                    + "opening a new segment")
            return false
        }
        let recentlyInterrupted = listSegments().reversed().filter { meta -> Bool in
            guard let closedAt = meta.closedAtMs else { return false }
            return meta.watchId == watch.stored
                && meta.closeReason?.kind == CloseReasonMeta.kindInterrupted
                && receivedAtMs >= closedAt
                && receivedAtMs - closedAt <= config.continueInterruptedWithinMs
        }
        guard
            let candidate = recentlyInterrupted.first(where: {
                canContinue($0, start: start, provenance: provenance, watch: watch)
            })
        else {
            // Every failed reattach becomes a new Library row, so always say why it failed.
            let reason = recentlyInterrupted.first
                .map { describeContinueMismatch($0, start: start, provenance: provenance, watch: watch) }
                ?? "no segment interrupted within \(config.continueInterruptedWithinMs) ms"
            log(
                "audio-companion: RESUME for stream \(start.streamId) could not reattach "
                    + "(\(reason)); opening a new segment")
            return false
        }

        var continued = candidate
        continued.closeReason = nil
        continued.closedAtMs = nil
        // The segment is recording again, so any transcript made from its interrupted prefix
        // is stale. Reset to Pending. After the final close the transcription service requeues
        // the terminal queue task because it settled BEFORE that close
        // (`TranscriptionProcessor.settledBeforeLastClose`); the transcript file still on disk
        // is not evidence of anything. Until then nothing may treat that file as this
        // segment's transcript (`SegmentMeta.hasCurrentTranscript`).
        continued.transcriptionState = .pending
        // Made by an older build, or cut off before the watch had said. The stream is the same
        // one, and no stream outlives a restart of the watch, so the firmware is too.
        continued.capturedBy = (continued.capturedBy ?? CapturedByMeta()).filled(from: captureSources[watch])
        try writeMetaAtomically(continued)
        openByWatch[watch] = OpenSegment(
            watch: watch,
            meta: continued,
            handle: try openLogForAppend(continued.segmentId),
            logBytes: logSizeBytes(continued.segmentId),
            // Keep the original rotation budget: a blip-prone stream that reattaches every few
            // minutes must still wall-rotate at 15 min from first open, matching the in-place
            // continuation path (which keeps its original OpenSegment).
            openedAtMs: candidate.receivedAtMs,
            start: start,
            provenance: provenance
        )
        return true
    }

    /// Stream identity for reattachment is the stream id plus the codec/protocol contract and
    /// provenance. `startTimeMs`/`startMonotonicMs` are deliberately NOT compared: the watch
    /// recomputed them at send time on every RESUME re-announcement (fixed in firmware to resend
    /// the stream-birth values, but firmware already in the field still sends fresh ones), so
    /// comparing them made reattachment structurally impossible — every transport blip minted a
    /// new segment. The stored meta keeps the original stream-birth timestamps either way.
    private func canContinue(
        _ meta: SegmentMeta,
        start: StreamStart,
        provenance: SegmentProvenance?,
        watch: WatchID
    ) -> Bool {
        meta.streamId == start.streamId
            && meta.watchId == watch.stored
            && meta.protocolVersion == start.protocolVersion
            && meta.codecIdRaw == start.codecIdRaw
            && meta.channels == start.channels
            && meta.frameSamples == start.frameSamples
            && meta.sampleRateHz == start.sampleRateHz
            && meta.bitRateBps == start.bitRateBps
            && meta.frameDurationMs == start.frameDurationMs
            && meta.provenance == provenance.map {
                ProvenanceMeta(fwVersionPacked: $0.fwVersionPacked, protocolVersion: $0.protocolVersion)
            }
    }

    /// Names the first field that blocks continuation, for the reattach-failure log line.
    private func describeContinueMismatch(
        _ meta: SegmentMeta,
        start: StreamStart,
        provenance: SegmentProvenance?,
        watch: WatchID
    ) -> String {
        let expectedProvenance = provenance.map {
            ProvenanceMeta(fwVersionPacked: $0.fwVersionPacked, protocolVersion: $0.protocolVersion)
        }
        switch true {
        case meta.streamId != start.streamId:
            return "streamId \(meta.streamId) != \(start.streamId)"
        case meta.watchId != watch.stored:
            return "watch \(WatchID(stored: meta.watchId)) != \(watch)"
        case meta.protocolVersion != start.protocolVersion:
            return "protocolVersion \(meta.protocolVersion) != \(start.protocolVersion)"
        case meta.codecIdRaw != start.codecIdRaw:
            return "codecId \(meta.codecIdRaw) != \(start.codecIdRaw)"
        case meta.channels != start.channels:
            return "channels \(meta.channels) != \(start.channels)"
        case meta.frameSamples != start.frameSamples:
            return "frameSamples \(meta.frameSamples) != \(start.frameSamples)"
        case meta.sampleRateHz != start.sampleRateHz:
            return "sampleRateHz \(meta.sampleRateHz) != \(start.sampleRateHz)"
        case meta.bitRateBps != start.bitRateBps:
            return "bitRateBps \(meta.bitRateBps) != \(start.bitRateBps)"
        case meta.frameDurationMs != start.frameDurationMs:
            return "frameDurationMs \(meta.frameDurationMs) != \(start.frameDurationMs)"
        case meta.provenance != expectedProvenance:
            return "provenance \(String(describing: meta.provenance)) != \(String(describing: expectedProvenance))"
        default:
            return "no field mismatch"
        }
    }

    private func openSegmentInternal(
        start: StreamStart,
        receivedAtMs: Int64,
        provenance: SegmentProvenance?,
        watch: WatchID,
        dedupeFloorSequence: UInt32? = nil,
        capturedBy: CapturedByMeta? = nil
    ) throws {
        try fm.createDirectory(at: segmentsDir, withIntermediateDirectories: true)
        segmentCounter += 1
        let segmentId = "seg-\(receivedAtMs)-\(String(format: "%08x", start.streamId))-\(segmentCounter)"
        // `startTimeMs` anchors SAMPLE INDEX 0 of the stream — it is half of a pair, and the other
        // half is `firstSampleIndex`. The wall clock of any sample is
        // `startTimeMs + sampleIndex·1000/rate`, and the firmware guarantees it: it captures the
        // birth clock once in `prv_begin_stream_locked()`, resends it verbatim on every RESUME
        // re-announcement, and advances the sample counter through pauses (`elapsed_ms / 20`) so
        // the counter stays a wall clock. Measured against Roger's 88-day export, the 598 segments
        // that kept the firmware's value land within ±32 s of their own `receivedAtMs`. (Since
        // stationary listen windows, the counter falls behind by minutes in long streams — 15 on
        // G17 on 2026-10-26 — so `SegmentMeta.sampleClockAnchorMs` places by arrival evidence.)
        //
        // This used to re-anchor mid-stream segments at receive time, reasoning that a birth clock
        // "15 minutes (rotation successor) to hours (RESUME) old" filed them under the wrong time.
        // That broke the pair: it moved `startTimeMs` forward while leaving `firstSampleIndex`
        // counted from birth, so the whole elapsed stream got added twice and the segment landed
        // that far in the FUTURE. In the same export it hit 169 segments; 91 of them were more
        // than a minute ahead of their own arrival, 413 h of phantom shift in total, worst case
        // +24.4 h — which is the "segments hours in the future" that
        // `ConversationGrouper.segmentStartMs` clamps against, and the reason
        // `CoverageComputer`'s sample→wall mapping put whole recordings on the wrong day.
        // Rotation is the common case, not the rare one: every 15-minute successor took it, so the
        // error grew with the age of the stream.
        //
        // So keep the wire value verbatim and let the pair stay self-consistent. A segment's own
        // start is `SegmentMeta.startWallMs` (= startTimeMs + firstSampleIndex, clamped by
        // receivedAtMs), which is what every consumer wants and is now correct by construction.
        //
        // `recordedTimeZone` dates the segment in the zone it was recorded in, so a later zone
        // change does not re-zone past conversations or move their logical day. It is stamped
        // here and nowhere else: a reattached Interrupted segment keeps whatever it already had,
        // and segments written before this field was stamped (almost all of them, until
        // 2026-09-30) stay nil on purpose — a guessed zone would be indistinguishable from a
        // recorded one, and consumers already fall back to the current zone for nil. It rides
        // in the same atomic first meta write as every other field, so it changes nothing about
        // what is written when.
        var meta = SegmentMeta(
            segmentId: segmentId,
            streamId: start.streamId,
            protocolVersion: start.protocolVersion,
            codecIdRaw: start.codecIdRaw,
            channels: start.channels,
            frameSamples: start.frameSamples,
            sampleRateHz: start.sampleRateHz,
            bitRateBps: start.bitRateBps,
            frameDurationMs: start.frameDurationMs,
            startTimeMs: start.startTimeMs,
            startMonotonicMs: start.startMonotonicMs,
            receivedAtMs: receivedAtMs,
            provenance: provenance.map {
                ProvenanceMeta(fwVersionPacked: $0.fwVersionPacked, protocolVersion: $0.protocolVersion)
            },
            dedupeFloorSequence: dedupeFloorSequence,
            recordedTimeZone: timeZoneId()
        )
        meta.watchId = watch.stored
        meta.capturedBy = (capturedBy ?? CapturedByMeta()).filled(from: captureSources[watch])
        if let clock = streamClocks[watch], clock.streamId == start.streamId {
            meta.watchClock = clock.reading
        }
        try writeMetaAtomically(meta)
        openByWatch[watch] = OpenSegment(
            watch: watch,
            meta: meta,
            handle: try openLogForAppend(segmentId),
            logBytes: 0,
            openedAtMs: nowMs(),
            start: start,
            provenance: provenance
        )
    }

    private func openLogForAppend(_ segmentId: String) throws -> FileHandle {
        let url = logURL(segmentId)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }

    package func appendFrames(
        streamId: UInt32, frames: [SegmentFrame], watch: WatchID = .first
    ) throws -> [SegmentFrame] {
        // Fail LOUD, not empty. Returning `[]` here reads to the caller exactly like "all of this
        // was already persisted" (the ordinary post-RESUME dedupe result), so a session whose
        // segment was closed behind its back went on checkpointing audio that reached no disk —
        // and a checkpoint is what frees the watch's copy. There is no legitimate way to reach
        // this: a segment is opened and closed only through this sink, and rotation opens the
        // successor before returning. Throwing fails the connection, which forces a resync and
        // a fresh STREAM_START, so the watch redelivers everything it still holds.
        guard let segment = openByWatch[watch] else {
            throw SegmentStoreError.noOpenSegment(streamId: streamId)
        }
        if segment.meta.streamId != streamId {
            throw SegmentStoreError.streamMismatch(
                expected: segment.meta.streamId, got: streamId)
        }

        // A reattached stream rewinds its spool to the last checkpoint, so the first batches
        // after a RESUME can re-send frames already persisted here (the flushed-but-not-yet-
        // checkpointed tail). Drop those exact re-sends instead of appending duplicate audio —
        // EXCEPT frames that fall inside a recorded loss gap: the watch deliberately retained
        // those for exactly this recovery, so they are appended (out of file order; readFrames
        // sorts) and the gap record shrinks accordingly.
        let floor = segment.meta.lastSequence ?? segment.meta.dedupeFloorSequence
        let accepted: [SegmentFrame]
        if let floor {
            accepted = frames.filter { f in
                f.sequence > floor || segment.meta.gaps.contains { $0.containsSequence(f.sequence) }
            }
        } else {
            accepted = frames
        }
        if accepted.isEmpty { return [] }

        var writer = WireWriter(
            initialCapacity: accepted.reduce(0) {
                $0 + $1.payload.count + $1.secondPayload.count + Self.recordHeaderBytes
            })
        for frame in accepted {
            writer.u32(frame.sequence)
            writer.u64(frame.sampleIndex)
            writer.u16(frame.payload.count + frame.secondPayload.count)
            writer.bytes(frame.payload)
            writer.bytes(frame.secondPayload)
        }
        let bytes = writer.toData()
        do {
            try writeLog(segment.handle, bytes)
        } catch {
            // A failed append can leave a TORN record at the end of the log: the kernel writes
            // what fits, then refuses the rest. Cut the file back to the last byte the counters
            // cover, so the log stays parseable and the next append — or a reattach's
            // `seekToEnd` — lands where the sidecar says it does. Without this, every frame
            // appended after the tear sat behind a record `parseRecords` cannot read (it stops
            // at the first bad one): stored, invisible, and still claimed by the next checkpoint.
            // The counters are untouched, so nothing from this batch is claimed either.
            try? segment.handle.truncate(atOffset: UInt64(segment.logBytes))
            throw noteWriteFailure(
                error, segmentId: segment.meta.segmentId, operation: "frame log append")
        }
        lastWriteFailure = nil
        // Deliberately NOT fsynced here. This ran on every STREAM_DATA batch — about seven times a
        // second while the watch is streaming — and an fsync is a real flash write that blocks the
        // caller. It was the single most expensive thing on the receive path, and it was buying a
        // guarantee nothing needed at that granularity.
        //
        // The invariant is "the session checkpoints only what is flushed", and the CHECKPOINT is
        // the only thing that authorizes the watch to free its spool. So the flush belongs
        // immediately before the checkpoint, not after every append: anything written but not yet
        // flushed is still held on the watch, and a crash re-receives it on the next RESUME. The
        // durability story is unchanged; only the number of flash writes is.
        segment.dirtyBytes += bytes.count
        segment.logBytes += Int64(bytes.count)

        let refilled: [SegmentFrame]
        if let floor {
            refilled = accepted.filter { $0.sequence <= floor }
        } else {
            refilled = []
        }
        let newGaps: [GapMeta]
        if refilled.isEmpty {
            newGaps = segment.meta.gaps
        } else {
            newGaps = withRefilledSequences(
                segment.meta.gaps,
                refilled: refilled.map(\.sequence),
                frameSamples: UInt64(segment.meta.frameSamples)
            )
        }

        // Refills can land below the persisted range (a leading gap), so first* take minimums.
        let minSequence = accepted.map(\.sequence).min()!
        let maxSequence = accepted.map(\.sequence).max()!
        let minSampleIndex = accepted.map(\.sampleIndex).min()!
        let maxSampleEndExclusive =
            accepted.map(\.sampleIndex).max()! + UInt64(segment.meta.frameSamples)
        segment.meta.firstSequence = segment.meta.firstSequence.map { min($0, minSequence) } ?? minSequence
        segment.meta.lastSequence = segment.meta.lastSequence.map { max($0, maxSequence) } ?? maxSequence
        segment.meta.firstSampleIndex =
            segment.meta.firstSampleIndex.map { min($0, minSampleIndex) } ?? minSampleIndex
        if maxSampleEndExclusive > segment.meta.lastSampleIndexExclusive ?? 0 {
            segment.meta.lastSampleIndexExclusive = maxSampleEndExclusive
            // Arrival evidence for the newest sample (`SegmentMeta.sampleClockAnchorMs`).
            segment.meta.headReceivedAtMs = nowMs()
        }
        segment.meta.frameCount += Int64(accepted.count)
        segment.meta.logBytes = segment.logBytes
        segment.meta.gaps = newGaps

        // Keep the on-disk meta fresh while recording: readers (UI durations/sizes, the live
        // transcript preview) only see the sidecar file, and without periodic writes an open
        // segment's frame counters would stay at their last gap/rotate values for minutes.
        // A gap refill flushes immediately, like recordGap does for the gap it shrinks.
        segment.framesSinceMetaWrite += accepted.count
        if !refilled.isEmpty || segment.framesSinceMetaWrite >= Self.openMetaFlushFrames {
            segment.framesSinceMetaWrite = 0
            try writeMetaAtomically(segment.meta)
        }

        try maybeRotate(segment)
        return accepted
    }

    /// Subtracts refilled (re-delivered and now persisted) sequences from the recorded loss gaps,
    /// splitting a gap when the refill covers its middle. `refilled` is ascending (frames within a
    /// wire batch are consecutive); gaps keep their reason/origin metadata on both split halves.
    private func withRefilledSequences(
        _ gaps: [GapMeta],
        refilled: [UInt32],
        frameSamples: UInt64
    ) -> [GapMeta] {
        guard let firstRefilled = refilled.first else { return gaps }
        // Collapse the refill list into maximal contiguous [start, endExclusive) runs.
        var runs: [(UInt64, UInt64)] = []
        var runStart = UInt64(firstRefilled)
        var previous = runStart
        for sequence in refilled.dropFirst().map({ UInt64($0) }) {
            if sequence == previous + 1 {
                previous = sequence
                continue
            }
            runs.append((runStart, previous + 1))
            runStart = sequence
            previous = sequence
        }
        runs.append((runStart, previous + 1))

        return gaps.flatMap { gap -> [GapMeta] in
            if gap.missingFrameCount == 0 { return [gap] }
            var pieces: [(UInt64, UInt64)] = [(UInt64(gap.firstMissingSequence), gap.endExclusive)]
            for (refillStart, refillEnd) in runs {
                pieces = pieces.flatMap { piece -> [(UInt64, UInt64)] in
                    let (gapStart, gapEnd) = piece
                    if refillEnd <= gapStart || refillStart >= gapEnd { return [(gapStart, gapEnd)] }
                    var kept: [(UInt64, UInt64)] = []
                    if refillStart > gapStart { kept.append((gapStart, refillStart)) }
                    if refillEnd < gapEnd { kept.append((refillEnd, gapEnd)) }
                    return kept
                }
            }
            return pieces.map { piece -> GapMeta in
                let (pieceStart, pieceEnd) = piece
                var copy = gap
                copy.firstMissingSequence = UInt32(pieceStart)
                copy.missingFrameCount = UInt32(pieceEnd - pieceStart)
                copy.firstMissingSampleIndex =
                    gap.firstMissingSampleIndex
                    + (pieceStart - UInt64(gap.firstMissingSequence)) * frameSamples
                return copy
            }
        }
    }

    /// Records a stretch of the stream this segment holds no audio for, and why.
    ///
    ///  - LOSS: audio the receiver could not recover — a disconnection long enough that the
    ///    watch's buffer overflowed, an explicit watch pause or interruption, a dropped
    ///    notification.
    ///  - QUIET: a `silenceSuppressed` span, audio the watch deliberately did not send because it
    ///    was below its voice-activity threshold. Stored as a record like any other, never counted
    ///    as loss: every consumer classifies by reason (`GapReason.isSilence`), and the timeline
    ///    draws it as calm quiet.
    ///
    /// The record joins the list in SEQUENCE order, whatever order it arrived in, and merges only
    /// with what it really overlaps — see `normalizedSegmentGaps`.
    package func recordGap(streamId: UInt32, gap: GapRecord, watch: WatchID = .first) throws {
        // Same reasoning as `appendFrames`: a gap that lands nowhere is loss with no record of
        // it, which is the one thing this product promises never to do quietly.
        guard let segment = openByWatch[watch] else {
            throw SegmentStoreError.noOpenSegment(streamId: streamId)
        }
        if segment.meta.streamId != streamId {
            throw SegmentStoreError.streamMismatch(
                expected: segment.meta.streamId, got: streamId)
        }
        let incoming = GapMeta.from(gap)
        // Quiet is STORED, not dropped. It used to be discarded right here, while the timeline
        // (`LiveTimeline.silenceWindows` / `applyingQuiet`), Today's day strip and
        // `SegmentMediaClock` all read silence records out of this sidecar — so none of them ever
        // had one: 0 of the 2,097 records in the 2026-09-29 backup carry the reason, although
        // the flight recorder shows the watch sending them ("62 frames, reason 8", "322 frames,
        // reason 8"). Quiet never rendered as quiet, and in storage a stretch the watch chose not
        // to send was indistinguishable from a frame that was lost.
        //
        // Written immediately, like loss. It is one small sidecar write per suppression episode
        // (the watch reports 60-200 an hour, each ending on a loud frame that wakes the app
        // anyway), far below the one-per-five-seconds the periodic flush pays while speech is
        // arriving; and the in-memory index — which the loss evaluator reads to decide whether a
        // skip was really quiet — only moves when the sidecar does.
        //
        // THE WHOLE LIST, not its tail. This used to compare the incoming record with the LAST
        // stored one only, and "merged" whenever the incoming range started before that one's
        // end — without ever moving the start back. A record that arrived out of order was
        // therefore swallowed: its frames vanished from the list while the reply said it was
        // stored. That is the ordinary shape of a RESUME, not an edge case: the watch's held gap
        // notices are recorded first, and the hole BELOW them is only seen when the buffered
        // audio arrives. On 2026-09-24 17:37 seven held overflow records went in, the receiver's
        // sequence skip for 11975590..11976422 followed, and the 352 frames between the overflow
        // records were left with no record at all. Across the 858 sidecars of the 2026-09-29
        // backup only 15 sequence-skip records survived.
        segment.meta.gaps = normalizedSegmentGaps(
            segment.meta.gaps + [incoming], frameSamples: segment.meta.frameSamples)
        segment.meta.gaps = labelled(segment.meta)
        try writeMetaAtomically(segment.meta)
    }

    /// The gaps of an open recording, with the time another watch was in use marked as that. From
    /// the first write on, because an unmarked one is missing audio to everyone who reads it.
    ///
    /// Only once the watch has said how its clock stands. A watch back from being away reports
    /// what it lost ahead of the audio it held, and by arrival alone that would be placed hours
    /// late: another watch's time by mistake, and real loss hidden for good.
    private func labelled(_ meta: SegmentMeta) -> [GapMeta] {
        var placed = meta
        if placed.firstSampleIndex == nil {
            placed.firstSampleIndex = meta.gaps.first?.firstMissingSampleIndex
        }
        guard placed.isPlacedByWatchClock else { return meta.gaps }
        return watchUse().labelled(meta.gaps, in: placed)
    }

    /// The newest STREAM_TIME reading per the SegmentSink contract. It goes on the open recording
    /// at once (so a recording that is all held audio is placed right even if it closes before
    /// its next periodic sidecar write) and on every recording of the same stream opened after
    /// it, rotation successors included. A reading from an unset watch clock is dropped here.
    package func noteStreamTime(
        streamId: UInt32, sampleIndex: UInt64, wallMs: Int64, watch: WatchID = .first
    ) throws {
        guard wallMs >= SegmentMeta.earliestPlausibleWallMs else { return }
        // It was sent as it was taken, so the phone's clock now is what the watch's is checked by.
        let reading = WatchClockMeta(sampleIndex: sampleIndex, wallMs: wallMs, phoneMs: nowMs())
        streamClocks[watch] = (streamId, reading)
        guard let segment = openByWatch[watch], segment.meta.streamId == streamId,
            segment.meta.watchClock?.sampleIndex != sampleIndex
                || segment.meta.watchClock?.wallMs != wallMs
        else { return }
        let wasUnplaced = segment.meta.watchClock == nil
        segment.meta.watchClock = reading
        if wasUnplaced { segment.meta.gaps = labelled(segment.meta) }
        try writeMetaAtomically(segment.meta)
    }

    /// See `SegmentSink.noteCapturedBy`. Goes on the open recording at once where that lacks it.
    package func noteCapturedBy(_ source: CapturedByMeta, watch: WatchID = .first) {
        captureSources[watch] = source
        guard let segment = openByWatch[watch] else { return }
        let known = (segment.meta.capturedBy ?? CapturedByMeta()).filled(from: source)
        guard known != segment.meta.capturedBy else { return }
        segment.meta.capturedBy = known
        // Not worth a connection. If this write fails, the next one of this sidecar carries it.
        try? writeMetaAtomically(segment.meta)
    }

    /// Closes the recording one watch has open. No-op when it has none.
    package func closeSegment(reason: SegmentCloseReason, watch: WatchID = .first) throws {
        try closeSegmentInternal(.from(reason), watch: watch)
    }

    /// Closes every open recording, whichever watch is making it. One that cannot be closed
    /// cleanly does not keep the others open; the first such error is thrown at the end.
    public func closeAllSegments(reason: SegmentCloseReason) throws {
        var failure: Error?
        for watch in openByWatch.keys {
            do { try closeSegment(reason: reason, watch: watch) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func closeSegmentInternal(_ reason: CloseReasonMeta, watch: WatchID) throws {
        guard let segment = openByWatch.removeValue(forKey: watch) else { return }
        // Appends are not fsynced individually, so a closing segment gets one final flush. Closes
        // happen on rotation (15 min / 16 MB) and on teardown, so this costs nothing.
        try? segment.handle.synchronize()
        try segment.handle.close()
        segment.meta.closeReason = reason
        segment.meta.closedAtMs = nowMs()
        if reason == .handedOver, segment.meta.frameCount == 0, segment.meta.gaps.isEmpty {
            // A watch that is not in use announces its stream each time it connects, and most
            // times has nothing to add to it.
            return try deleteSegment(segment.meta.segmentId)
        }
        // Once more, now that the recording is placed by all of its audio, or by its arrival when
        // the watch never said how its clock stands.
        if segment.meta.firstSampleIndex != nil {
            segment.meta.gaps = watchUse().labelled(segment.meta.gaps, in: segment.meta)
        }
        do {
            try writeMetaAtomically(segment.meta)
        } catch {
            // The sidecar could not be written — a full disk, typically. The in-memory index must
            // still learn the close, with the LIVE counters: it is what a RESUME reattach and
            // `storedExtent` read, and a stale "open" entry carrying the last flushed counters
            // would set a dedupe floor below what the log really holds, so the watch's re-sent
            // tail would be appended a second time. The sidecar catches up on the next write
            // that succeeds (a reattach rewrites it); a relaunch reconciles it from the log.
            _ = ensureIndex()
            updateIndexedMeta(segment.meta)
            throw error
        }
    }

    /// Rotation (plan 6.2): close at 15 min or 16 MB; the stream continues in a new segment.
    private func maybeRotate(_ segment: OpenSegment) throws {
        let tooOld = nowMs() - segment.openedAtMs >= config.rotateAfterMs
        let tooBig = segment.logBytes >= config.rotateAfterBytes
        if !tooOld && !tooBig { return }
        let start = segment.start
        let provenance = segment.provenance
        // The successor's dedupe floor: a post-RESUME rewind can re-send the predecessor's tail
        // (its own lastSequence is still nil while empty), which must not be re-appended.
        let floor = segment.meta.lastSequence ?? segment.meta.dedupeFloorSequence
        try closeSegmentInternal(.rotated, watch: segment.watch)
        try openSegmentInternal(
            start: start, receivedAtMs: nowMs(), provenance: provenance, watch: segment.watch,
            dedupeFloorSequence: floor, capturedBy: segment.meta.capturedBy)
    }

    // --- meta persistence ---------------------------------------------------------------------

    private func writeMetaAtomically(_ meta: SegmentMeta) throws {
        let final = metaURL(meta.segmentId)
        let tmp = segmentsDir.appendingPathComponent("\(meta.segmentId)\(Self.metaSuffix).tmp")
        do {
            try faults.beforeMetaWrite?(meta.segmentId)
            try fm.createDirectory(at: segmentsDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(meta).write(to: tmp)
            try atomicMove(from: tmp, to: final)
        } catch {
            // A half-written temp is garbage either way; the final file is untouched.
            try? fm.removeItem(at: tmp)
            throw noteWriteFailure(error, segmentId: meta.segmentId, operation: "sidecar write")
        }
        // Deliberately NOT clearing `lastWriteFailure` here: a sidecar is a few hundred bytes and
        // can squeeze onto a volume that just refused a frame batch (the close after a refused
        // append writes one), and that would erase the record of the refusal while the disk is
        // still full. Only a successful frame-log append clears it.
        // Keep the in-memory index coherent. No-op until the index is built (recover() rebuilds it
        // at the end, so reconcile-writes during recovery don't each trigger a disk scan).
        updateIndexedMeta(meta)
    }

    private func updateIndexedMeta(_ meta: SegmentMeta) {
        let previous = metaIndex?[meta.segmentId]
        metaIndex?[meta.segmentId] = meta
        if let total = audioOnPhoneBytes {
            audioOnPhoneBytes = total - (previous?.closedAudioOnPhoneBytes ?? 0)
                + meta.closedAudioOnPhoneBytes
        }
        if !meta.isOpen, meta.frameCount > 0, !meta.isFullyTranscribed,
            previous == nil || previous?.isOpen == true || previous?.isFullyTranscribed == true
        {
            newlyClosedIds.insert(meta.segmentId)
        }
    }

    /// Cheap after the first request. Index updates adjust the total by the changed segment.
    public func closedAudioBytesOnPhone() -> Int64 {
        if let audioOnPhoneBytes { return audioOnPhoneBytes }
        let total = ensureIndex().values.reduce(Int64(0)) { $0 + $1.closedAudioOnPhoneBytes }
        audioOnPhoneBytes = total
        return total
    }

    /// Recent close events are a hint. The caller also reconciles from the durable index after
    /// launch and periodically so missed events cannot strand a recording.
    public func takeNewlyClosedSegments() -> [SegmentMeta] {
        let ids = newlyClosedIds
        newlyClosedIds.removeAll(keepingCapacity: true)
        return ids.compactMap { metaIndex?[$0] ?? readMetaFromDisk($0) }.sorted(by: Self.receivedBefore)
    }

    public func restoreNewlyClosedSegments(_ ids: [String]) {
        newlyClosedIds.formUnion(ids)
    }

    /// Marks transcription progress for a closed segment (used by the transcription queue).
    public func updateTranscriptionState(_ segmentId: String, _ state: TranscriptionState) throws {
        guard var meta = readMeta(segmentId) else { return }
        meta.transcriptionState = state
        try writeMetaAtomically(meta)
        openSegment(withId: segmentId)?.meta.transcriptionState = state
    }

    // --- reading ------------------------------------------------------------------------------

    // Served from the index, which is the last-flushed sidecar state — identical to what reading
    // the on-disk `*.meta.json` returned before, just without the disk I/O. The open segment's
    // live counters become visible on its periodic meta flush, exactly as they did before.
    public func readMeta(_ segmentId: String) -> SegmentMeta? { ensureIndex()[segmentId] }

    public func listSegments() -> [SegmentMeta] {
        ensureIndex().values.sorted(by: Self.receivedBefore)
    }

    private static func receivedBefore(_ a: SegmentMeta, _ b: SegmentMeta) -> Bool {
        if a.receivedAtMs != b.receivedAtMs { return a.receivedAtMs < b.receivedAtMs }
        return a.segmentId < b.segmentId
    }

    /// Lazily builds the metadata index from disk on first read (recover() rebuilds it explicitly).
    private func ensureIndex() -> [String: SegmentMeta] {
        if let metaIndex { return metaIndex }
        let built = buildIndexFromDisk()
        metaIndex = built
        return built
    }

    /// Read-only. Trusts the recovery index for every segment whose files are exactly as it
    /// recorded them and reads the sidecars of the rest; never writes anything.
    private func buildIndexFromDisk() -> [String: SegmentMeta] {
        guard fm.fileExists(atPath: segmentsDir.path) else { return [:] }
        let scan = scanSegmentsDirectory()
        let cached = loadRecoveryIndex()?.index
        var map: [String: SegmentMeta] = [:]
        for (id, stamp) in scan.metas {
            if let entry = cached?.entries[id], entry.metaStamp == stamp,
                entry.logBytes == scan.logs[id]
            {
                map[id] = entry.meta
                continue
            }
            if let meta = readMetaFromDisk(id) {
                map[id] = withNormalizedGaps(meta)
            }
        }
        return map
    }

    private func listDirectory(_ dir: URL) -> [URL] {
        let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func readMetaFromDisk(_ segmentId: String) -> SegmentMeta? {
        let url = metaURL(segmentId)
        guard fm.fileExists(atPath: url.path), let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(SegmentMeta.self, from: data)
    }

    private func withNormalizedGaps(_ meta: SegmentMeta) -> SegmentMeta {
        let normalized = normalizedSegmentGaps(meta.gaps, frameSamples: meta.frameSamples)
        if normalized == meta.gaps { return meta }
        var copy = meta
        copy.gaps = normalized
        return copy
    }

    /// Bytes of the segment's log ON THIS PHONE. Zero once the audio has left for cold storage
    /// (`ColdStorageMeta`), which is what the size cap and the Storage screen want.
    public func logSizeBytes(_ segmentId: String) -> Int64 {
        let attrs = try? fm.attributesOfItem(atPath: logURL(segmentId).path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func readFrames(_ segmentId: String) -> [FrameRecord] {
        let url = logURL(segmentId)
        if fm.fileExists(atPath: url.path), let data = try? Data(contentsOf: url) {
            // Gap refills append after later frames, so the log is not strictly ordered on
            // disk; every consumer (playback, waveform, transcription decode, export) wants
            // stream order.
            return parseRecords([UInt8](data)).records.sorted { $0.sequence < $1.sequence }
        }
        // The cold copy, when the sidecar says there is one and its bytes are on the phone.
        // Not downloaded is simply empty: a reader that needs the audio fetches it first
        // (`ColdAudioTier.fetch`), and nothing here blocks on the network.
        guard let cold = coldLogURLIfAvailable(segmentId), let data = try? Data(contentsOf: cold)
        else { return [] }
        return parseRecords([UInt8](data)).records.sorted { $0.sequence < $1.sequence }
    }

    public func deleteSegment(_ segmentId: String) throws {
        precondition(!isOpen(segmentId), "refusing to delete the open segment \(segmentId)")
        try removeIfExists(logURL(segmentId))
        // The copy in iCloud goes too — a delete that left it would keep the audio on every
        // device the account syncs to. A container that cannot be reached right now (no
        // account) leaves an orphan, which `ColdAudioTier`'s sweep removes once it can.
        if readMeta(segmentId)?.coldStorage != nil, let coldAudio,
            let url = coldAudio.coldLogURL(segmentId: segmentId)
        {
            do { try coldAudio.removeColdCopy(at: url) } catch {
                log("audio-companion: could not remove the iCloud copy of \(segmentId): \(error)")
            }
        }
        try removeIfExists(metaURL(segmentId))
        if let total = audioOnPhoneBytes, let meta = metaIndex?[segmentId] {
            audioOnPhoneBytes = total - meta.closedAudioOnPhoneBytes
        }
        metaIndex?[segmentId] = nil
        newlyClosedIds.remove(segmentId)
    }

    // --- cold storage ---------------------------------------------------------------------------

    private var coldAudio: (any ColdAudioLocating)?

    /// Installs the resolver for audio that has left the phone. Nil (the default) means every
    /// segment's audio is wherever its local log is.
    public func setColdAudioLocator(_ locator: (any ColdAudioLocating)?) { coldAudio = locator }

    /// Where this segment's log lives on the phone — whether or not it is there right now.
    public nonisolated func localLogURL(_ segmentId: String) -> URL { logURL(segmentId) }

    public func localLogExists(_ segmentId: String) -> Bool {
        fm.fileExists(atPath: logURL(segmentId).path)
    }

    /// Records (or clears, with nil) where a CLOSED segment's audio went. The sidecar write is
    /// the durable fact; the caller moves the file after it, never before.
    public func setColdStorage(_ segmentId: String, _ cold: ColdStorageMeta?) throws {
        guard !isOpen(segmentId) else {
            throw SegmentStoreError.segmentIsOpen(segmentId: segmentId)
        }
        guard var meta = readMeta(segmentId) else {
            throw SegmentStoreError.unknownSegment(segmentId: segmentId)
        }
        guard meta.closeReason != nil else {
            throw SegmentStoreError.segmentIsOpen(segmentId: segmentId)
        }
        if meta.coldStorage == cold { return }
        meta.coldStorage = cold
        try writeMetaAtomically(meta)
    }

    /// The cold copy's URL when the sidecar says the audio went there and the bytes are on the
    /// phone to read.
    private func coldLogURLIfAvailable(_ segmentId: String) -> URL? {
        guard let coldAudio, readMeta(segmentId)?.coldStorage != nil,
            let url = coldAudio.coldLogURL(segmentId: segmentId),
            coldAudio.isLocallyAvailable(url)
        else { return nil }
        return url
    }

    /// Replaces the audio of one stretch of a CLOSED segment with silence, in place: every frame
    /// whose first instant falls in `mediaRangeMs` gets `silenceFrame` as its payload, and what
    /// the second microphone heard then is removed. Returns how many frames that was.
    ///
    /// This is how part of a segment is deleted. A conversation owns a RANGE of a segment's
    /// stored audio, and the rest of the segment belongs to its neighbours, so the frames
    /// cannot simply be removed: the transcript's turn and word timings, the follow-up sources
    /// and the conversation cuts are all offsets into the segment's media clock — frame `i` of
    /// the SEQUENCE-sorted log covers `[i·20, (i+1)·20)` ms — and taking frames out would move
    /// every offset after them. Silencing keeps each frame where it is. So:
    ///
    ///  - the records are the same records: same sequence, same sample index, same order on
    ///    disk (which is not sequence order once a gap has been refilled), only the payload
    ///    differs;
    ///  - the sidecar is not touched — frame count, extents and gap records are what they were,
    ///    so `SegmentMediaClock` and every wall-clock placement are too. `logBytes` moves only
    ///    when the replacement is a different size from the frames it replaces, which for the
    ///    recorder's 25-byte frames it is not.
    ///
    /// A frame belongs to the range its START falls in, the same rule that gives a transcript
    /// turn to one conversation (`ConversationMember.contains`), so the pieces of a segment
    /// tile its frames exactly: none is silenced twice and none is left between two ranges.
    ///
    /// DURABILITY. The new log is written whole to a temp file, fsynced, and renamed over the
    /// old one, so a crash leaves the old log or the new one and never a mixture. When the size
    /// changes the log is replaced BEFORE the sidecar: a crash between the two leaves a sidecar
    /// whose `logBytes` disagrees with the file, which is exactly what `recover()` re-parses
    /// and reconciles (`needsRecoveryParse`). The recovery index needs nothing: it trusts an
    /// entry while the sidecar is untouched and the log is the size it recorded — still true
    /// here, and its cached sidecar is still right because the sidecar did not change.
    ///
    /// Refuses the open segment (its log is being appended to through an open handle) and says
    /// so by throwing: answering a delete with a quiet no-op would leave the audio in place
    /// behind a caller that believes it is gone.
    @discardableResult
    public func silenceAudio(
        _ segmentId: String, mediaRangeMs: Range<Int64>, silenceFrame: [UInt8]
    ) throws -> Int {
        guard !silenceFrame.isEmpty, silenceFrame.count <= ProtocolConstants.maxEncodedFrameBytes
        else { throw SegmentStoreError.invalidSilenceFrame(byteCount: silenceFrame.count) }
        guard !isOpen(segmentId) else {
            throw SegmentStoreError.segmentIsOpen(segmentId: segmentId)
        }
        guard let meta = readMeta(segmentId) else {
            throw SegmentStoreError.unknownSegment(segmentId: segmentId)
        }
        // A sidecar still marked open is a segment recovery has not closed yet: its counters
        // are not the log's, and a RESUME may still reattach it.
        guard meta.closeReason != nil else {
            throw SegmentStoreError.segmentIsOpen(segmentId: segmentId)
        }
        guard !mediaRangeMs.isEmpty else { return 0 }
        // The log on the phone, or the cold copy while its bytes are here. Audio that is in
        // iCloud and not downloaded cannot be rewritten in place: say so, so the caller fetches
        // it and tries again, rather than answering a delete with a quiet no-op.
        let logFile: URL
        if fm.fileExists(atPath: logURL(segmentId).path) {
            logFile = logURL(segmentId)
        } else if meta.coldStorage != nil {
            guard let cold = coldLogURLIfAvailable(segmentId) else {
                throw SegmentStoreError.audioNotOnPhone(segmentId: segmentId)
            }
            logFile = cold
        } else {
            return 0
        }
        let bytes = [UInt8](try Data(contentsOf: logFile))
        let parsed = parseRecords(bytes)
        let records = parsed.records

        // Media position = rank in sequence order (what `readFrames` hands every consumer).
        // Ties keep file order, as the stable sort there does.
        let bySequence = records.indices.sorted { a, b in
            records[a].sequence != records[b].sequence
                ? records[a].sequence < records[b].sequence : a < b
        }
        let frameMs = Int64(meta.frameDurationMs > 0 ? meta.frameDurationMs : 20)
        var silenced = [Bool](repeating: false, count: records.count)
        var count = 0
        var changed = false
        for (position, index) in bySequence.enumerated()
        where mediaRangeMs.contains(Int64(position) * frameMs) {
            silenced[index] = true
            count += 1
            if records[index].payload != silenceFrame || !records[index].secondPayload.isEmpty {
                changed = true
            }
        }
        // Nothing in range, or already silent (a delete that is being repeated): no write.
        guard changed else { return count }

        var writer = WireWriter(initialCapacity: bytes.count)
        for (index, record) in records.enumerated() {
            let payload = silenced[index] ? silenceFrame : record.payload + record.secondPayload
            writer.u32(record.sequence)
            writer.u64(record.sampleIndex)
            writer.u16(payload.count)
            writer.bytes(payload)
        }
        let rewritten = writer.toData()
        let tmp = segmentsDir.appendingPathComponent("\(segmentId)\(Self.logSuffix).tmp")
        try Self.writeDurably(rewritten, to: tmp)
        try atomicMove(from: tmp, to: logFile)
        // The rename is what destroyed the audio; make it survive a power cut too.
        Self.synchronizeDirectory(segmentsDir)

        if meta.logBytes != Int64(rewritten.count) {
            var resized = meta
            resized.logBytes = Int64(rewritten.count)
            try writeMetaAtomically(resized)
        }
        return count
    }

    /// Writes `data` to a new file at `url` and fsyncs it before returning.
    private static func writeDurably(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: url)
            throw error
        }
    }

    /// fsync a directory, so a rename inside it is durable. Best effort.
    private static func synchronizeDirectory(_ url: URL) {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    private func removeIfExists(_ url: URL) throws {
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    // --- durability ---------------------------------------------------------------------------

    /// Forces one watch's appended frames to durable storage. Called by its receiver just before it
    /// sends a CHECKPOINT — see `appendFrames` for why that is the right place and the only place,
    /// and `WatchSegmentSink` for why it is never "whatever is open".
    package func flush(watch: WatchID = .first) throws {
        guard let segment = openByWatch[watch], segment.dirtyBytes > 0 else { return }
        do {
            try faults.beforeFlush?(segment.meta.segmentId)
            try segment.handle.synchronize()
        } catch {
            throw noteWriteFailure(error, segmentId: segment.meta.segmentId, operation: "flush")
        }
        segment.dirtyBytes = 0
    }

    // --- write failures -------------------------------------------------------------------------

    /// The last write that failed, or nil once a frame-log append has succeeded since. See
    /// `StoreWriteFailure`.
    public private(set) var lastWriteFailure: StoreWriteFailure?

    /// Test seam: stand-ins for the file system failing under the store. `logWrite` replaces
    /// every frame-log append (a test can write part of the bytes and then throw, which is what
    /// ENOSPC looks like); `beforeMetaWrite` runs before every sidecar write; `beforeFlush`
    /// before every fsync. Production never sets any of them.
    package struct Faults: Sendable {
        package var logWrite: (@Sendable (FileHandle, Data) throws -> Void)?
        package var beforeMetaWrite: (@Sendable (String) throws -> Void)?
        package var beforeFlush: (@Sendable (String) throws -> Void)?

        package init(
            logWrite: (@Sendable (FileHandle, Data) throws -> Void)? = nil,
            beforeMetaWrite: (@Sendable (String) throws -> Void)? = nil,
            beforeFlush: (@Sendable (String) throws -> Void)? = nil
        ) {
            self.logWrite = logWrite
            self.beforeMetaWrite = beforeMetaWrite
            self.beforeFlush = beforeFlush
        }
    }

    private var faults = Faults()

    package func injectFaults(_ faults: Faults) { self.faults = faults }

    /// Bytes appended since the last successful flush. Test seam.
    package var unflushedBytes: Int { openByWatch.values.reduce(0) { $0 + $1.dirtyBytes } }

    private func writeLog(_ handle: FileHandle, _ bytes: Data) throws {
        if let logWrite = faults.logWrite {
            try logWrite(handle, bytes)
        } else {
            try handle.write(contentsOf: bytes)
        }
    }

    /// Records the failure and classifies it for the caller. The log line is the only place the
    /// underlying error is spelled out in full.
    private func noteWriteFailure(
        _ error: Error, segmentId: String, operation: String
    ) -> SegmentStoreError {
        let full = Self.isStorageFull(error)
        lastWriteFailure = StoreWriteFailure(
            atMs: nowMs(), segmentId: segmentId, operation: operation, reason: "\(error)",
            isStorageFull: full)
        log(
            "audio-companion: \(operation) failed for \(segmentId)"
                + (full ? " — phone storage is full" : "") + ": \(error)")
        return full
            ? .storageFull(segmentId: segmentId)
            : .writeFailed(segmentId: segmentId, reason: "\(operation): \(error)")
    }

    /// ENOSPC / EDQUOT, whether it arrives as the POSIX error itself or wrapped in a Cocoa
    /// "out of space" error with the POSIX one underneath.
    static func isStorageFull(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(ENOSPC) || nsError.code == Int(EDQUOT)
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isStorageFull(underlying)
        }
        return false
    }

    // --- corruption recovery ------------------------------------------------------------------

    /// Validates the on-disk state (plan 6.2): leftover temp files are removed, frame logs with
    /// invalid framing are truncated at the first bad record, metas are reconciled with their log
    /// (open segments become interrupted), and orphan logs are swept to `quarantine/`.
    /// Call once on startup before opening new segments.
    public func recover() throws {
        // Reconcile rather than trap.
        //
        // This was `precondition(openByWatch.isEmpty, ...)`, which is a hard crash in release builds
        // too. The intended order does hold — `CompanionRuntime.start()` awaits recovery before
        // starting the receiver — but `AppLifecycleCoordinator` is a REENTRANT actor driven by two
        // independently dispatched tasks: `.didFinishLaunching` from the composition root and
        // `.didBecomeActive` from a notification observer. While the first is suspended inside
        // `recoverStore()`, the second is free to run and calls `receiver.start()`, which can open
        // a segment before this function has finished. The invariant was incidental, not enforced,
        // and the penalty for losing the race was a launch crash.
        //
        // Closing what is open as interrupted is exactly what recovery does for an
        // open-at-crash segment anyway, so this costs nothing and removes the trap.
        try closeAllSegments(reason: .interrupted)
        guard fm.fileExists(atPath: segmentsDir.path) else { return }

        // ONE pass over the directory, and the sidecars of unchanged segments are not read at all.
        //
        // This used to read and decode every sidecar three times — the reconcile loop,
        // `normalizeGapSidecars`, then `buildIndexFromDisk` — and `stat` every log through
        // `attributesOfItem`. It is the one step the receiver waits for on every launch, while the
        // watch's ~6 s spool has nobody to send to; over the phone's 1,344 segments it measured
        // 0.6 s on a Mac and 1.6-3.7 s on the phone when nothing else was wrong. Now: one directory
        // listing that carries sizes and modification dates, and the recovery index written by the
        // previous launch. A segment whose sidecar and log are byte-for-byte as that index recorded
        // them, and which was closed then, cannot need reconciling — its meta comes from the index.
        // Everything else (a new segment, the one open at the crash, anything rewritten since, a
        // launch with no index) is read and repaired exactly as before.
        let scan = scanSegmentsDirectory()
        // Leftover atomic-write temps: the final file either exists (rename happened) or the
        // write never completed; either way the temp is garbage.
        for tmp in scan.temps { try removeIfExists(tmp) }

        let loaded = loadRecoveryIndex()
        let cached = loaded?.index
        var index: [String: SegmentMeta] = [:]
        var entries: [String: RecoveryIndex.Entry] = [:]
        var trusted = 0

        for id in scan.logs.keys.sorted() {
            let logBytes = scan.logs[id]!
            guard let stamp = scan.metas[id] else {
                try quarantine(logURL(id))
                continue
            }
            if let entry = cached?.entries[id], entry.meta.closeReason != nil,
                entry.metaStamp == stamp, entry.logBytes == logBytes
            {
                index[id] = entry.meta
                entries[id] = entry
                trusted += 1
                continue
            }
            guard let meta = readMetaFromDisk(id) else {
                try quarantine(logURL(id))
                continue
            }
            var reconciled = meta
            var finalLogBytes = logBytes
            if needsRecoveryParse(meta, logBytes: logBytes) {
                let logFile = logURL(id)
                let bytes = [UInt8]((try? Data(contentsOf: logFile)) ?? Data())
                let parsed = parseRecords(bytes)
                if parsed.validBytes < bytes.count {
                    // Truncate at the first bad record via temp + atomic rename.
                    let tmp = segmentsDir.appendingPathComponent("\(id)\(Self.logSuffix).tmp")
                    try Data(bytes[0..<parsed.validBytes]).write(to: tmp)
                    try atomicMove(from: tmp, to: logFile)
                }
                finalLogBytes = Int64(parsed.validBytes)
                reconciled = reconciledMeta(meta, records: parsed.records, logBytes: finalLogBytes)
            }
            if meta.closeReason == nil {
                // Open at the crash, so its appends were never fsynced — they are synced only
                // before a checkpoint — and a RESUME may now claim this audio to the watch as
                // stored (`streamContinuation`), which lets the watch delete its own copy. Make it
                // durable before anything can claim it. Once per crashed segment, at launch.
                Self.synchronizeFile(logURL(id))
            }
            reconciled = withNormalizedGaps(reconciled)
            var metaStamp = stamp
            if reconciled != meta {
                try writeMetaAtomically(reconciled)
                metaStamp = stampOf(metaURL(id)) ?? stamp
            }
            index[id] = reconciled
            entries[id] = RecoveryIndex.Entry(
                meta: reconciled, metaStamp: metaStamp, logBytes: finalLogBytes)
        }

        // Sidecars with no log. A meta is written BEFORE its log is created, so a crash between
        // the two leaves a sidecar describing nothing — and the real device had three. They are
        // not harmless: they appear in `listSegments`, so the Library shows a recording with no
        // audio, and until the caller filtered on `frameCount` they were enqueued for
        // transcription, where the task could only fail, exhaust its retries and sit in
        // Diagnostics forever.
        //
        // Only the ones recording ZERO frames are removed, which is provably lossless — the
        // sidecar describes no audio, so there is nothing to lose. A sidecar that claims frames
        // whose log has gone is a genuine loss and is deliberately KEPT: the audio is already
        // gone, and deleting the record of it would turn a visible gap into a silent one, which
        // this product does not do.
        for id in scan.metas.keys.sorted() where scan.logs[id] == nil {
            let stamp = scan.metas[id]!
            if let entry = cached?.entries[id], entry.logBytes == nil, entry.metaStamp == stamp {
                index[id] = entry.meta
                entries[id] = entry
                trusted += 1
                continue
            }
            guard let meta = readMetaFromDisk(id) else { continue }
            if meta.frameCount == 0 {
                try removeIfExists(metaURL(id))
                continue
            }
            let normalized = withNormalizedGaps(meta)
            var metaStamp = stamp
            if normalized != meta {
                try writeMetaAtomically(normalized)
                metaStamp = stampOf(metaURL(id)) ?? stamp
            }
            index[id] = normalized
            entries[id] = RecoveryIndex.Entry(meta: normalized, metaStamp: metaStamp, logBytes: nil)
        }

        metaIndex = index
        audioOnPhoneBytes = nil
        log("recover: \(index.count) segment(s), \(trusted) from the index, \(index.count - trusted) read")
        if shouldSaveRecoveryIndex(entries, trusted: trusted, over: loaded) {
            saveRecoveryIndex(RecoveryIndex(entries: entries))
        }
        // `metaIndex` is what everything reads from here on.
        loadedRecoveryIndex = nil
    }

    /// fsync one file by path. Best effort: a file that cannot be opened has nothing to sync.
    private static func synchronizeFile(_ url: URL) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        try? handle.synchronize()
        try? handle.close()
    }

    private func needsRecoveryParse(_ meta: SegmentMeta, logBytes: Int64) -> Bool {
        // Open-at-crash segments need frame-log reconciliation so they become explicit
        // interrupted segments and their counters match the flushed durable audio.
        meta.closeReason == nil
            // Closed segments normally wrote a final sidecar after the log closed. If the log size
            // still matches that sidecar, launch can trust the metadata instead of reparsing every
            // historical audio byte. Size drift means an append/truncate raced the final metadata
            // write, so we pay the parse cost and reconcile.
            || meta.logBytes != logBytes
    }

    /// The sidecar a log's records say it should be. Pure; the caller writes it if it differs.
    private func reconciledMeta(_ meta: SegmentMeta, records: [FrameRecord], logBytes: Int64) -> SegmentMeta {
        var reconciled = meta
        // min/max, not first/last: gap refills make the on-disk record order non-monotonic.
        reconciled.firstSequence = records.map(\.sequence).min()
        reconciled.lastSequence = records.map(\.sequence).max()
        reconciled.firstSampleIndex = records.map(\.sampleIndex).min()
        reconciled.lastSampleIndexExclusive =
            records.map { $0.sampleIndex + UInt64(meta.frameSamples) }.max()
        // Its arrival time was for the head the sidecar recorded, not one the log adds to it.
        if reconciled.lastSampleIndexExclusive != meta.lastSampleIndexExclusive {
            reconciled.headReceivedAtMs = nil
        }
        reconciled.frameCount = Int64(records.count)
        reconciled.logBytes = logBytes
        // A meta still marked open means we died with the segment open: it was interrupted.
        reconciled.closeReason = meta.closeReason ?? .interrupted
        // Stamp the close time (recovery time is the best bound) — the RESUME reattach
        // window keys off closedAtMs, and a crash-interrupted segment must be able to
        // reattach when the watch re-announces after the app relaunches.
        reconciled.closedAtMs = meta.closedAtMs ?? nowMs()
        return reconciled
    }

    // --- the recovery index -------------------------------------------------------------------

    struct DirectoryScan {
        /// Segment id -> log size.
        var logs: [String: Int64] = [:]
        /// Segment id -> sidecar stamp.
        var metas: [String: FileStamp] = [:]
        var temps: [URL] = []
    }

    private var recoveryIndexURL: URL { root.appendingPathComponent("segments_index.bin") }
    /// What builds before 2026-12-22 wrote. Read when there is no newer file, then removed.
    private var legacyRecoveryIndexURL: URL { root.appendingPathComponent("segments_index.json") }

    /// One listing, with the attributes the index is validated against. This is the whole of the
    /// per-file I/O a launch pays for a segment nothing has touched.
    private func scanSegmentsDirectory() -> DirectoryScan {
        var scan = DirectoryScan()
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let entries =
            (try? fm.contentsOfDirectory(
                at: segmentsDir, includingPropertiesForKeys: keys, options: [])) ?? []
        for url in entries {
            let name = url.lastPathComponent
            if name.hasSuffix(".tmp") {
                scan.temps.append(url)
            } else if name.hasSuffix(Self.logSuffix) {
                let id = String(name.dropLast(Self.logSuffix.count))
                scan.logs[id] = stampOf(url)?.bytes ?? 0
            } else if name.hasSuffix(Self.metaSuffix) {
                let id = String(name.dropLast(Self.metaSuffix.count))
                if let stamp = stampOf(url) { scan.metas[id] = stamp }
            }
        }
        return scan
    }

    private func stampOf(_ url: URL) -> FileStamp? {
        guard
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
            let bytes = values.fileSize
        else { return nil }
        let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        return FileStamp(bytes: Int64(bytes), modifiedUs: Int64((modified * 1_000_000).rounded()))
    }

    /// The index on disk, decoded at most once per launch: the early coverage snapshot reads the
    /// library before `recover()` does, and each used to decode the whole file for itself.
    private func loadRecoveryIndex() -> LoadedRecoveryIndex? {
        if let loadedRecoveryIndex { return loadedRecoveryIndex }
        if let data = try? Data(contentsOf: recoveryIndexURL),
            let index = RecoveryIndex(encoded: data)
        {
            loadedRecoveryIndex = LoadedRecoveryIndex(index: index, isLegacy: false)
        } else if let data = try? Data(contentsOf: legacyRecoveryIndexURL),
            let index = RecoveryIndex(legacyJSON: data)
        {
            loadedRecoveryIndex = LoadedRecoveryIndex(index: index, isLegacy: true)
        }
        return loadedRecoveryIndex
    }

    /// Whether the index is worth writing again. A launch usually finds a handful of sidecars
    /// changed since the last one, and reading those again next time costs far less than encoding
    /// and writing the whole library now. Proportional, so a small library is always current.
    private func shouldSaveRecoveryIndex(
        _ entries: [String: RecoveryIndex.Entry], trusted: Int, over cached: LoadedRecoveryIndex?
    ) -> Bool {
        guard let cached, !cached.isLegacy else { return true }
        // Read from disk this time, or gone since: whichever is more.
        let changed = max(entries.count, cached.index.entries.count) - trusted
        return changed * Self.recoveryIndexSlack > entries.count
    }

    /// One part in this many of the library may be out of date before the index is rewritten:
    /// about 60 sidecars on the phone's 7,640.
    static let recoveryIndexSlack = 128

    /// Best effort: a cache that fails to write costs the next launch a full read, nothing more.
    private func saveRecoveryIndex(_ index: RecoveryIndex) {
        do {
            let tmp = root.appendingPathComponent("segments_index.bin.tmp")
            try index.encoded().write(to: tmp)
            try atomicMove(from: tmp, to: recoveryIndexURL)
            try removeIfExists(legacyRecoveryIndexURL)
        } catch {
            log("recover: could not write the recovery index: \(error)")
        }
    }

    /// What a quarantine sweep found.
    public struct QuarantineSweep: Sendable, Equatable {
        /// Empty logs (and their stray sidecars) removed. Pure reclaimed disk.
        public var removed: Int = 0
        /// Logs that still hold parseable frames. NOT touched — that is real audio, and deleting
        /// it to tidy a directory would be the worst possible trade.
        public var retainedWithAudio: Int = 0
    }

    /// Cleans up `quarantine/`, which until now nothing ever looked at again.
    ///
    /// `recover()` moves a `.spxlog` here when its sidecar cannot be read. The only code that ever
    /// read the directory back was the one-shot legacy importer, so anything quarantined since has
    /// sat there permanently: invisible to retention (which sweeps `segments/` and has never known
    /// this exists), never recovered, never deleted. On a real device that was 5.2 MB in 33 files,
    /// the oldest from June.
    ///
    /// The sweep is deliberately asymmetric, because the two cases deserve opposite treatment. A
    /// log with no parseable frames holds nothing and is deleted. A log that still has frames is
    /// LEFT ALONE and counted, so it shows up in diagnostics rather than being quietly discarded —
    /// reconstructing a sidecar for it needs a codec template from a sibling segment, which is the
    /// importer's job, and throwing real audio away to tidy a directory would be far worse than
    /// leaving it.
    @discardableResult
    public func sweepQuarantine() -> QuarantineSweep {
        var result = QuarantineSweep()
        guard fm.fileExists(atPath: quarantineDir.path) else { return result }
        for url in listDirectory(quarantineDir)
        where url.lastPathComponent.hasSuffix(Self.logSuffix) {
            let bytes = [UInt8]((try? Data(contentsOf: url)) ?? Data())
            if parseRecords(bytes).records.isEmpty {
                let segmentId = String(url.lastPathComponent.dropLast(Self.logSuffix.count))
                try? removeIfExists(url)
                // Any sidecar the importer left beside it goes too; on its own it describes
                // audio that no longer exists.
                try? removeIfExists(
                    quarantineDir.appendingPathComponent("\(segmentId)\(Self.metaSuffix)")
                )
                result.removed += 1
            } else {
                result.retainedWithAudio += 1
            }
        }
        return result
    }

    /// Records the quiet an older build discarded, in the recordings it made (see
    /// `UnrecordedHoles.swift` for what the holes are and how each is classified).
    ///
    /// Which recordings: closed ones opened before the library's FIRST watch-reported quiet
    /// record. That record is the store's own evidence of when its build began keeping them — a
    /// commit date would be wrong by however long the phone ran the old build afterwards. With no such
    /// record anywhere there is no evidence yet, and nothing is inferred: an unexplained hole in a
    /// recording made by a build that keeps quiet could only be a receiver fault, and calling it
    /// quiet would hide it.
    ///
    /// Cost: the candidates are found from the in-memory index (`unaccountedFrameCount`, sidecar
    /// arithmetic), so once every recording is accounted for a call reads no frame log at all —
    /// never O(library) in I/O. Until then each call reads at most `maxLogBytes` of logs (always
    /// at least one), newest recordings first, since those are the days most likely to be open;
    /// the backup's 330 recordings are 190 MB. The reading happens OFF the actor, so the receiver
    /// is never held behind it, and a recording that changed meanwhile is left for the next call.
    @discardableResult
    public func accountForUnrecordedHoles(
        maxLogBytes: Int64 = 48 << 20
    ) async throws -> UnrecordedHoleRepair {
        var result = UnrecordedHoleRepair()
        let metas = ensureIndex().values
        let firstKept = metas.filter { meta in
            meta.gaps.contains { $0.origin == GapMeta.originWatch && gapReason(of: $0)?.isSilence == true }
        }.map(\.receivedAtMs).min()
        guard let firstKept else { return result }
        let candidates = metas.filter {
            $0.closeReason != nil && $0.receivedAtMs < firstKept && $0.unaccountedFrameCount > 0
        }.sorted { $0.receivedAtMs > $1.receivedAtMs }

        var budget = maxLogBytes
        for (index, snapshot) in candidates.enumerated() {
            if index > 0 && snapshot.logBytes > budget {
                result.remaining = candidates.count - index
                break
            }
            budget -= snapshot.logBytes
            let holes = await Self.unrecordedHoles(in: snapshot, log: logURL(snapshot.segmentId))
            guard !holes.isEmpty, !isOpen(snapshot.segmentId),
                readMeta(snapshot.segmentId) == snapshot
            else { continue }
            var repaired = snapshot
            repaired.gaps = normalizedSegmentGaps(
                snapshot.gaps + holes, frameSamples: snapshot.frameSamples)
            try writeMetaAtomically(repaired)
            result.repaired += 1
            for hole in holes {
                if hole.countsAsLoss {
                    result.lossFrames += Int64(hole.missingFrameCount)
                } else {
                    result.quietFrames += Int64(hole.missingFrameCount)
                }
            }
        }
        return result
    }

    /// Reads one frame log's positions and finds its holes, off the store's actor.
    private nonisolated static func unrecordedHoles(
        in meta: SegmentMeta, log url: URL
    ) async -> [GapMeta] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return unrecordedHoleRecords(in: meta, frames: SegmentFrameLog.positions([UInt8](data)))
    }

    private func quarantine(_ url: URL) throws {
        try fm.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
        try atomicMove(from: url, to: quarantineDir.appendingPathComponent(url.lastPathComponent))
    }

    private func parseRecords(_ bytes: [UInt8]) -> (records: [FrameRecord], validBytes: Int) {
        SegmentFrameLog.parse(bytes)
    }

    /// POSIX rename: atomically replaces `to` (Kotlin `FileSystem.atomicMove` semantics).
    private func atomicMove(from: URL, to: URL) throws {
        if rename(from.path, to.path) != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSFilePathErrorKey: to.path])
        }
    }
}

// --- GapMeta range helpers (private to the store in the KMP source) ---------------------------

extension GapMeta {
    var endExclusive: UInt64 { UInt64(firstMissingSequence) + UInt64(missingFrameCount) }

    func containsSequence(_ sequence: UInt32) -> Bool {
        missingFrameCount > 0
            && sequence >= firstMissingSequence
            && UInt64(sequence) < endExclusive
    }

    /// True for every record except the watch's `silenceSuppressed` quiet. An unknown or absent
    /// reason counts as loss — never silently reclassified as quiet.
    var countsAsLoss: Bool {
        guard let raw = reasonRaw,
            let reason = UInt8(exactly: raw).flatMap(GapReason.init(rawValue:))
        else { return true }
        return !reason.isSilence
    }

    /// Same origin, same reason: two records that say the same thing about their frames.
    ///
    /// Records with DIFFERENT stories are never merged. A receiver sequence skip that ends exactly
    /// where the watch's overflow record begins is two facts — "the phone saw the sequence jump
    /// here" and "the watch's buffer filled here" — and folding the second into the first erased
    /// the watch's reason from the transcript and the Library.
    func tellsTheSameStory(as other: GapMeta) -> Bool {
        origin == other.origin && reasonRaw == other.reasonRaw
    }

    /// This record extended to cover `next` as well. The start never moves: `next` starts at or
    /// after it. The watch's drop counter is cumulative, so the larger one is the newer one.
    func extended(by next: GapMeta) -> GapMeta {
        var merged = self
        let end = max(endExclusive, next.endExclusive)
        merged.missingFrameCount = UInt32(clamping: end - UInt64(firstMissingSequence))
        merged.watchDropCounter = [watchDropCounter, next.watchDropCounter].compactMap { $0 }.max()
        return merged
    }
}

/// The one shape a segment's gap list is kept in — applied on every insert, and to every old
/// sidecar as it is read.
///
/// Records live in two lanes that never merge with each other: LOSS (everything the watch or
/// the receiver reported missing) and QUIET (`silenceSuppressed`, audio the watch chose not to
/// send). Within the lists:
///
///  1. A receiver-synthesized sequence skip is cut back to the frames no watch record accounts
///     for. The watch's account of a frame — its reason, or that it was deliberately quiet — is
///     always the better one, and the receiver only ever guessed the skip from a jump in
///     sequence numbers. A skip the watch fully accounts for disappears. Frames already known to
///     be another watch's time are taken out of every other record first: the watch may well
///     report the same stretch again.
///  2. Records are ordered by first missing sequence, whatever order they arrived in.
///  3. A record that tells the same story as the one before it in its lane and overlaps or
///     touches it is merged into it, so one period stays one record however many notices
///     described it. A record with a different story keeps its own frames: where it overlaps
///     the one before, that one keeps the overlap and this one starts where it ends.
///  4. Where the watch reported the same frames as both lost and quiet, LOSS keeps them and the
///     quiet record is cut back. Quiet laid over real loss would hide it, and the firmware makes
///     the same call when it folds records ("genuine loss never inherits SilenceSuppressed").
///
/// Nothing any record claimed loses its claim: a trimmed skip's frames are claimed by the watch
/// record that trimmed it, and a trimmed quiet record's by the loss that trimmed it.
///
/// `frameSamples` places the pieces of a trimmed record on the sample clock.
func normalizedSegmentGaps(_ gaps: [GapMeta], frameSamples: Int) -> [GapMeta] {
    if gaps.isEmpty { return [] }
    let samplesPerFrame = UInt64(frameSamples > 0 ? frameSamples : 320)

    func piece(of gap: GapMeta, from: UInt64, to: UInt64) -> GapMeta {
        if from == UInt64(gap.firstMissingSequence) && to == gap.endExclusive { return gap }
        var copy = gap
        copy.firstMissingSequence = UInt32(from)
        copy.missingFrameCount = UInt32(to - from)
        copy.firstMissingSampleIndex =
            gap.firstMissingSampleIndex + (from - UInt64(gap.firstMissingSequence)) * samplesPerFrame
        return copy
    }
    /// Sorted, merged ranges of the given records.
    func coverage(_ records: [GapMeta]) -> [(UInt64, UInt64)] {
        let ranges = records.filter { $0.missingFrameCount > 0 }
            .map { (UInt64($0.firstMissingSequence), $0.endExclusive) }
            .sorted { $0.0 < $1.0 }
        var merged: [(UInt64, UInt64)] = []
        for range in ranges {
            if let last = merged.last, range.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, range.1)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
    /// The parts of `gap` outside `covered` (sorted, merged).
    func uncovered(_ gap: GapMeta, by covered: [(UInt64, UInt64)]) -> [GapMeta] {
        guard gap.missingFrameCount > 0, !covered.isEmpty else { return [gap] }
        let end = gap.endExclusive
        var pieces: [GapMeta] = []
        var cursor = UInt64(gap.firstMissingSequence)
        for range in covered where range.1 > cursor && range.0 < end {
            if range.0 > cursor { pieces.append(piece(of: gap, from: cursor, to: range.0)) }
            cursor = max(cursor, range.1)
            if cursor >= end { break }
        }
        if cursor < end { pieces.append(piece(of: gap, from: cursor, to: end)) }
        return pieces
    }
    /// Steps 2 and 3 for one lane.
    func ordered(_ lane: [GapMeta]) -> [GapMeta] {
        let sorted = lane.enumerated()
            .sorted { a, b in
                if a.element.firstMissingSequence != b.element.firstMissingSequence {
                    return a.element.firstMissingSequence < b.element.firstMissingSequence
                }
                // On a tie the watch's record goes first, so it is the one that keeps the frames.
                let rankA = a.element.origin == GapMeta.originWatch ? 0 : 1
                let rankB = b.element.origin == GapMeta.originWatch ? 0 : 1
                if rankA != rankB { return rankA < rankB }
                return a.offset < b.offset  // stable
            }
            .map(\.element)
        // Sorted input means only the latest ranged record can overlap the next one: every
        // earlier one ends at or before it starts. (A zero-count record — "extent unknown" — has
        // no range to overlap with, so it is kept where it falls and never merged.)
        var result: [GapMeta] = []
        var latestRanged: Int?
        for var gap in sorted {
            if gap.missingFrameCount > 0, let index = latestRanged {
                let last = result[index]
                let start = UInt64(gap.firstMissingSequence)
                if last.tellsTheSameStory(as: gap), start <= last.endExclusive {
                    result[index] = last.extended(by: gap)
                    continue
                }
                if start < last.endExclusive {
                    guard gap.endExclusive > last.endExclusive else { continue }  // wholly claimed
                    gap = piece(of: gap, from: last.endExclusive, to: gap.endExclusive)
                }
            }
            result.append(gap)
            if gap.missingFrameCount > 0 { latestRanged = result.count - 1 }
        }
        return result
    }

    // (1) Everything the watch accounts for, quiet included: a skip over frames the watch says
    // it chose not to send is not loss the phone discovered.
    let watchAccounted = coverage(gaps.filter { $0.origin == GapMeta.originWatch })
    let otherWatch = coverage(gaps.filter { $0.origin == GapMeta.originOtherWatch })
    var loss: [GapMeta] = []
    var quiet: [GapMeta] = []
    for gap in otherWatch.isEmpty
        ? gaps
        : gaps.flatMap({ $0.origin == GapMeta.originOtherWatch ? [$0] : uncovered($0, by: otherWatch) })
    {
        if gap.origin == GapMeta.originOtherWatch {
            loss.append(gap)
        } else if !gap.countsAsLoss {
            quiet.append(gap)
        } else if gap.origin == GapMeta.originSequenceSkip {
            loss += uncovered(gap, by: watchAccounted)
        } else {
            loss.append(gap)
        }
    }
    let lossLane = ordered(loss)
    // (4) Loss keeps any frame the watch also called quiet.
    let lossCovered = coverage(lossLane)
    let quietLane = ordered(quiet.flatMap { uncovered($0, by: lossCovered) })

    // One list, in sequence order; on a tie the loss record comes first.
    return (lossLane.map { ($0, 0) } + quietLane.map { ($0, 1) })
        .enumerated()
        .sorted { a, b in
            if a.element.0.firstMissingSequence != b.element.0.firstMissingSequence {
                return a.element.0.firstMissingSequence < b.element.0.firstMissingSequence
            }
            if a.element.1 != b.element.1 { return a.element.1 < b.element.1 }
            return a.offset < b.offset
        }
        .map(\.element.0)
}
