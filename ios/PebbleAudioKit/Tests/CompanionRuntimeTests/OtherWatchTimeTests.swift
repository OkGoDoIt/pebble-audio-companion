import AppDB
import CompanionRuntime
import Foundation
import Intelligence
import LiveAudio
import SearchKit
import SegmentStore
import StatusUI
import Testing
import WireProtocol

// The hours a watch was not the one in use. It reports them as a gap when it is used again, and
// they must never read as loss, quiet or a pause, on any surface, or raise a notice: the other
// watch was recording, or nothing was worn. One test per reader of a gap record.

@Suite("Time another watch was in use")
struct OtherWatchTimeTests {
    private typealias W = TwoWatch
    private let t0 = TwoWatch.morning

    /// The Time 2, put down at 09:10 for an hour and picked up again: its own ten minutes on each
    /// side, the hour between them another watch's.
    private var pickedUpAgain: SegmentMeta {
        W.recording(
            "seg-time2", watch: nil, from: t0, to: t0 + 80 * W.minute,
            holes: [.otherWatch(t0 + 10 * W.minute, t0 + 70 * W.minute)])
    }

    private func day(_ metas: [SegmentMeta], pauses: [PauseInterval] = []) -> AttributedDayCoverage {
        CoverageComputer.computeAttributed(
            dateKey: "2026-06-10", timeZoneID: "UTC", segments: metas.map { SegmentCoverageInput(meta: $0) },
            pauses: pauses)
    }

    @Test("the classifier's answer is its own, whatever reason the watch gave")
    func classified() {
        for reason in [nil, .userDisabled, .powerSave, .silenceSuppressed, .spoolOverflow] as [GapReason?] {
            var gap = Fixture.watchGap(reason: .userDisabled, missingFrames: 3_000)
            gap.origin = GapMeta.originOtherWatch
            gap.reasonRaw = reason.map { Int($0.rawValue) }
            #expect(GapClassifier([gap]).classify(gap) == .otherWatch, "\(String(describing: reason))")
            #expect(!isVisibleLossGap(gap, allGaps: [gap]))
            #expect(!isSilenceGap(gap))
            // The phone's own count of the same missing frames is not loss either.
            let skip = Fixture.sequenceSkipGap(missingFrames: 2_000, firstSequence: 500)
            #expect(GapClassifier([gap, skip]).classify(skip) == .otherWatch)
        }
        // A skip that reaches past it is still loss: something of this watch's own is missing.
        var gap = Fixture.watchGap(reason: .userDisabled, missingFrames: 3_000)
        gap.origin = GapMeta.originOtherWatch
        let beyond = Fixture.sequenceSkipGap(missingFrames: 3_001)
        #expect(GapClassifier([gap, beyond]).classify(beyond) == .loss)
    }

    @Test("a recording is as long as it recorded, and is missing nothing")
    func lengthAndMissingTime() {
        #expect(totalGapMs(pickedUpAgain) == 0)
        #expect(displayGapMs(pickedUpAgain) == 0)
        #expect(displaySegmentDurationMs(pickedUpAgain) == 20 * W.minute)
        #expect(askGapSummary(pickedUpAgain) == nil)
    }

    @Test("the transcript has no row for it, beside rows for real loss and real quiet")
    func transcriptRows() {
        let meta = W.recording(
            "seg-time2", watch: nil, from: t0, to: t0 + 80 * W.minute,
            holes: [
                .lost(t0 + 2 * W.minute, t0 + 3 * W.minute),
                .quiet(t0 + 5 * W.minute, t0 + 6 * W.minute),
                .otherWatch(t0 + 10 * W.minute, t0 + 70 * W.minute),
            ])
        func turn(_ minute: Int64) -> SearchKit.TranscriptSegment {
            SearchKit.TranscriptSegment(
                text: "minute \(minute)", startMs: minute * W.minute, endMs: minute * W.minute + 58_000, speaker: "1")
        }
        let items = transcriptTimelineItems(
            meta: meta, segments: [0, 1, 3, 4, 6, 7, 8, 9, 70, 71].map { turn(Int64($0)) })
        let pauses = items.compactMap(\.asPause)
        #expect(pauses.filter(\.missing).map(\.startMs) == [2 * W.minute])
        #expect(pauses.allSatisfy { !$0.reasons.contains { $0.code == "otherWatch" } })
        #expect(pauses.reduce(0) { $0 + $1.missingMs } == W.minute)
    }

    @Test("the day strip draws nothing for it: off, or what the other watch recorded")
    func coverage() {
        let alone = day([pickedUpAgain])
        #expect(alone.lossRecords.isEmpty && alone.watchPauseRecords.isEmpty && alone.silence.isEmpty)
        let used = alone.spansWithWatchQuiet.filter { $0.kind != .off }
        #expect(used.allSatisfy { $0.kind == .recorded })
        #expect(used.map(\.durationMs) == [10 * W.minute, 10 * W.minute])

        let round2 = W.recording(
            "seg-round2", watch: "w2", from: t0 + 10 * W.minute, to: t0 + 70 * W.minute)
        let both = day([pickedUpAgain, round2])
        #expect(both.spansWithWatchQuiet.filter { $0.kind != .off } == [
            CoverageSpan(kind: .recorded, startMs: t0, endMs: t0 + 80 * W.minute)
        ])
        #expect(both.coverage.totalMissingMs == 0)
    }

    @Test("one watch's silence is not quiet where the other has audio, and is where it has not")
    func silenceAcrossWatches() {
        let time2 = W.recording(
            "seg-time2", watch: nil, from: t0, to: t0 + 30 * W.minute,
            holes: [.quiet(t0 + 5 * W.minute, t0 + 25 * W.minute)])
        let round2 = W.recording(
            "seg-round2", watch: "w2", from: t0 + 10 * W.minute, to: t0 + 20 * W.minute,
            holes: [.quiet(t0 + 12 * W.minute, t0 + 13 * W.minute)])
        #expect(
            CoverageComputer.silenceWindows([time2, round2]) == [
                (t0 + 5 * W.minute)..<(t0 + 10 * W.minute),
                (t0 + 12 * W.minute)..<(t0 + 13 * W.minute),
                (t0 + 20 * W.minute)..<(t0 + 25 * W.minute),
            ])
    }

    @Test("two watches counting the same stream id keep their own interruptions")
    func sameStreamIdOnTwoWatches() {
        let time2 = W.recording(
            "seg-time2", watch: nil, from: t0, to: t0 + 20 * W.minute,
            holes: [.lost(t0 + 5 * W.minute, t0 + 10 * W.minute)], stream: 7)
        let round2 = W.recording(
            "seg-round2", watch: "w2", from: t0, to: t0 + 20 * W.minute, stream: 7)
        let both = day([time2, round2]).coverage
        #expect(both.totalMissingMs == 0)
        #expect(both.totalRecordedMs == 20 * W.minute)
    }

    @Test("the archive is told of no hole, and no missing minutes")
    func archive() {
        let piece = ArchiveExport.Piece(
            member: ConversationMember(segmentId: "seg-time2"), meta: pickedUpAgain)
        let window = t0..<(t0 + 80 * W.minute)
        #expect(ArchiveExport.holes([piece], window: window).isEmpty)
        #expect(ArchiveExport.missingMs([piece], window: window) == 0)
        #expect(ArchiveExport.recordedMs([piece], window: window) == 20 * W.minute)
    }

    @Test("the recording's bars carry no marker for it")
    func waveform() async {
        let frames = (0..<100).map { FrameRecord(sequence: UInt32($0), sampleIndex: UInt64($0) * 320, payload: [1]) }
        let meta = Fixture.meta(gaps: [
            GapMeta(
                firstMissingSequence: 50, missingFrameCount: 180_000, firstMissingSampleIndex: 16_000,
                origin: GapMeta.originOtherWatch, reasonRaw: Int(GapReason.userDisabled.rawValue))
        ])
        let built = await SegmentWaveformBuilder(decoder: nil).build(meta: meta) { frames }
        #expect(built.gapMarkers.isEmpty)
    }

    @Test("History names no cause for it and never calls a covered copy unread")
    func history() {
        var gap = Fixture.watchGap(reason: .userDisabled, missingFrames: 3_000)
        gap.origin = GapMeta.originOtherWatch
        #expect(HistoryDayBuilder.lossCause(of: gap) == nil)

        // The Round 2 was in use, 09:00 to 10:30, and is transcribed. The Time 2 recorded the
        // same hour and a half from a drawer; its copy waits, untranscribed, as long as it is covered.
        let round2 = W.recording("seg-round2", watch: "w2", from: t0, to: t0 + 90 * W.minute)
        let time2 = W.recording(
            "seg-time2", watch: nil, from: t0, to: t0 + 90 * W.minute, state: .pending)
        func kinds(_ metas: [SegmentMeta]) -> [HistoryGap.Kind] {
            let day = HistoryDayBuilder.build(
                HistoryDayBuilder.Input(
                    dateKey: "2026-06-10",
                    windows: [HistoryDayWindow(range: (t0 - 4 * W.hour)..<(t0 + 20 * W.hour), zoneID: "UTC")],
                    segments: metas.map { SegmentCoverageInput(meta: $0) },
                    segmentStates: metas.compactMap { HistorySegmentState(meta: $0) }))
            return day.items.compactMap { item in
                if case .gap(let gap) = item { return gap.kind }
                return nil
            }
        }
        #expect(kinds([round2, time2]) == [.noConversation])
        #expect(kinds([time2, round2]) == [.noConversation])
        // On its own it is what it is.
        #expect(kinds([time2]) == [.notTranscribedYet])
        // And a hole in the Round 2's audio that the Time 2 fills, unread, is not yet read.
        let holed = W.recording(
            "seg-round2", watch: "w2", from: t0, to: t0 + 90 * W.minute,
            holes: [.lost(t0 + 30 * W.minute, t0 + 60 * W.minute)])
        #expect(kinds([holed, time2]) == [.noConversation, .notTranscribedYet, .noConversation])
    }

    @Test("no notice, however long, and one for what is left when the watch was the one in use")
    func notice() async {
        let notifier = RecordingLossNotifier()
        let evaluator = LossEventEvaluator(notifier: notifier)
        // The watch's own record: three hours, in one piece, with the reason a pause has.
        let reported = Fixture.watchGap(reason: .transportReset, missingFrames: 540_000)
        var elsewhere = reported
        elsewhere.origin = GapMeta.originOtherWatch
        #expect(
            await evaluator.gapPersisted(
                meta: Fixture.meta(gaps: [elsewhere]), gap: elsewhere, isSegmentOpen: false, nowMs: 0) == nil)
        // Handed over as the watch sent it, while the sidecar already has it split.
        #expect(
            await evaluator.gapPersisted(
                meta: Fixture.meta(gaps: [elsewhere]), gap: reported, isSegmentOpen: false, nowMs: 0) == nil)
        #expect(notifier.events.isEmpty)

        // The last forty seconds were after it was picked up again: those were missed.
        elsewhere.missingFrameCount -= 2_000
        var own = reported
        own.firstMissingSequence += elsewhere.missingFrameCount
        own.missingFrameCount = 2_000
        let fired = await evaluator.gapPersisted(
            meta: Fixture.meta(gaps: [elsewhere, own]), gap: reported, isSegmentOpen: false, nowMs: 0)
        #expect(fired?.durationMs == 40_000)
    }
}
