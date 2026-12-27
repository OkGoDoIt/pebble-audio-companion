import Foundation
import SegmentStore
import Testing

@testable import AppDB

// Which part of each recording the timeline is made of, when two watches recorded the same minutes.

@Suite("Two copies of the same minutes")
struct SourceOverlapTests {
    private let t0 = TwoWatch.morning
    private let minute = TwoWatch.minute
    private let second = TwoWatch.second

    private func use(_ rows: (String, Int64)...) -> WatchUseTimeline {
        WatchUseTimeline(
            rows.enumerated().map {
                WatchUseInterval(
                    id: Int64($0.offset + 1), watchId: $0.element.0, startMs: $0.element.1,
                    reason: "test")
            })
    }

    private func at(_ minutes: Double) -> Int64 { t0 + Int64(minutes * 60_000) }

    /// Turns at wall minutes, as evidence for a recording with no holes that starts at `from`.
    private func heard(_ id: String, from: Int64, _ turns: (Double, Double)...) -> (
        String, SegmentSpeechEvidence
    ) {
        (
            id,
            SegmentSpeechEvidence(
                segmentId: id, isSettled: true,
                speech: turns.map {
                    SpeechSpan(startMs: at($0.0) - from, endMs: at($0.1) - from, wordCount: 10)
                })
        )
    }

    private func contributions(
        _ segments: [SegmentMeta], _ use: WatchUseTimeline, open: Set<String> = [],
        deleted: [DeletedMinutes] = [], evidence: [(String, SegmentSpeechEvidence)] = []
    ) -> SourceContributions {
        SourceOverlap.contributions(
            segments: segments, use: use, openSegmentIds: open, deleted: deleted,
            evidence: Dictionary(uniqueKeysWithValues: evidence))
    }

    /// `[from, to)` in minutes of the morning, for each slice.
    private func walls(_ slices: [SourceSlice]?) -> [[Double]]? {
        slices?.map {
            [Double($0.startWallMs - t0) / 60_000, Double($0.endWallMs - t0) / 60_000]
        }
    }

    // MARK: - One watch

    @Test("one watch: every recording is whole, however its recordings overlap")
    func oneWatch() {
        let a = TwoWatch.recording("a", watch: nil, from: at(0), to: at(15))
        let b = TwoWatch.recording("b", watch: nil, from: at(14), to: at(30), stream: 9)
        #expect(contributions([a, b], .firstWatchOnly) == .whole)
        // Nor does deleting something of that watch's own hide any more of it.
        let gone = [DeletedMinutes(watchId: "w1", startMs: at(3), endMs: at(20))]
        #expect(contributions([a, b], .firstWatchOnly, deleted: gone) == .whole)
    }

    @Test("two watches that never overlap are both whole")
    func apart() {
        let a = TwoWatch.recording("a", watch: nil, from: at(0), to: at(15))
        let b = TwoWatch.recording("b", watch: "w2", from: at(60), to: at(75))
        #expect(contributions([a, b], use(("w2", at(59)))) == .whole)
        // Including one that recorded while it was not the watch in use: nobody else has it.
        #expect(contributions([a, b], .firstWatchOnly) == .whole)
    }

    // MARK: - Overlap

    @Test("the watch in use wins and a wholly covered recording contributes nothing")
    func covered() {
        let worn = TwoWatch.recording("worn", watch: "w2", from: at(0), to: at(15))
        let dresser = TwoWatch.recording("dresser", watch: nil, from: at(2), to: at(12))
        let result = contributions([dresser, worn], use(("w2", at(-60))))
        #expect(result.slices(of: "worn") == nil)
        #expect(result.slices(of: "dresser") == [])
        #expect(result.isCovered("dresser"))
        // With the other watch in use it is the other way about.
        let other = contributions([dresser, worn], .firstWatchOnly)
        #expect(other.slices(of: "dresser") == nil)
        #expect(walls(other.slices(of: "worn")) == [[0, 2], [12, 15]])
    }

    @Test("a swap: one watch up to the hand-over, the other from it, and no minute twice")
    func swap() throws {
        let a = TwoWatch.recording(
            "a", watch: nil, from: at(0), to: at(10.5), close: .handedOver)
        let b = TwoWatch.recording("b", watch: "w2", from: at(9), to: at(20))
        let result = contributions([a, b], use(("w2", at(10))))
        #expect(walls(result.slices(of: "a")) == [[0, 10]])
        #expect(walls(result.slices(of: "b")) == [[10, 20]])
        #expect(try #require(result.slices(of: "a")).first?.piece.endMediaMs == 10 * minute)
        #expect(try #require(result.slices(of: "b")).first?.piece.startMediaMs == minute)
        #expect(try #require(result.slices(of: "b")).first?.piece.endMediaMs == nil)
    }

    @Test("the other watch fills a real hole, and the watch in use keeps both sides of it")
    func fillsAHole() throws {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.lost(at(10), at(20))])
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(30))
        let result = contributions([worn, other], .firstWatchOnly)
        #expect(walls(result.slices(of: "worn")) == [[0, 10], [20, 30]])
        #expect(walls(result.slices(of: "other")) == [[10, 20]])
        // The two slices of the worn recording still hold every frame it has.
        let slices = try #require(result.slices(of: "worn"))
        #expect(slices[0].piece.endMediaMs == 10 * minute)
        #expect(slices[1].piece.startMediaMs == 10 * minute)
    }

    @Test("a power-save pause is a hole too, but a quiet the watch in use heard is not")
    func whatCountsAsAHole() {
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(30))
        let paused = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.powerSave(at(10), at(20))])
        #expect(
            walls(contributions([paused, other], .firstWatchOnly).slices(of: "other"))
                == [[10, 20]])
        let quiet = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.quiet(at(10), at(20))])
        #expect(contributions([quiet, other], .firstWatchOnly).isCovered("other"))
    }

    @Test("what a busy watch lost is not filled: its record does not say where it was lost")
    func busyLossIsNotFilled() {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.busy(at(10), at(10.1))])
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(30))
        let result = contributions([worn, other], .firstWatchOnly)
        #expect(result.isCovered("other"))
        #expect(result.slices(of: "worn") == nil)
    }

    @Test("two seconds missing are not worth hearing the other watch's quarter of an hour for")
    func tinyHole() {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(15),
            holes: [.lost(at(5), at(5) + 2 * second)])
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(15))
        let result = contributions([worn, other], .firstWatchOnly)
        #expect(result.isCovered("other"))
        #expect(result.slices(of: "worn") == nil)
    }

    @Test("a hole the other watch only heard as quiet is still a hole")
    func quietFillsNothing() {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.lost(at(10), at(20))])
        let other = TwoWatch.recording(
            "other", watch: "w2", from: at(0), to: at(30), holes: [.quiet(at(9), at(21))])
        let result = contributions([worn, other], .firstWatchOnly)
        #expect(result.isCovered("other"))
        #expect(result.slices(of: "worn") == nil)
    }

    @Test("what neither watch has stays with the watch in use, which has the record of it")
    func partlyFilled() {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.lost(at(10), at(20))])
        let other = TwoWatch.recording("other", watch: "w2", from: at(12), to: at(18))
        let result = contributions([worn, other], .firstWatchOnly)
        #expect(walls(result.slices(of: "worn")) == [[0, 12], [18, 30]])
        #expect(result.slices(of: "other") == nil)
    }

    @Test("the open recording of the watch in use speaks for what it has not sent yet")
    func openRecording() {
        let worn = TwoWatch.recording("worn", watch: "w2", from: at(0), to: at(5), open: true)
        let other = TwoWatch.recording("other", watch: nil, from: at(1), to: at(9), open: true)
        let inUse = use(("w2", at(-1)))
        let live = contributions([worn, other], inUse, open: ["worn", "other"])
        #expect(live.isCovered("other"))
        #expect(live.slices(of: "worn") == nil)
        // It closed there after all: the other has the four minutes after it.
        var closed = worn
        closed.closeReason = .interrupted
        closed.closedAtMs = at(5)
        #expect(
            walls(contributions([closed, other], inUse, open: ["other"]).slices(of: "other"))
                == [[5, 9]])
    }

    @Test("a covered recording comes back when what covered it goes")
    func uncovered() {
        let worn = TwoWatch.recording("worn", watch: "w2", from: at(0), to: at(15))
        let other = TwoWatch.recording("other", watch: nil, from: at(2), to: at(12))
        let inUse = use(("w2", at(-60)))
        #expect(contributions([worn, other], inUse).isCovered("other"))
        #expect(contributions([other], inUse) == .whole)
    }

    // MARK: - The edge between two copies

    @Test("the edge moves off a sentence both watches heard, to the silence beside it")
    func edgeAvoidsSpeech() throws {
        let a = TwoWatch.recording("a", watch: nil, from: at(0), to: at(11))
        let b = TwoWatch.recording("b", watch: "w2", from: at(9), to: at(20))
        // Both hear a sentence across the hand-over at 10:00, b half a second later.
        let evidence = [
            heard("a", from: at(0), (9.5, 9.8), (9.95, 10.1), (10.2, 10.5)),
            heard("b", from: at(9), (9.51, 9.81), (9.96, 10.11), (10.21, 10.51)),
        ]
        let result = contributions([a, b], use(("w2", at(10))), evidence: evidence)
        let edge = try #require(result.slices(of: "a")?.first?.endWallMs)
        #expect(edge == result.slices(of: "b")?.first?.startWallMs)
        #expect(edge > at(9.81) && edge < at(9.95) || edge > at(10.11) && edge < at(10.2))
    }

    @Test("a sentence the lost audio cut short is taken whole from the watch that has it")
    func edgeOfAHole() throws {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.lost(at(10), at(20))])
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(30))
        let evidence = [
            // Cut off at 10:00 by the hole.
            heard("worn", from: at(0), (9, 9.7), (9.9, 10)),
            heard("other", from: at(0), (9, 9.7), (9.9, 10.2), (11, 12)),
        ]
        let result = contributions([worn, other], .firstWatchOnly, evidence: evidence)
        let edge = try #require(result.slices(of: "other")?.first?.startWallMs)
        #expect(edge > at(9.7) && edge < at(9.9))
    }

    // MARK: - Deleted minutes

    @Test("minutes deleted from one watch are gone from the other's recording, whenever it came")
    func deletedMinutes() throws {
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(30))
        let gone = [DeletedMinutes(watchId: "w1", startMs: at(10), endMs: at(20))]
        let result = contributions([other], .firstWatchOnly, deleted: gone)
        #expect(walls(result.slices(of: "other")) == [[0, 10], [20, 30]])
        let slices = try #require(result.slices(of: "other"))
        #expect(slices[0].piece.endMediaMs == 10 * minute)
        #expect(slices[1].piece.startMediaMs == 20 * minute)
        // All of it inside: nothing is left to show.
        let inside = TwoWatch.recording("inside", watch: "w2", from: at(11), to: at(19))
        #expect(contributions([inside], .firstWatchOnly, deleted: gone).isCovered("inside"))
        // The watch it was deleted from is not touched again.
        let same = TwoWatch.recording("same", watch: nil, from: at(12), to: at(15))
        #expect(contributions([same], .firstWatchOnly, deleted: gone) == .whole)
    }

    // MARK: - For every arrangement

    @Test("no instant is in two recordings, and none that any watch heard is in no recording")
    func partition() {
        var random = SeededRandom(seed: 20_261_226)
        for _ in 0..<300 {
            var segments: [SegmentMeta] = []
            for watch in [String?.none, "w2"] {
                var cursor = at(0) + Int64.random(in: 0..<10, using: &random) * minute
                for index in 0..<3 {
                    let length = Int64.random(in: 2...15, using: &random) * minute
                    var holes: [TwoWatch.Hole] = []
                    let holeStart = cursor + Int64.random(in: 0..<length / minute, using: &random) * minute
                    let holeEnd = min(
                        holeStart + Int64.random(in: 1...6, using: &random) * minute, cursor + length)
                    if holeEnd - holeStart < length, Bool.random(using: &random) {
                        holes = [.lost(holeStart, holeEnd)]
                    }
                    segments.append(
                        TwoWatch.recording(
                            "\(watch ?? "w1")-\(index)", watch: watch, from: cursor,
                            to: cursor + length, holes: holes, stream: UInt32(index + (watch == nil ? 1 : 10))))
                    cursor += length + Int64.random(in: 0..<4, using: &random) * minute
                }
            }
            let inUse = use(
                ("w2", at(0) + Int64.random(in: 0..<40, using: &random) * minute),
                ("w1", at(40) + Int64.random(in: 0..<20, using: &random) * minute))
            let result = contributions(segments.shuffled(using: &random), inUse)
            // Sampled at half minutes: every boundary above is on a whole one.
            for tick in 0..<120 {
                let instant = at(Double(tick)) + minute / 2
                let holders = segments.filter { meta in stored(meta, at: instant) }
                let shown = holders.filter { meta in
                    guard let slices = result.slices(of: meta.segmentId) else { return true }
                    return slices.contains { $0.startWallMs <= instant && instant < $0.endWallMs }
                }
                #expect(shown.count == min(holders.count, 1), "minute \(tick)")
                if holders.count == 2 {
                    #expect(shown.first?.watch == inUse.watch(atMs: instant), "minute \(tick)")
                }
            }
        }
    }

    private func stored(_ meta: SegmentMeta, at instant: Int64) -> Bool {
        let start = meta.startWallMs
        guard instant >= start, instant < ConversationGrouper.segmentEndMs(meta) else { return false }
        return !meta.gaps.contains {
            let from = start + Int64($0.firstMissingSampleIndex / 16)
            return instant >= from && instant < from + Int64($0.missingFrameCount) * 20
        }
    }

    // MARK: - Cost

    @Test("a library that has not changed is answered from memory")
    func memo() {
        let inUse = use(("w2", at(10)))
        var segments: [SegmentMeta] = []
        for hour in 0..<50 {
            let from = at(Double(hour * 60))
            segments.append(TwoWatch.recording("a\(hour)", watch: nil, from: from, to: from + 11 * minute))
            segments.append(
                TwoWatch.recording("b\(hour)", watch: "w2", from: from + 9 * minute, to: from + 20 * minute))
        }
        let memo = SourceOverlapMemo()
        let first = SourceOverlap.contributions(segments: segments, use: inUse, memo: memo)
        #expect(memo.resolvedCount == 50)
        #expect(SourceOverlap.contributions(segments: segments, use: inUse, memo: memo) == first)
        #expect(memo.resolvedCount == 50)
        segments[1].frameCount += 1
        _ = SourceOverlap.contributions(segments: segments, use: inUse, memo: memo)
        #expect(memo.resolvedCount == 51)
    }
}

/// Repeatable randomness for the arrangement test.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
