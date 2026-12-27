import Foundation
import Testing
import WireProtocol

@testable import SegmentStore

@Suite("Which watch was in use")
struct WatchUseTimelineTests {
    private let minute: Int64 = 60_000
    private let start: Int64 = 1_781_082_000_000

    private func timeline(_ rows: (String, Int64)...) -> WatchUseTimeline {
        WatchUseTimeline(
            rows.enumerated().map { index, row in
                WatchUseInterval(
                    id: Int64(index + 1), watchId: row.0, startMs: row.1,
                    endMs: index + 1 < rows.count ? rows[index + 1].1 : nil, reason: "test")
            })
    }

    /// A gap `from..<to` minutes into a recording that starts at `start`.
    private func gap(
        _ from: Int64, _ to: Int64, reason: GapReason?, origin: String = GapMeta.originWatch
    ) -> GapMeta {
        GapMeta(
            firstMissingSequence: UInt32(from * 3_000), missingFrameCount: UInt32((to - from) * 3_000),
            firstMissingSampleIndex: UInt64(from * 960_000), origin: origin,
            reasonRaw: reason.map { Int($0.rawValue) })
    }

    private func recording(_ watch: String?, minutes: UInt64, gaps: [GapMeta]) -> SegmentMeta {
        SegmentMeta(
            segmentId: "seg", streamId: 7, protocolVersion: 2, codecIdRaw: 1, channels: 1,
            frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
            startTimeMs: UInt64(start), startMonotonicMs: 0, receivedAtMs: start, firstSequence: 0,
            lastSequence: UInt32(minutes * 3_000 - 1), firstSampleIndex: 0,
            lastSampleIndexExclusive: minutes * 960_000,
            frameCount: Int64(minutes * 3_000)
                - gaps.reduce(Int64(0)) { $0 + Int64($1.missingFrameCount) },
            gaps: gaps, closedAtMs: start + Int64(minutes) * minute, watchId: watch)
    }

    @Test("with nothing recorded, the first watch was always in use")
    func emptyMeansTheFirstWatch() {
        let none = WatchUseTimeline.firstWatchOnly
        #expect(none.watch(atMs: 0) == "w1")
        #expect(none.watch(atMs: .max) == "w1")
        #expect(none.stretches(fromMs: start, toMs: start + minute) == [
            WatchUseStretch(watchId: "w1", startMs: start, endMs: start + minute)
        ])
    }

    @Test("the time before the first row is the first watch's, and each row runs to the next")
    func rowsRunToTheNext() {
        let use = timeline(("w2", start), ("w1", start + 10 * minute))
        #expect(use.watch(atMs: start - 1) == "w1")
        #expect(use.watch(atMs: start) == "w2")
        #expect(use.watch(atMs: start + 10 * minute - 1) == "w2")
        #expect(use.watch(atMs: start + 10 * minute) == "w1")
        #expect(
            use.stretches(fromMs: start - minute, toMs: start + 11 * minute) == [
                WatchUseStretch(watchId: "w1", startMs: start - minute, endMs: start),
                WatchUseStretch(watchId: "w2", startMs: start, endMs: start + 10 * minute),
                WatchUseStretch(
                    watchId: "w1", startMs: start + 10 * minute, endMs: start + 11 * minute),
            ])
    }

    @Test("two rows at one instant: the later decision stands")
    func sameInstant() {
        let use = timeline(("w2", start), ("w1", start))
        #expect(use.watch(atMs: start) == "w1")
        #expect(use.stretches(fromMs: start - minute, toMs: start + minute).count == 1)
    }

    @Test("a gap across a hand-over keeps its own reason only for the time its watch was in use")
    func splitsAtTheHandOver() {
        let use = timeline(("w2", start + 20 * minute))
        let meta = recording("w1", minutes: 60, gaps: [gap(10, 50, reason: .spoolOverflow)])
        let labelled = use.labelled(meta.gaps, in: meta)
        #expect(labelled.count == 2)
        #expect(labelled[0].origin == GapMeta.originWatch)
        #expect(labelled[0].missingFrameCount == 10 * 3_000)
        #expect(labelled[1].origin == GapMeta.originOtherWatch)
        #expect(labelled[1].firstMissingSequence == 20 * 3_000)
        #expect(labelled[1].firstMissingSampleIndex == 20 * 960_000)
        #expect(labelled[1].missingFrameCount == 30 * 3_000)
        #expect(labelled[1].reasonRaw == Int(GapReason.spoolOverflow.rawValue))
    }

    @Test("a gap that starts in the other watch's time and ends in its own is split the same way")
    func splitsOnTheWayBack() {
        let use = timeline(("w2", start), ("w1", start + 40 * minute))
        let meta = recording(nil, minutes: 60, gaps: [gap(5, 50, reason: .spoolOverflow)])
        let labelled = use.labelled(meta.gaps, in: meta)
        #expect(labelled.map(\.origin) == [GapMeta.originOtherWatch, GapMeta.originWatch])
        #expect(labelled.map(\.missingFrameCount) == [35 * 3_000, 10 * 3_000])
        #expect(
            labelled.map(GapClassifier(labelled).classify) == [.otherWatch, .loss])
    }

    @Test("the second or two between the hand-over and the pause it causes is not a pause")
    func theHandOverIsNotAPause() {
        // Paused two seconds before the row that gives the other watch the time.
        let use = timeline(("w2", start + 20 * minute + 2_000))
        let paused = recording("w1", minutes: 60, gaps: [gap(20, 50, reason: .userDisabled)])
        #expect(use.labelled(paused.gaps, in: paused).map(\.origin) == [GapMeta.originOtherWatch])
        // Loss of the same length is still said.
        let lost = recording("w1", minutes: 60, gaps: [gap(20, 50, reason: .spoolOverflow)])
        #expect(
            use.labelled(lost.gaps, in: lost).map(\.origin)
                == [GapMeta.originWatch, GapMeta.originOtherWatch])
    }

    @Test("labelling again changes nothing, and one watch's gaps are returned untouched")
    func idempotent() {
        let use = timeline(("w2", start + 20 * minute))
        let gaps = [
            gap(2, 3, reason: .silenceSuppressed), gap(10, 50, reason: .spoolOverflow),
            gap(4, 5, reason: nil, origin: GapMeta.originSequenceSkip),
        ]
        let meta = recording("w1", minutes: 60, gaps: gaps)
        let once = use.labelled(meta.gaps, in: meta)
        var again = meta
        again.gaps = once
        #expect(use.labelled(again.gaps, in: again) == once)
        #expect(WatchUseTimeline.firstWatchOnly.labelled(gaps, in: meta) == gaps)
        // The watch in use keeps every reason it gave.
        let second = recording("w2", minutes: 60, gaps: [gap(25, 50, reason: .spoolOverflow)])
        #expect(use.labelled(second.gaps, in: second) == second.gaps)
    }
}
