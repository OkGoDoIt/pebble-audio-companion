import Foundation
import SegmentStore
import Transcription

// Port of the `LiveTranscriptPreview` model from `app/.../LiveTranscriber.kt`.

/// Rolling transcript preview of a still-recording segment.
public struct LiveTranscriptPreview: Sendable, Equatable {
    public let segmentId: String
    public let text: String
    /// Timed text spans from completed live chunks, relative to this segment's first sample
    /// (`firstSampleIndex`), in time order.
    public let segments: [TranscriptSegment]
    /// Frame-log records this source has transcribed (for the chunk path), or streamed (for the
    /// realtime socket). A count, not a position: see `coverage` for WHICH audio.
    public let transcribedFrameCount: Int
    /// The highest stream sample this preview has heard, exclusive.
    public let lastSampleIndexExclusive: UInt64
    public let updatedAtMs: Int64
    /// Which engine produced this preview (e.g. "cactus-local", "soniox"); nil when unknown.
    public let providerId: String?
    /// Model/service identifier for the live source, when known.
    public let modelUsed: String?
    /// The stored audio this preview has HEARD: its result — words or the absence of them — is
    /// in `segments`. Stream sample ranges, holes and all. Empty for a preview built without it,
    /// which is read as "covers the time its segments span" (`coveredWallMs`).
    public let coverage: SampleRanges
    /// The sample `segments` are timed from: the segment's first sample. Nil when unknown, in
    /// which case `coverage` cannot be placed on the segment's clock and is not used for it.
    public let firstSampleIndex: UInt64?
    public let sampleRateHz: Int

    public init(
        segmentId: String,
        text: String,
        segments: [TranscriptSegment] = [],
        transcribedFrameCount: Int,
        lastSampleIndexExclusive: UInt64,
        updatedAtMs: Int64,
        providerId: String? = nil,
        modelUsed: String? = nil,
        coverage: SampleRanges = SampleRanges(),
        firstSampleIndex: UInt64? = nil,
        sampleRateHz: Int = 16_000
    ) {
        self.segmentId = segmentId
        self.text = text
        self.segments = segments
        self.transcribedFrameCount = transcribedFrameCount
        self.lastSampleIndexExclusive = lastSampleIndexExclusive
        self.updatedAtMs = updatedAtMs
        self.providerId = providerId
        self.modelUsed = modelUsed
        self.coverage = coverage
        self.firstSampleIndex = firstSampleIndex
        self.sampleRateHz = sampleRateHz
    }
}

extension LiveTranscriptPreview {
    /// What this preview has heard, as wall offsets (ms) into its segment — the clock `segments`
    /// are on. Without sample coverage, the span of its own segments stands in for it.
    public func coveredWallMs() -> [Range<Int64>] {
        if !coverage.isEmpty, let base = firstSampleIndex, sampleRateHz > 0 {
            return coverage.ranges.map {
                Self.wallMs($0.lowerBound, base: base, rate: sampleRateHz)
                    ..< Self.wallMs($0.upperBound, base: base, rate: sampleRateHz)
            }
            .filter { !$0.isEmpty }
        }
        guard let start = segments.map(\.startMs).min(), let end = segments.map(\.endMs).max()
        else { return [] }
        return [start..<max(end, start + 1)]
    }

    static func wallMs(_ sample: UInt64, base: UInt64, rate: Int) -> Int64 {
        let samples = sample >= base ? sample - base : 0
        return Int64(samples) * 1_000 / Int64(rate)
    }

    /// The one preview the live screen shows, from the two live sources that can produce one.
    ///
    /// A UNION IN TIME. The two sources cover different stretches of the same open segment —
    /// the realtime socket what it streamed while the app was on screen, the chunk path whatever
    /// stored audio no socket heard (before the socket connected, after it died, while the app
    /// was in the background, held on the watch and sent late) — and those stretches can sit in
    /// any order, with the chunk path filling a hole in the MIDDLE of the socket's text. Every
    /// cloud span is kept; a chunk span is kept unless it starts in time the socket heard, which
    /// is the one place the two can say the same words. So nothing is duplicated, and nothing
    /// disappears from the screen when the source changes mid-recording.
    ///
    /// `providerId` is whichever source produced the NEWEST text, because that is what the
    /// screen's provenance line names. Anything else would let a live cloud transcript claim to
    /// be on-device, or an on-device fallback claim to be Soniox.
    public static func merged(
        cloud: LiveTranscriptPreview?, local: LiveTranscriptPreview?
    ) -> LiveTranscriptPreview? {
        guard let cloud else { return local }
        guard let local else { return cloud }

        let newest = local.updatedAtMs > cloud.updatedAtMs ? local : cloud
        // With no timings on either side there is nothing to align, so the newer text stands
        // alone rather than being concatenated into a duplicate.
        guard !cloud.segments.isEmpty || !local.segments.isEmpty else { return newest }

        let heardByCloud = cloud.coveredWallMs()
        let fromLocal = local.segments.filter { segment in
            !heardByCloud.contains { $0.contains(segment.startMs) }
        }
        if !local.segments.isEmpty, fromLocal.isEmpty { return cloud.with(coverage: local) }

        let segments = (cloud.segments + fromLocal).sorted { $0.startMs < $1.startMs }
        let text = segments.map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: " ")
        return LiveTranscriptPreview(
            segmentId: cloud.segmentId,
            text: text.isEmpty ? newest.text : text,
            segments: segments,
            transcribedFrameCount: max(cloud.transcribedFrameCount, local.transcribedFrameCount),
            lastSampleIndexExclusive: max(
                cloud.lastSampleIndexExclusive, local.lastSampleIndexExclusive),
            updatedAtMs: max(cloud.updatedAtMs, local.updatedAtMs),
            providerId: newest.providerId,
            modelUsed: newest.modelUsed,
            coverage: cloud.coverage.union(local.coverage),
            firstSampleIndex: cloud.firstSampleIndex ?? local.firstSampleIndex,
            sampleRateHz: cloud.sampleRateHz
        )
    }

    /// `self`, also counting what `other` heard as heard.
    private func with(coverage other: LiveTranscriptPreview) -> LiveTranscriptPreview {
        LiveTranscriptPreview(
            segmentId: segmentId, text: text, segments: segments,
            transcribedFrameCount: transcribedFrameCount,
            lastSampleIndexExclusive: max(lastSampleIndexExclusive, other.lastSampleIndexExclusive),
            updatedAtMs: updatedAtMs, providerId: providerId, modelUsed: modelUsed,
            coverage: coverage.union(other.coverage),
            firstSampleIndex: firstSampleIndex ?? other.firstSampleIndex,
            sampleRateHz: sampleRateHz)
    }
}

// MARK: - Stored audio nobody has heard yet

extension LiveTranscriptPreview {
    /// Stretches of `meta`'s stored audio no live source has heard yet, as wall offsets (ms)
    /// into the segment — what the transcript shows as "Transcribing…" rather than as quiet.
    ///
    /// THE THIRD STATE. A stretch of a live transcript is one of three things: words; quiet,
    /// which only the watch can say (a silence-suppressed record); or audio that is stored and
    /// simply has not been through a transcriber yet. Before this existed the third was drawn as
    /// the second: a five-minute stretch the watch had held and sent in a burst, sitting on the
    /// phone untranscribed between a handful of the watch's quiet records, read "quiet for 5
    /// min" on a screen headed "Recording now" — about minutes of somebody talking.
    ///
    /// Stored audio is the segment's span minus its gap records — no frame read, so this is
    /// cheap enough for the screen's refresh. `heard` is the merged preview's coverage (nil:
    /// nothing heard). A run of unheard audio broken only by gap records is ONE stretch: until
    /// it is heard there is nothing to say about the quiet inside it. A stretch is reported when
    /// it is at least `minimumMs` long, and the one at the newest edge only once it is at least
    /// `minimumTailMs` — the live edge is always a few seconds behind, and a row that blinked in
    /// and out every pass would be noise.
    public static func unheardWallMs(
        meta: SegmentMeta,
        heard: SampleRanges?,
        minimumMs: Int64 = unheardMinimumMs,
        minimumTailMs: Int64 = unheardTailMinimumMs
    ) -> [Range<Int64>] {
        guard let first = meta.firstSampleIndex, let last = meta.lastSampleIndexExclusive,
            last > first, meta.sampleRateHz > 0
        else { return [] }
        let rate = Int(meta.sampleRateHz)
        var stored = SampleRanges([first..<last])
        let samplesPerFrame = UInt64(max(meta.frameSamples, 1))
        stored = stored.subtracting(
            SampleRanges(
                meta.gaps.map {
                    $0.firstMissingSampleIndex
                        ..< ($0.firstMissingSampleIndex + UInt64($0.missingFrameCount) * samplesPerFrame)
                }))
        let unheard = stored.subtracting(heard ?? SampleRanges())
        guard !unheard.isEmpty else { return [] }

        // Join unheard runs separated only by audio that was never stored (gap records).
        let covered = heard ?? SampleRanges()
        var joined: [Range<UInt64>] = []
        for range in unheard.ranges {
            if let previous = joined.last,
                !covered.overlaps(previous.upperBound..<range.lowerBound)
            {
                joined[joined.count - 1] = previous.lowerBound..<range.upperBound
            } else {
                joined.append(range)
            }
        }
        let storedEnd = stored.upperBound ?? last
        return joined.compactMap { range in
            let wall = wallMs(range.lowerBound, base: first, rate: rate)
                ..< wallMs(range.upperBound, base: first, rate: rate)
            let isTail = range.upperBound >= storedEnd
            let needed = isTail ? minimumTailMs : minimumMs
            return wall.upperBound - wall.lowerBound >= needed ? wall : nil
        }
    }

    /// See `unheardWallMs`. Ten seconds: shorter than one chunk of the fallback path, so a real
    /// hole always shows, and long enough that a chunk boundary never does.
    public static let unheardMinimumMs: Int64 = 10_000
    /// At the live edge the chunk path runs up to ~8 s of audio plus a pass behind by design.
    public static let unheardTailMinimumMs: Int64 = 20_000
}
