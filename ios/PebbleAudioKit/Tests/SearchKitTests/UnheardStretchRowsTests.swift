import AppDB
import Foundation
import SegmentStore
import StatusUI
import Testing
import WireProtocol

@testable import SearchKit

// The live transcript's third state. A stretch is words; or quiet, which only the watch can say;
// or stored audio no transcriber has heard yet. On 2026-12-10 a five-minute stretch the watch
// had held and sent in a burst — untranscribed, with a handful of the watch's quiet records
// scattered through it — read "quiet for 5 min" under "Recording now".

@Suite("stored audio not yet transcribed in the live transcript")
struct UnheardStretchRowsTests {

    /// Ten minutes of an open recording: speech at the start, five minutes held by the watch with
    /// short quiet records scattered through it, and speech again after it.
    private func meta() -> SegmentMeta {
        let quiet: [Int64] = [90_000, 140_000, 190_000, 240_000, 290_000, 340_000]
        return SegmentMeta(
            segmentId: "seg-held",
            streamId: 1, protocolVersion: 1, codecIdRaw: 1, channels: 1,
            frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
            startTimeMs: 1_700_000_000_000, startMonotonicMs: 0,
            receivedAtMs: 1_700_000_600_000,
            firstSampleIndex: 0,
            lastSampleIndexExclusive: 600_000 * 16,
            frameCount: (600_000 - Int64(quiet.count) * 3_000) / 20,
            gaps: quiet.map {
                GapMeta(
                    firstMissingSequence: UInt32($0 / 20), missingFrameCount: 150,
                    firstMissingSampleIndex: UInt64($0) * 16, origin: GapMeta.originWatch,
                    reasonRaw: Int(GapReason.silenceSuppressed.rawValue))
            })
    }

    private func turn(_ text: String, _ startMs: Int64, _ endMs: Int64) -> TranscriptSegment {
        TranscriptSegment(text: text, startMs: startMs, endMs: endMs, speaker: "1")
    }

    private var heardText: [TranscriptSegment] {
        [turn("testing one two three", 2_000, 50_000), turn("and that is the story", 420_000, 480_000)]
    }

    @Test("the stretch nobody has heard yet is not called quiet")
    func unheardAudioIsNotQuiet() {
        let built = pieceTimeline(
            meta: meta(), member: ConversationMember(segmentId: "seg-held"),
            clock: SegmentMediaClock(meta()), segments: heardText, timebase: .wall,
            pending: [55_000..<400_000])

        let pending = built.items.compactMap(\.asPending)
        #expect(pending == [TranscriptTimelineItem.Pending(startMs: 55_000, durationMs: 345_000)])
        // Not one quiet row anywhere in the stretch: not the gap between the two turns, and not
        // the watch's records inside it.
        let quiet = built.items.compactMap(\.asPause).filter { !$0.missing }
        #expect(quiet.isEmpty, "\(quiet.map(\.label))")
        // In order: words, the stretch still on its way, words.
        #expect(built.items.map(\.startMs) == [2_000, 55_000, 420_000])
    }

    @Test("without the stretch, the same records read as quiet — the defect")
    func theSameRecordsWithoutTheStretchReadAsQuiet() {
        let built = pieceTimeline(
            meta: meta(), member: ConversationMember(segmentId: "seg-held"),
            clock: SegmentMediaClock(meta()), segments: heardText, timebase: .wall)
        let quiet = built.items.compactMap(\.asPause).filter { !$0.missing }
        #expect(quiet.map(\.label).contains { $0.hasPrefix("quiet for") })
        #expect(built.items.compactMap(\.asPending).isEmpty)
    }

    @Test("once heard, quiet the watch reported is quiet again")
    func heardSilenceIsQuiet() {
        // The same recording after the chunk path has heard the held stretch and found its
        // middle silent: the watch's records there are quiet, and say so.
        let built = pieceTimeline(
            meta: meta(), member: ConversationMember(segmentId: "seg-held"),
            clock: SegmentMediaClock(meta()),
            segments: heardText + [turn("held words", 60_000, 80_000)], timebase: .wall,
            pending: [])
        #expect(built.items.compactMap(\.asPending).isEmpty)
        #expect(built.items.compactMap(\.asPause).contains { !$0.missing })
    }

    @Test("a recording nothing has been heard of yet says so")
    func nothingHeardYet() {
        let built = pieceTimeline(
            meta: meta(), member: ConversationMember(segmentId: "seg-held"),
            clock: SegmentMediaClock(meta()), segments: [], timebase: .wall,
            pending: [0..<600_000])
        #expect(built.items == [.pending(TranscriptTimelineItem.Pending(startMs: 0, durationMs: 600_000))])
    }

    @Test("a conversation that starts partway through shows its part of the stretch")
    func theStretchIsCutToThePiece() {
        // The live conversation owns the segment from 2 min in (the one before it ended there).
        let piece = ConversationMember(segmentId: "seg-held", startMediaMs: 120_000 - 6_000)
        let clock = SegmentMediaClock(meta())
        let built = pieceTimeline(
            meta: meta(), member: piece, clock: clock, segments: [], timebase: .wall,
            pending: [0..<600_000])
        let window = try? #require(built.window)
        let pending = built.items.compactMap(\.asPending)
        #expect(pending.count == 1)
        #expect(pending.first?.startMs == window?.lowerBound)
        #expect(pending.first?.endMs == 600_000)
    }

    @Test("loss inside the stretch is still shown as loss")
    func lossInsideTheStretchStaysLoss() {
        var lossy = meta()
        lossy.gaps.append(
            GapMeta(
                firstMissingSequence: 300_000 / 20, missingFrameCount: 1_000,
                firstMissingSampleIndex: 300_000 * 16, origin: GapMeta.originWatch,
                reasonRaw: Int(GapReason.spoolOverflow.rawValue)))
        let built = pieceTimeline(
            meta: lossy, member: ConversationMember(segmentId: "seg-held"),
            clock: SegmentMediaClock(lossy), segments: heardText, timebase: .wall,
            pending: [55_000..<400_000])
        #expect(built.items.compactMap(\.asPause).contains { $0.missing })
        #expect(built.items.compactMap(\.asPending).count == 1)
    }
}
