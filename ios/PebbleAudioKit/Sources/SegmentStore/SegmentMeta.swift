import Foundation
import WireProtocol

// Port of `core/storage/.../SegmentMeta.kt`.
//
// JSON compatibility note: the KMP app wrote these sidecars with kotlinx.serialization and
// `encodeDefaults = false`, so any field whose value equals its Kotlin default (including
// nullable fields that are null) is OMITTED from the JSON, and unsigned fields serialize as
// unsigned decimals. The custom Codable implementations below reproduce that exactly — the
// migration importer reads files the old app wrote, and the old app's parser must remain able
// to read ours.

/// Sidecar metadata for one segment, persisted as `segments/<segment_id>.meta.json` via
/// temp-file + atomic rename. The frame log (`.spxlog`) is the durable source of truth for
/// frames; recovery reconciles this meta against it.
public struct SegmentMeta: Equatable, Sendable {
    public var segmentId: String
    public var streamId: UInt32
    public var protocolVersion: Int
    public var codecIdRaw: UInt8
    public var channels: Int
    public var frameSamples: Int
    public var sampleRateHz: UInt32
    public var bitRateBps: UInt32
    public var frameDurationMs: Int
    /// Watch wall clock at stream start (UTC ms).
    public var startTimeMs: UInt64
    /// Watch monotonic clock at stream start (ms).
    public var startMonotonicMs: UInt64
    /// Phone wall clock when the segment was opened (ms).
    public var receivedAtMs: Int64
    public var firstSequence: UInt32?
    public var lastSequence: UInt32?
    public var firstSampleIndex: UInt64?
    public var lastSampleIndexExclusive: UInt64?
    /// Phone wall clock when the frame ending at `lastSampleIndexExclusive` was stored: with
    /// `receivedAtMs`, the arrival evidence that places a paused sample clock
    /// (`sampleClockAnchorMs`). NEW 2026-10-26; nil in older sidecars, and omitted when nil.
    public var headReceivedAtMs: Int64?
    /// The watch's own reading of the stream's capture clock (STREAM_TIME), the newest the phone
    /// had while this recording was open. Audio the watch held is placed by it, not by when it
    /// arrived (`sampleClockAnchorMs`). NEW 2026-12-10; nil in older sidecars and from a watch
    /// that does not send it, and omitted when nil.
    public var watchClock: WatchClockMeta?
    public var frameCount: Int64
    /// Bytes of the segment's frame log on disk (as of the last meta flush).
    public var logBytes: Int64
    public var gaps: [GapMeta]
    /// Nil while the segment is open.
    public var closeReason: CloseReasonMeta?
    /// Phone wall clock when this segment was closed, or nil while open/legacy.
    public var closedAtMs: Int64?
    public var transcriptionState: TranscriptionState
    public var provenance: ProvenanceMeta?
    /// Highest sequence persisted in this stream BEFORE this segment existed (set on rotation
    /// successors). A post-RESUME spool rewind can re-send frames older than this segment; while
    /// the segment is still empty its own `lastSequence` is nil, so this floor keeps those
    /// already-persisted frames from being appended again as duplicates.
    public var dedupeFloorSequence: UInt32?
    /// IANA timezone id of the phone at segment open (Q16 — all display anchors where
    /// recorded). NEW in the rebuild: files written by the KMP app lack it (decodes nil,
    /// callers fall back to the device's current zone per plan 6.4), and nil is omitted on
    /// encode so migration-read files round-trip byte-identically.
    public var recordedTimeZone: String?
    /// Phone wall clock when this segment's audio was RECOVERED from `quarantine/` by the
    /// migration importer (nil for ordinary segments). Two consequences, both deliberate:
    ///  - the retention AGE sweep skips it. Recovered audio is by definition already older
    ///    than the window that let it be orphaned, so the very next sweep would delete it
    ///    again and make the recovery pointless. The size cap still applies, and the user can
    ///    still delete it by hand — only the automatic age rule is waived, and only for the
    ///    files this recovery restored.
    ///  - it marks the metadata as RECONSTRUCTED where no sidecar survived: extents come from
    ///    the frame log, and holes in the sequence space are recorded as explicit
    ///    `sequence_skip` loss because a lost sidecar cannot prove they were quiet.
    public var recoveredAtMs: Int64?
    /// Set when this segment's frame log was moved into the app's iCloud Drive container by
    /// `ColdAudioTier` (CompanionRuntime). The sidecar, the transcript and everything derived
    /// stay on the phone; only the audio bytes travel, and `SegmentStore.readFrames` reads them
    /// from the container while they are downloaded. Nil for audio that lives here.
    public var coldStorage: ColdStorageMeta?
    /// Which watch recorded this, as the watch list names it (`w2`, `w3`, …). Nil is the first
    /// watch, `w1`: it is never written for that one, so every sidecar from before there could be
    /// two reads, and keeps its bytes, exactly as it did. Setting `w1` stores nil.
    public var watchId: String? {
        didSet { if watchId == Self.firstWatchId { watchId = nil } }
    }

    /// The watch that captured this, by what it said about itself. `watchId` cannot stand for it:
    /// a watch can be taken off the list, and the first one's id passes to whichever comes after
    /// it. Nil in older sidecars, and omitted when nil. For the record only: nothing is grouped,
    /// matched, transcribed, or shown by it.
    public var capturedBy: CapturedByMeta?

    /// The name of the watch a sidecar does not name.
    public static let firstWatchId = "w1"
    /// The watch that recorded this, first watch included.
    public var watch: String { watchId ?? Self.firstWatchId }

    public init(
        segmentId: String,
        streamId: UInt32,
        protocolVersion: Int,
        codecIdRaw: UInt8,
        channels: Int,
        frameSamples: Int,
        sampleRateHz: UInt32,
        bitRateBps: UInt32,
        frameDurationMs: Int,
        startTimeMs: UInt64,
        startMonotonicMs: UInt64,
        receivedAtMs: Int64,
        firstSequence: UInt32? = nil,
        lastSequence: UInt32? = nil,
        firstSampleIndex: UInt64? = nil,
        lastSampleIndexExclusive: UInt64? = nil,
        headReceivedAtMs: Int64? = nil,
        watchClock: WatchClockMeta? = nil,
        frameCount: Int64 = 0,
        logBytes: Int64 = 0,
        gaps: [GapMeta] = [],
        closeReason: CloseReasonMeta? = nil,
        closedAtMs: Int64? = nil,
        transcriptionState: TranscriptionState = .pending,
        provenance: ProvenanceMeta? = nil,
        dedupeFloorSequence: UInt32? = nil,
        recordedTimeZone: String? = nil,
        recoveredAtMs: Int64? = nil,
        coldStorage: ColdStorageMeta? = nil,
        watchId: String? = nil,
        capturedBy: CapturedByMeta? = nil
    ) {
        self.segmentId = segmentId
        self.streamId = streamId
        self.protocolVersion = protocolVersion
        self.codecIdRaw = codecIdRaw
        self.channels = channels
        self.frameSamples = frameSamples
        self.sampleRateHz = sampleRateHz
        self.bitRateBps = bitRateBps
        self.frameDurationMs = frameDurationMs
        self.startTimeMs = startTimeMs
        self.startMonotonicMs = startMonotonicMs
        self.receivedAtMs = receivedAtMs
        self.firstSequence = firstSequence
        self.lastSequence = lastSequence
        self.firstSampleIndex = firstSampleIndex
        self.lastSampleIndexExclusive = lastSampleIndexExclusive
        self.headReceivedAtMs = headReceivedAtMs
        self.watchClock = watchClock
        self.frameCount = frameCount
        self.logBytes = logBytes
        self.gaps = gaps
        self.closeReason = closeReason
        self.closedAtMs = closedAtMs
        self.transcriptionState = transcriptionState
        self.provenance = provenance
        self.dedupeFloorSequence = dedupeFloorSequence
        self.recordedTimeZone = recordedTimeZone
        self.recoveredAtMs = recoveredAtMs
        self.coldStorage = coldStorage
        self.watchId = watchId == Self.firstWatchId ? nil : watchId
        self.capturedBy = capturedBy
    }

    public var isOpen: Bool { closeReason == nil }

    /// When THIS segment's first sample was recorded, in wall-clock ms.
    ///
    /// `startTimeMs` is a STREAM anchor — the wall clock of sample index 0 — so it is the right
    /// answer only for a segment that begins at the stream's birth. Every mid-stream segment (a
    /// reattach, or any of the 15-minute rotation successors) starts `firstSampleIndex` samples
    /// later, and using the raw field for it files the recording under the stream's start instead
    /// of its own: across Roger's 88-day export the two differ by a median of 1 h and a maximum of
    /// 24.4 h. Anything that wants "when did this recording happen" — day bucketing, recaps,
    /// citations, coverage — wants this, not `startTimeMs`.
    ///
    /// `receivedAtMs` is the ceiling, for the same reason `ConversationGrouper.segmentStartMs`
    /// uses it: audio cannot have been recorded after the phone received it. Spooled backfill
    /// legitimately anchors earlier and still does.
    public var startWallMs: Int64 {
        guard let first = firstSampleIndex, sampleRateHz > 0 else { return receivedAtMs }
        let offsetMs = Int64(first * 1000 / UInt64(sampleRateHz))
        let (anchored, overflowed) = sampleClockAnchorMs.addingReportingOverflow(offsetMs)
        return overflowed ? receivedAtMs : min(anchored, receivedAtMs)
    }

    /// Earlier than anything this app could have recorded (2020-01-01 UTC).
    public static let earliestPlausibleWallMs: Int64 = 1_577_836_800_000

    /// How long a frame takes to reach the phone when nothing holds it up: the 5th percentile of
    /// the arrival lag (`sampleClockLagMs`) across the 2,954 recordings of the 2026-10-26
    /// backup was 2.4 s, the 1st 1.4 s. A recording is placed this long before its arrival
    /// evidence (`sampleClockAnchorMs`).
    public static let deliveryMs: Int64 = 2_000

    /// The wall clock of sample index 0, as every sample → wall mapping must read it
    /// (`startWallMs`, `ConversationGrouper.wallMs(ofSample:in:)`): `startTimeMs`, unless the
    /// watch's clock was not set when the stream began, or its sample clock has fallen behind.
    ///
    /// A watch that has just been reset counts from its own epoch, 2010-01-01, until a phone
    /// sets its time, and the stream's birth clock is captured once and resent verbatim on every
    /// RESUME — so a stream begun in that window dates every recording in it to 2010. On the
    /// 2026-09-18 backup that was 38 recordings, a day recap keyed 2009-12-31 and another keyed
    /// 2010-01-01, sent on to the archive server. Audio cannot be that much older than its
    /// arrival (the watch's spool holds about a minute), so such a recording is placed at its
    /// arrival instead: its first sample at `receivedAtMs`, everything after it by the sample
    /// count, as the migration importer re-anchors (`LegacyImporter.clampedStartTimeMs`).
    ///
    /// The sample count is not a wall clock either. The watch is meant to advance it through
    /// every pause, but it falls behind while the microphone cycles through stationary listen
    /// windows, and never catches up within the stream. On G17 (stream 3254668809) recordings
    /// arrived 27–30 s after their sample-clock time for days, then fell back about a minute an
    /// hour overnight to 910 s by 2026-10-26 05:26Z, filing everything after that 15 minutes
    /// early with its transcript, its day and its marked moments. It is not one stream: in the
    /// 2026-10-26 backup the median recording trailed its arrival by 37 s, a quarter by more than
    /// 89 s, and every multi-day stream since September reached minutes. So every recording is
    /// placed by its own arrival evidence (`sampleClockLagMs`): `deliveryMs` before it.
    ///
    /// Continuous, not past a threshold: a 60 s cut-off was tried against that backup, and
    /// recordings whose lag wandered across it jumped a minute against their neighbours (103
    /// overlaps between consecutive recordings of a stream, up to 65 s). Placed continuously,
    /// consecutive recordings still meet: overlaps p90 0.2 s, at most 5 s; the stretches between
    /// them are the time the clock lost inside the earlier one, one of them an hour.
    ///
    /// Spooled backfill legitimately arrives late, and with quiet skipped the watch's 98 s of
    /// spool can span several minutes. It is not shifted because the lag is the LEAST the
    /// recording shows: the spool drains in under half a minute, after which the newest frame
    /// (`headReceivedAtMs`, or `closedAtMs` in older sidecars) arrives on time, while a clock
    /// that fell behind never catches up. Only an open recording still draining its backlog can
    /// be placed late, until its next sidecar flush shows the catch-up.
    ///
    /// Per recording, from its own sidecar, so every reader agrees without seeing the rest of
    /// the stream. Repaired on read, like `repairedStartTimeMs`: the sidecar keeps what the
    /// watch sent.
    ///
    /// Arrival says nothing true about audio the watch HELD: with its spool in external memory
    /// a watch out of reach keeps minutes of it, and all of that arrives at once, late, with no
    /// on-time frame after it in the same recording to show the least lag. So where the watch
    /// has said how its capture clock stands (`watchClock`, STREAM_TIME), that reading places
    /// the recording and arrival is not consulted: it measures the same slip of the sample
    /// clock, on the watch, without the wait in between.
    public var sampleClockAnchorMs: Int64 {
        let stored = Int64(bitPattern: startTimeMs)
        guard receivedAtMs >= Self.earliestPlausibleWallMs, let first = firstSampleIndex,
            let firstMs = Self.sampleOffsetMs(first, rateHz: sampleRateHz)
        else { return stored }
        if let byWatch = watchClockAnchorMs(firstMs: firstMs) { return byWatch }
        if stored < Self.earliestPlausibleWallMs { return receivedAtMs - firstMs }
        guard let lag = sampleClockLagMs, lag > Self.deliveryMs else { return stored }
        return stored + (lag - Self.deliveryMs)
    }

    /// The longest audio can plausibly have waited on the watch before reaching the phone, unless
    /// the watch's clock was checked against the phone's. A reading nobody checked that dates a
    /// recording further back than this is a wrong clock, not held audio, and is not used.
    ///
    /// A watch that was put away can come back with audio days old, and its clock is the only
    /// thing that knows which day. `WatchClockMeta.isChecked` says the two clocks agreed when it
    /// handed the audio over, and then the reading is believed however old the audio is.
    public static let longestHeldMs: Int64 = 24 * 60 * 60 * 1_000

    /// The wall clock of sample index 0 by the watch's own reading of its capture clock, or nil
    /// when there is none, the watch's clock was not set, or the reading is not believable for
    /// this recording (`longestHeldMs`).
    private func watchClockAnchorMs(firstMs: Int64) -> Int64? {
        guard let watchClock, watchClock.wallMs >= Self.earliestPlausibleWallMs,
            let readingMs = Self.sampleOffsetMs(watchClock.sampleIndex, rateHz: sampleRateHz)
        else { return nil }
        let (anchor, underflow) = watchClock.wallMs.subtractingReportingOverflow(readingMs)
        let (start, overflow) = anchor.addingReportingOverflow(firstMs)
        guard !underflow, !overflow,
            receivedAtMs - start <= Self.longestHeldMs
                || watchClock.isChecked && start >= Self.earliestPlausibleWallMs
        else { return nil }
        return anchor
    }

    /// Whether the watch's own clock places this recording, and not its arrival.
    var isPlacedByWatchClock: Bool {
        guard let first = firstSampleIndex,
            let firstMs = Self.sampleOffsetMs(first, rateHz: sampleRateHz)
        else { return false }
        return watchClockAnchorMs(firstMs: firstMs) != nil
    }

    /// A mark's time on the clock its recording is placed on, from the two the watch gives it:
    /// the stream's sample clock at the mark, and the watch's own clock. A recording sits where
    /// its arrival puts it (`sampleClockAnchorMs`), which is the watch's clock give or take the
    /// delivery time, so a mark goes there too — unless the sample clock is the later of the
    /// two, as it is in a healthy stream. Applied as marks arrive and, once, to those already
    /// stored (`MomentStore.repairPausedClockMarks`).
    public static func markWallMs(sampleClockMs: Int64, watchClockMs: Int64) -> Int64 {
        guard watchClockMs >= earliestPlausibleWallMs, sampleClockMs >= earliestPlausibleWallMs,
            watchClockMs - sampleClockMs > deliveryMs
        else { return sampleClockMs }
        return watchClockMs
    }

    /// How far this recording's sample clock trails its arrival on the phone: the least of what
    /// its first frame and its newest frame show (`sampleClockAnchorMs`). Delivery time is in
    /// it too, normally a few seconds. Nil without frames or a usable watch clock.
    public var sampleClockLagMs: Int64? {
        let stored = Int64(bitPattern: startTimeMs)
        guard stored >= Self.earliestPlausibleWallMs, let first = firstSampleIndex,
            let firstMs = Self.sampleOffsetMs(first, rateHz: sampleRateHz)
        else { return nil }
        func lag(arrivedAtMs: Int64, sampleMs: Int64) -> Int64? {
            let (wall, overflow) = stored.addingReportingOverflow(sampleMs)
            let (lag, underflow) = arrivedAtMs.subtractingReportingOverflow(wall)
            return overflow || underflow ? nil : lag
        }
        let atOpen = lag(arrivedAtMs: receivedAtMs, sampleMs: firstMs)
        let atHead = (headReceivedAtMs ?? closedAtMs).flatMap { arrived in
            lastSampleIndexExclusive.flatMap { Self.sampleOffsetMs($0, rateHz: sampleRateHz) }
                .flatMap { lag(arrivedAtMs: arrived, sampleMs: $0) }
        }
        return [atOpen, atHead].compactMap { $0 }.min()
    }

    /// `index` samples in ms, or nil when that cannot be represented.
    private static func sampleOffsetMs(_ index: UInt64, rateHz: UInt32) -> Int64? {
        guard rateHz > 0 else { return nil }
        let (scaled, overflow) = index.multipliedReportingOverflow(by: 1000)
        guard !overflow else { return nil }
        let ms = scaled / UInt64(rateHz)
        return ms <= UInt64(Int64.max) ? Int64(ms) : nil
    }

    /// True for audio restored from `quarantine/` by the migration importer.
    public var isRecovered: Bool { recoveredAtMs != nil }

    /// Bytes counted as audio on this phone. While a cold copy is uploading, its recorded size
    /// is the local size too. An open recording is counted when it closes.
    public var closedAudioOnPhoneBytes: Int64 {
        guard !isOpen else { return 0 }
        if let coldStorage { return coldStorage.isEvicted ? 0 : coldStorage.bytes }
        return logBytes
    }

    /// Terminal-success transcription states only. Disabled is deliberately NOT terminal: a
    /// segment that could not be transcribed because no provider was usable becomes eligible
    /// again once one is (model downloaded, key added, mode changed).
    public var isFullyTranscribed: Bool {
        transcriptionState == .complete || transcriptionState == .noSpeech
    }

    /// Whether a durable transcript on disk describes this segment AS IT NOW STANDS, so it may
    /// stand in for the live preview and supersede it.
    ///
    /// Not the same question as "is there a transcript file". A segment the app closed as
    /// interrupted on a relaunch can be transcribed within seconds and then reattached by the
    /// watch's RESUME: it records on for another quarter of an hour with the first minute's
    /// transcript still in the store. Reading that file as the segment's transcript dropped the
    /// live preview for the open recording and showed the first minute's words followed by
    /// "quiet" for everything after. An open segment therefore never has a current transcript,
    /// and a closed one only once its transcription has settled again (the reattach resets the
    /// state to Pending, and it stays there until the requeued run lands).
    public var hasCurrentTranscript: Bool {
        !isOpen && isFullyTranscribed
    }
}

extension SegmentMeta: Codable {
    private enum CodingKeys: String, CodingKey {
        case segmentId, streamId, protocolVersion, codecIdRaw, channels, frameSamples
        case sampleRateHz, bitRateBps, frameDurationMs, startTimeMs, startMonotonicMs
        case receivedAtMs, firstSequence, lastSequence, firstSampleIndex
        case lastSampleIndexExclusive, headReceivedAtMs, watchClock, frameCount, logBytes, gaps
        case closeReason, closedAtMs
        case transcriptionState, provenance, dedupeFloorSequence, recordedTimeZone
        case recoveredAtMs, coldStorage, watchId, capturedBy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        segmentId = try c.decode(String.self, forKey: .segmentId)
        streamId = try c.decode(UInt32.self, forKey: .streamId)
        protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        codecIdRaw = try c.decode(UInt8.self, forKey: .codecIdRaw)
        channels = try c.decode(Int.self, forKey: .channels)
        frameSamples = try c.decode(Int.self, forKey: .frameSamples)
        sampleRateHz = try c.decode(UInt32.self, forKey: .sampleRateHz)
        bitRateBps = try c.decode(UInt32.self, forKey: .bitRateBps)
        frameDurationMs = try c.decode(Int.self, forKey: .frameDurationMs)
        startTimeMs = try c.decode(UInt64.self, forKey: .startTimeMs)
        startMonotonicMs = try c.decode(UInt64.self, forKey: .startMonotonicMs)
        receivedAtMs = try c.decode(Int64.self, forKey: .receivedAtMs)
        firstSequence = try c.decodeIfPresent(UInt32.self, forKey: .firstSequence)
        lastSequence = try c.decodeIfPresent(UInt32.self, forKey: .lastSequence)
        firstSampleIndex = try c.decodeIfPresent(UInt64.self, forKey: .firstSampleIndex)
        lastSampleIndexExclusive = try c.decodeIfPresent(UInt64.self, forKey: .lastSampleIndexExclusive)
        headReceivedAtMs = try c.decodeIfPresent(Int64.self, forKey: .headReceivedAtMs)
        watchClock = try c.decodeIfPresent(WatchClockMeta.self, forKey: .watchClock)
        frameCount = try c.decodeIfPresent(Int64.self, forKey: .frameCount) ?? 0
        logBytes = try c.decodeIfPresent(Int64.self, forKey: .logBytes) ?? 0
        gaps = try c.decodeIfPresent([GapMeta].self, forKey: .gaps) ?? []
        closeReason = try c.decodeIfPresent(CloseReasonMeta.self, forKey: .closeReason)
        closedAtMs = try c.decodeIfPresent(Int64.self, forKey: .closedAtMs)
        transcriptionState =
            try c.decodeIfPresent(TranscriptionState.self, forKey: .transcriptionState) ?? .pending
        provenance = try c.decodeIfPresent(ProvenanceMeta.self, forKey: .provenance)
        dedupeFloorSequence = try c.decodeIfPresent(UInt32.self, forKey: .dedupeFloorSequence)
        recordedTimeZone = try c.decodeIfPresent(String.self, forKey: .recordedTimeZone)
        recoveredAtMs = try c.decodeIfPresent(Int64.self, forKey: .recoveredAtMs)
        coldStorage = try c.decodeIfPresent(ColdStorageMeta.self, forKey: .coldStorage)
        let namedWatch = try c.decodeIfPresent(String.self, forKey: .watchId)
        watchId = namedWatch == Self.firstWatchId ? nil : namedWatch
        capturedBy = try c.decodeIfPresent(CapturedByMeta.self, forKey: .capturedBy)
        startTimeMs = Self.repairedStartTimeMs(
            storedStartTimeMs: startTimeMs,
            receivedAtMs: receivedAtMs,
            firstSampleIndex: firstSampleIndex,
            sampleRateHz: sampleRateHz
        )
    }

    /// Undo the mid-stream re-anchoring that older builds wrote into the sidecar.
    ///
    /// Until this was fixed, `SegmentStore.openSegmentInternal` stored
    /// `startTimeMs = receivedAtMs` for every RESUME and every 15-minute rotation successor, while
    /// `firstSampleIndex` kept counting from the stream's birth. That breaks the pair the whole
    /// timeline rests on — the wall clock of a sample is `startTimeMs + sampleIndex·1000/rate` —
    /// and adds the entire elapsed stream a second time, placing the segment that far in the
    /// FUTURE. In Roger's 88-day export it hit 169 segments (91 of them >1 min ahead of their own
    /// arrival, 413 h of phantom shift, worst case +24.4 h).
    ///
    /// The corrupted shape is exact and self-identifying: `startTimeMs == receivedAtMs` with a
    /// non-zero `firstSampleIndex`. A segment written correctly cannot look like that — with the
    /// firmware's birth clock, `startTimeMs` sits `firstSampleIndex·1000/rate` BEFORE
    /// `receivedAtMs`, so the two coincide only when that offset is zero. Recovering the birth
    /// clock as `receivedAtMs − firstSampleIndex·1000/rate` restores the invariant; it can be
    /// early by at most the spool window (~67 s) when the first frames were a backfill, which is
    /// inside the ±32 s the uncorrupted segments already show and is not comparable to the hours
    /// it replaces.
    ///
    /// Repairing on read rather than by rewriting sidecars keeps the user's files untouched and
    /// fixes the whole existing library the moment it is next loaded.
    static func repairedStartTimeMs(
        storedStartTimeMs: UInt64,
        receivedAtMs: Int64,
        firstSampleIndex: UInt64?,
        sampleRateHz: UInt32
    ) -> UInt64 {
        guard receivedAtMs > 0, sampleRateHz > 0,
              let first = firstSampleIndex, first > 0,
              storedStartTimeMs == UInt64(bitPattern: receivedAtMs)
        else { return storedStartTimeMs }
        let offsetMs = Int64(first * 1000 / UInt64(sampleRateHz))
        guard offsetMs > 0, offsetMs < receivedAtMs else { return storedStartTimeMs }
        return UInt64(bitPattern: receivedAtMs - offsetMs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(segmentId, forKey: .segmentId)
        try c.encode(streamId, forKey: .streamId)
        try c.encode(protocolVersion, forKey: .protocolVersion)
        try c.encode(codecIdRaw, forKey: .codecIdRaw)
        try c.encode(channels, forKey: .channels)
        try c.encode(frameSamples, forKey: .frameSamples)
        try c.encode(sampleRateHz, forKey: .sampleRateHz)
        try c.encode(bitRateBps, forKey: .bitRateBps)
        try c.encode(frameDurationMs, forKey: .frameDurationMs)
        try c.encode(startTimeMs, forKey: .startTimeMs)
        try c.encode(startMonotonicMs, forKey: .startMonotonicMs)
        try c.encode(receivedAtMs, forKey: .receivedAtMs)
        try c.encodeIfPresent(firstSequence, forKey: .firstSequence)
        try c.encodeIfPresent(lastSequence, forKey: .lastSequence)
        try c.encodeIfPresent(firstSampleIndex, forKey: .firstSampleIndex)
        try c.encodeIfPresent(lastSampleIndexExclusive, forKey: .lastSampleIndexExclusive)
        try c.encodeIfPresent(headReceivedAtMs, forKey: .headReceivedAtMs)
        try c.encodeIfPresent(watchClock, forKey: .watchClock)
        if frameCount != 0 { try c.encode(frameCount, forKey: .frameCount) }
        if logBytes != 0 { try c.encode(logBytes, forKey: .logBytes) }
        if !gaps.isEmpty { try c.encode(gaps, forKey: .gaps) }
        try c.encodeIfPresent(closeReason, forKey: .closeReason)
        try c.encodeIfPresent(closedAtMs, forKey: .closedAtMs)
        if transcriptionState != .pending {
            try c.encode(transcriptionState, forKey: .transcriptionState)
        }
        try c.encodeIfPresent(provenance, forKey: .provenance)
        try c.encodeIfPresent(dedupeFloorSequence, forKey: .dedupeFloorSequence)
        try c.encodeIfPresent(recordedTimeZone, forKey: .recordedTimeZone)
        try c.encodeIfPresent(recoveredAtMs, forKey: .recoveredAtMs)
        try c.encodeIfPresent(coldStorage, forKey: .coldStorage)
        try c.encodeIfPresent(watchId, forKey: .watchId)
        try c.encodeIfPresent(capturedBy, forKey: .capturedBy)
    }
}

/// One reading of a stream's capture clock against the watch's wall clock (STREAM_TIME): sample
/// `sampleIndex` of the stream was captured at `wallMs` (UTC ms) on the watch.
public struct WatchClockMeta: Codable, Equatable, Sendable {
    public var sampleIndex: UInt64
    public var wallMs: Int64
    /// The phone's clock (UTC ms) when this reading reached it, which is what checks the watch's:
    /// a reading is sent as it is taken, so the two are the same moment. Nil when nobody noted it
    /// (sidecars before 2026-12-26), and left out of the sidecar then.
    public var phoneMs: Int64?

    public init(sampleIndex: UInt64, wallMs: Int64, phoneMs: Int64? = nil) {
        self.sampleIndex = sampleIndex
        self.wallMs = wallMs
        self.phoneMs = phoneMs
    }

    /// How far apart the two clocks may stand and still count as agreeing.
    public static let checkedWithinMs: Int64 = 2 * 60 * 1_000

    /// Whether the watch's clock agreed with the phone's when this was read.
    public var isChecked: Bool {
        guard let phoneMs else { return false }
        let (apart, overflow) = wallMs.subtractingReportingOverflow(phoneMs)
        return !overflow && apart.magnitude <= UInt64(Self.checkedWithinMs)
    }
}

/// Where a closed segment's audio went when it left the phone: the app's iCloud Drive container.
/// Written by `ColdAudioTier` BEFORE the file moves, so a crash between the two leaves a mark
/// with a local log (the next sweep finishes the move) rather than a moved log with no mark
/// (which recovery would read as audio that was lost).
public struct ColdStorageMeta: Equatable, Codable, Sendable {
    /// Phone wall clock when the move was started.
    public var movedAtMs: Int64
    /// The log's size at the move — what leaving the phone frees.
    public var bytes: Int64
    /// `uploading` from the move until the upload was confirmed and the local copy evicted;
    /// `evicted` after that. A copy fetched for playback does not change the state: it is
    /// evicted again once it has sat unused for a while.
    public var state: String

    public static let stateUploading = "uploading"
    public static let stateEvicted = "evicted"

    public init(movedAtMs: Int64, bytes: Int64, state: String = ColdStorageMeta.stateUploading) {
        self.movedAtMs = movedAtMs
        self.bytes = bytes
        self.state = state
    }

    public var isEvicted: Bool { state == Self.stateEvicted }
}

public struct GapMeta: Equatable, Sendable {
    public var firstMissingSequence: UInt32
    public var missingFrameCount: UInt32
    public var firstMissingSampleIndex: UInt64
    /// "watch" (STREAM_GAP), "sequence_skip" (synthesized by the receiver), "frame_log_hole"
    /// (`UnrecordedHoles`), or "other_watch" (`originOtherWatch`).
    public var origin: String
    public var reasonRaw: Int?
    public var watchDropCounter: UInt32?

    public init(
        firstMissingSequence: UInt32,
        missingFrameCount: UInt32,
        firstMissingSampleIndex: UInt64,
        origin: String,
        reasonRaw: Int? = nil,
        watchDropCounter: UInt32? = nil
    ) {
        self.firstMissingSequence = firstMissingSequence
        self.missingFrameCount = missingFrameCount
        self.firstMissingSampleIndex = firstMissingSampleIndex
        self.origin = origin
        self.reasonRaw = reasonRaw
        self.watchDropCounter = watchDropCounter
    }

    public static let originWatch = "watch"
    public static let originSequenceSkip = "sequence_skip"
    /// Time this watch was not the one in use: nothing of it is missing, quiet or paused, because
    /// another watch was recording. Its reason field is kept as the watch sent it and decides
    /// nothing (`GapClassifier`). A build without this value reads it as loss.
    public static let originOtherWatch = "other_watch"

    public static func from(_ gap: GapRecord) -> GapMeta {
        switch gap.origin {
        case .watchReported(let reasonRaw, let watchDropCounter):
            return GapMeta(
                firstMissingSequence: gap.firstMissingSequence,
                missingFrameCount: gap.missingFrameCount,
                firstMissingSampleIndex: gap.firstMissingSampleIndex,
                origin: originWatch,
                reasonRaw: reasonRaw,
                watchDropCounter: watchDropCounter
            )
        case .sequenceSkip:
            return GapMeta(
                firstMissingSequence: gap.firstMissingSequence,
                missingFrameCount: gap.missingFrameCount,
                firstMissingSampleIndex: gap.firstMissingSampleIndex,
                origin: originSequenceSkip
            )
        }
    }
}

extension GapMeta: Codable {
    private enum CodingKeys: String, CodingKey {
        case firstMissingSequence, missingFrameCount, firstMissingSampleIndex, origin
        case reasonRaw, watchDropCounter
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        firstMissingSequence = try c.decode(UInt32.self, forKey: .firstMissingSequence)
        missingFrameCount = try c.decode(UInt32.self, forKey: .missingFrameCount)
        firstMissingSampleIndex = try c.decode(UInt64.self, forKey: .firstMissingSampleIndex)
        origin = try c.decode(String.self, forKey: .origin)
        reasonRaw = try c.decodeIfPresent(Int.self, forKey: .reasonRaw)
        watchDropCounter = try c.decodeIfPresent(UInt32.self, forKey: .watchDropCounter)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(firstMissingSequence, forKey: .firstMissingSequence)
        try c.encode(missingFrameCount, forKey: .missingFrameCount)
        try c.encode(firstMissingSampleIndex, forKey: .firstMissingSampleIndex)
        try c.encode(origin, forKey: .origin)
        try c.encodeIfPresent(reasonRaw, forKey: .reasonRaw)
        try c.encodeIfPresent(watchDropCounter, forKey: .watchDropCounter)
    }
}

public struct CloseReasonMeta: Equatable, Sendable {
    /// "stopped", "interrupted", "superseded", "rotated", or "handed_over".
    public var kind: String
    public var stopReasonRaw: Int?
    public var finalSequence: UInt32?
    public var finalSampleIndex: UInt64?

    public init(
        kind: String,
        stopReasonRaw: Int? = nil,
        finalSequence: UInt32? = nil,
        finalSampleIndex: UInt64? = nil
    ) {
        self.kind = kind
        self.stopReasonRaw = stopReasonRaw
        self.finalSequence = finalSequence
        self.finalSampleIndex = finalSampleIndex
    }

    public static let kindStopped = "stopped"
    public static let kindInterrupted = "interrupted"
    public static let kindSuperseded = "superseded"
    public static let kindRotated = "rotated"
    /// Another watch took over. Not a stop: the person did nothing, and the conversation goes on
    /// in the other watch's recording.
    public static let kindHandedOver = "handed_over"

    public static let rotated = CloseReasonMeta(kind: kindRotated)
    public static let interrupted = CloseReasonMeta(kind: kindInterrupted)
    public static let handedOver = CloseReasonMeta(kind: kindHandedOver)

    public static func from(_ reason: SegmentCloseReason) -> CloseReasonMeta {
        switch reason {
        case .stopped(let reasonRaw, let finalSequence, let finalSampleIndex):
            return CloseReasonMeta(
                kind: kindStopped,
                stopReasonRaw: reasonRaw,
                finalSequence: finalSequence,
                finalSampleIndex: finalSampleIndex
            )
        case .interrupted:
            return interrupted
        case .superseded:
            return CloseReasonMeta(kind: kindSuperseded)
        case .handedOver:
            return handedOver
        }
    }
}

extension CloseReasonMeta: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, stopReasonRaw, finalSequence, finalSampleIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        stopReasonRaw = try c.decodeIfPresent(Int.self, forKey: .stopReasonRaw)
        finalSequence = try c.decodeIfPresent(UInt32.self, forKey: .finalSequence)
        finalSampleIndex = try c.decodeIfPresent(UInt64.self, forKey: .finalSampleIndex)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(stopReasonRaw, forKey: .stopReasonRaw)
        try c.encodeIfPresent(finalSequence, forKey: .finalSequence)
        try c.encodeIfPresent(finalSampleIndex, forKey: .finalSampleIndex)
    }
}

/// Raw values match the Kotlin enum constant names, which is how kotlinx.serialization encoded
/// them into the sidecar JSON.
public enum TranscriptionState: String, Codable, CaseIterable, Sendable {
    case pending = "Pending"
    case running = "Running"

    /// Audio is uploading to the cloud provider on the background transport.
    case uploading = "Uploading"
    case complete = "Complete"
    case noSpeech = "NoSpeech"
    case failed = "Failed"
    case disabled = "Disabled"
}

/// The exact watch and firmware behind a recording, each nil until the watch has said it.
public struct CapturedByMeta: Codable, Equatable, Sendable {
    /// The board, as its firmware spells it (`obelix_pvt`, `getafix_dvt2`).
    public var hardware: String?
    /// The build (`v4.48.0-1618-gef7b0fe26`).
    public var firmware: String?

    public init(hardware: String? = nil, firmware: String? = nil) {
        self.hardware = hardware
        self.firmware = firmware
    }

    /// This with what it lacks taken from `other`, and nil when that leaves nothing known.
    func filled(from other: CapturedByMeta?) -> CapturedByMeta? {
        let all = CapturedByMeta(
            hardware: hardware ?? other?.hardware, firmware: firmware ?? other?.firmware)
        return all == CapturedByMeta() ? nil : all
    }
}

public struct ProvenanceMeta: Equatable, Codable, Sendable {
    public var fwVersionPacked: UInt32
    public var protocolVersion: Int

    public init(fwVersionPacked: UInt32, protocolVersion: Int) {
        self.fwVersionPacked = fwVersionPacked
        self.protocolVersion = protocolVersion
    }
}
