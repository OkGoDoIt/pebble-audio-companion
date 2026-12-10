import AudioCodec
import Foundation
import SegmentStore
import Transcription

// Port of `app/.../LiveTranscriber.kt`.

/// Incremental transcription of the currently open (still recording) segment.
///
/// The durable transcription queue only processes closed segments; this actor fills the gap the
/// user sees while a recording is ongoing: stored audio of the open segment that no live source
/// has heard yet is decoded and transcribed a chunk at a time, oldest first, into an in-memory
/// rolling preview. The preview is intentionally not durable — when the segment closes, the
/// normal queue produces the authoritative full-segment transcript and the preview is dropped
/// (`prune`).
///
/// WHAT IT HAS HEARD IS A SET OF RANGES, not a cursor. Audio does not arrive in order any more —
/// the watch holds it while the app is in the background and sends it in bursts, the realtime
/// socket stops in the background and reopens on whatever arrives next, a relaunch starts over
/// mid-recording — so a single "transcribed up to here" claimed audio nobody had heard and
/// skipped it for good. Each pass takes the OLDEST run of stored frames that is neither in its
/// own coverage nor claimed by the realtime socket, in the existing chunk sizes:
///
/// - a run at the live edge waits until it holds `minChunkFrames` (~8 s), as it always did;
/// - a run that something already heard closes off — a hole between two stretches of the
///   socket's text — will never grow, so it is transcribed at whatever length it has.
///
/// Chunk boundaries can split words, so the preview may differ slightly from the final
/// transcript; that is an accepted preview tradeoff. Runs on the runtime's single transcription
/// loop, so it never races the closed-segment work for a (possibly single-instance) native model.
///
/// Routing: the chunk path goes through the same `TranscriptionModeRouter` as everything else,
/// so the mode the user picked in Settings actually governs the live preview.
///
/// Cost note: this is the FALLBACK live path. Audio the realtime socket (`CloudLiveTranscriber`)
/// has claimed is passed in as `excluding` and never touched here, so the same seconds are never
/// sent to — and billed by — both paths; whatever the socket never heard is still transcribed.
public actor LiveTranscriber {
    private let openSegmentId: @Sendable () -> String?
    private let readMeta: @Sendable (String) -> SegmentMeta?
    private let readFrames: @Sendable (String) -> [FrameRecord]
    private let router: TranscriptionModeRouter
    private let nowMs: @Sendable () -> Int64
    private let decodePcm: @Sendable (SegmentMeta, [FrameRecord]) -> AsyncThrowingStream<Data, Error>
    /// ~8 s of audio at 20 ms frames: short enough to feel live, long enough for context.
    private let minChunkFrames: Int
    /// Bounds one pass (catch-up after app restart processes the backlog chunk by chunk).
    private let maxChunkFrames: Int
    private let failureBackoffMs: Int64
    /// Open segment + a couple of just-closed segments awaiting their final transcript.
    private let maxEntries: Int

    public private(set) var previews: [String: LiveTranscriptPreview] = [:]

    private var lastFailureAtMs: Int64 = 0

    public init(
        openSegmentId: @escaping @Sendable () -> String?,
        readMeta: @escaping @Sendable (String) -> SegmentMeta?,
        readFrames: @escaping @Sendable (String) -> [FrameRecord],
        router: TranscriptionModeRouter,
        nowMs: @escaping @Sendable () -> Int64,
        decodePcm: @escaping @Sendable (SegmentMeta, [FrameRecord]) -> AsyncThrowingStream<Data, Error> =
            LiveTranscriber.defaultDecodePcm,
        minChunkFrames: Int = 400,
        maxChunkFrames: Int = 3_000,
        failureBackoffMs: Int64 = 30_000,
        maxEntries: Int = 3
    ) {
        self.openSegmentId = openSegmentId
        self.readMeta = readMeta
        self.readFrames = readFrames
        self.router = router
        self.nowMs = nowMs
        self.decodePcm = decodePcm
        self.minChunkFrames = minChunkFrames
        self.maxChunkFrames = maxChunkFrames
        self.failureBackoffMs = failureBackoffMs
        self.maxEntries = maxEntries
    }

    /// Default decode path over the vendored Speex codec (matches the KMP default argument).
    /// `@Sendable` because it is the default for — and passed as — a `@Sendable` closure.
    @Sendable public static func defaultDecodePcm(
        meta: SegmentMeta, frames: [FrameRecord]
    ) -> AsyncThrowingStream<Data, Error> {
        let decoder = SpeexFrameDecoder(
            sampleRateHz: Int(meta.sampleRateHz),
            bitRateBps: Int(meta.bitRateBps),
            frameSamples: meta.frameSamples
        )
        let payloads = frames.map { Data($0.payload) }
        return decoder.decode(
            frames: AsyncStream { continuation in
                for payload in payloads { continuation.yield(payload) }
                continuation.finish()
            }
        )
    }

    public func textFor(_ segmentId: String) -> String? {
        guard let text = previews[segmentId]?.text,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    public func previewFor(_ segmentId: String) -> LiveTranscriptPreview? { previews[segmentId] }

    /// True when the open segment plausibly has enough unheard audio for another pass. Counts
    /// frames from the sidecar and never reads the log, so it is approximate: `processOnce` is
    /// the one that decides.
    public func hasPendingWork(excluding claimed: SampleRanges = SampleRanges()) -> Bool {
        guard let segmentId = openSegmentId(), let meta = readMeta(segmentId) else { return false }
        let heard = previews[segmentId]?.transcribedFrameCount ?? 0
        let perFrame = UInt64(max(meta.frameSamples, 1))
        // A sidecar without extents is read as frames laid end to end from sample zero.
        let first = meta.firstSampleIndex ?? 0
        let last = meta.lastSampleIndexExclusive ?? (first + UInt64(max(meta.frameCount, 0)) * perFrame)
        let claimedFrames = last > first ? Int(claimed.clamped(to: first..<last).count / perFrame) : 0
        return Int(meta.frameCount) - heard - claimedFrames >= minChunkFrames
    }

    /// Transcribes at most one chunk of the open segment: the oldest stored audio that neither
    /// this path has heard nor `claimed` — what the realtime socket has taken — covers. Returns
    /// true when the preview advanced (more chunks may be pending). Provider failures back off
    /// instead of looping hot.
    public func processOnce(excluding claimed: SampleRanges = SampleRanges()) async throws -> Bool {
        guard let segmentId = openSegmentId(), let meta = readMeta(segmentId) else { return false }
        if nowMs() - lastFailureAtMs < failureBackoffMs && lastFailureAtMs != 0 { return false }

        let existing = previews[segmentId]
        let heard = existing?.coverage ?? SampleRanges()
        let excluded = heard.union(claimed)
        // From the sidecar first, so a pass with nothing to do never reads the frame log.
        guard Self.mayHaveWork(
            meta, heardFrames: existing?.transcribedFrameCount ?? 0, excluded: excluded,
            minChunkFrames: minChunkFrames)
        else { return false }
        guard await router.isAvailable() else { return false }

        var frames = readFrames(segmentId)
        if !Self.isSortedBySample(frames) { frames.sort { $0.sampleIndex < $1.sampleIndex } }
        guard
            let chunk = Self.nextChunk(
                frames, excluded: excluded, claimed: claimed,
                frameSamples: UInt64(max(meta.frameSamples, 1)),
                minChunkFrames: minChunkFrames, maxChunkFrames: maxChunkFrames)
        else { return false }

        let result: RoutedTranscription?
        do {
            // The router runs the factory once per provider attempt: a fallback must never
            // receive the half-consumed stream the primary path drained.
            let decode = decodePcm
            result = try await router.transcribe(
                pcmChunks: { decode(meta, chunk) }, sampleRateHz: Int(meta.sampleRateHz))
        } catch is CancellationError {
            throw CancellationError()
        } catch TranscriptionError.noSpeechDetected {
            result = nil  // Quiet audio is a valid outcome: it is heard, and has no text.
        } catch {
            lastFailureAtMs = nowMs()
            return false
        }
        lastFailureAtMs = 0

        let rate = Int(max(meta.sampleRateHz, 1))
        let base = meta.firstSampleIndex ?? frames.first?.sampleIndex ?? chunk[0].sampleIndex
        let map = PcmSampleMap(frames: chunk.map { ($0.sampleIndex, meta.frameSamples) })
        func wallMs(ofPcmMs ms: Int64) -> Int64 {
            let pcm = UInt64(max(ms, 0)) * UInt64(rate) / 1_000
            let sample = map.sampleIndex(atPcmSample: pcm) ?? chunk[0].sampleIndex
            return LiveTranscriptPreview.wallMs(sample, base: base, rate: rate)
        }
        let chunkStart = LiveTranscriptPreview.wallMs(chunk[0].sampleIndex, base: base, rate: rate)
        let chunkEnd = LiveTranscriptPreview.wallMs(
            chunk[chunk.count - 1].sampleIndex + UInt64(meta.frameSamples), base: base, rate: rate)

        let chunkText = (result?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let chunkSegments: [TranscriptSegment]
        if let segments = result?.segments, !segments.isEmpty {
            // Through the frames' own positions: a provider's offset is into the decoded chunk,
            // which has none of the silence the watch skipped inside it.
            chunkSegments = segments.map {
                let start = wallMs(ofPcmMs: $0.startMs)
                return TranscriptSegment(
                    text: $0.text, startMs: start,
                    endMs: max(wallMs(ofPcmMs: $0.endMs), start), speaker: $0.speaker)
            }
        } else if !chunkText.isEmpty {
            chunkSegments = [
                TranscriptSegment(text: chunkText, startMs: chunkStart, endMs: chunkEnd)
            ]
        } else {
            chunkSegments = []
        }

        // Time order, not arrival order: a hole filled now sits before text already shown.
        let segments = ((existing?.segments ?? []) + chunkSegments).sorted { $0.startMs < $1.startMs }
        let text = segments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var coverage = heard
        coverage.formUnion(map.allRanges)
        update(
            LiveTranscriptPreview(
                segmentId: segmentId,
                text: text,
                segments: segments,
                transcribedFrameCount: (existing?.transcribedFrameCount ?? 0) + chunk.count,
                lastSampleIndexExclusive: max(
                    existing?.lastSampleIndexExclusive ?? 0, coverage.upperBound ?? 0),
                updatedAtMs: nowMs(),
                providerId: result?.providerId ?? existing?.providerId,
                modelUsed: result?.modelUsed ?? existing?.modelUsed,
                coverage: coverage,
                firstSampleIndex: base,
                sampleRateHz: rate
            )
        )
        return true
    }

    /// Drops previews that are no longer needed: the segment now has a durable transcript that
    /// covers it as it stands, or it no longer exists. Call alongside transcription-loop passes.
    public func prune(hasFinalTranscript: @Sendable (String) -> Bool) {
        let openId = openSegmentId()
        let kept = previews.filter { segmentId, _ in
            // The open segment's preview is never superseded: whatever the store holds for an
            // open segment describes at most a prefix of it (`SegmentMeta.hasCurrentTranscript`).
            if segmentId == openId { return true }
            return readMeta(segmentId) != nil && !hasFinalTranscript(segmentId)
        }
        if kept.count != previews.count { previews = kept }
    }

    private func update(_ preview: LiveTranscriptPreview) {
        var next = previews
        next[preview.segmentId] = preview
        while next.count > maxEntries {
            guard let oldest = next.values.min(by: { $0.updatedAtMs < $1.updatedAtMs }) else { break }
            next.removeValue(forKey: oldest.segmentId)
        }
        previews = next
    }

    // MARK: - Choosing the next chunk

    /// Whether the sidecar leaves any stored audio unheard and unclaimed — without reading the
    /// frame log. Conservative: a sidecar without extents says nothing, so the log decides.
    static func mayHaveWork(
        _ meta: SegmentMeta, heardFrames: Int, excluded: SampleRanges, minChunkFrames: Int
    ) -> Bool {
        guard let first = meta.firstSampleIndex, let last = meta.lastSampleIndexExclusive,
            last > first
        else { return Int(meta.frameCount) > heardFrames }
        let perFrame = UInt64(max(meta.frameSamples, 1))
        let stored = SampleRanges([first..<last]).subtracting(
            SampleRanges(
                meta.gaps.map {
                    $0.firstMissingSampleIndex
                        ..< ($0.firstMissingSampleIndex + UInt64($0.missingFrameCount) * perFrame)
                }))
        let wanted = stored.subtracting(excluded)
        guard let oldest = wanted.ranges.first else { return false }
        // A run at the live edge that something heard or claimed nothing beyond waits for a full
        // chunk; anything earlier is a closed hole and is worth a pass at any length.
        let closed = excluded.overlaps(oldest.upperBound..<UInt64.max)
        return closed || wanted.count / perFrame >= UInt64(minChunkFrames)
    }

    /// The oldest run of consecutive frames none of which is `excluded`, capped at
    /// `maxChunkFrames`; nil while the only such run is still growing at the live edge and is
    /// shorter than `minChunkFrames`.
    static func nextChunk(
        _ frames: [FrameRecord], excluded: SampleRanges, claimed: SampleRanges,
        frameSamples: UInt64, minChunkFrames: Int, maxChunkFrames: Int
    ) -> [FrameRecord]? {
        var start: Int?
        var end = frames.count
        var closed = false
        for index in frames.indices {
            let frame = frames[index]
            let eligible = !excluded.overlaps(frame.sampleIndex..<(frame.sampleIndex + frameSamples))
            if eligible {
                if start == nil { start = index }
                if let start, index - start + 1 >= maxChunkFrames {
                    end = index + 1
                    closed = true
                    break
                }
            } else if start != nil {
                end = index
                closed = true
                break
            }
        }
        guard let start else { return nil }
        if !closed, let last = frames.last {
            // Nothing stored after the run yet, but the socket has reserved what comes next.
            closed = claimed.overlaps((last.sampleIndex + frameSamples)..<UInt64.max)
        }
        let chunk = Array(frames[start..<end])
        if !closed && chunk.count < minChunkFrames { return nil }
        return chunk
    }

    static func isSortedBySample(_ frames: [FrameRecord]) -> Bool {
        var previous: UInt64 = 0
        for frame in frames {
            if frame.sampleIndex < previous { return false }
            previous = frame.sampleIndex
        }
        return true
    }
}
