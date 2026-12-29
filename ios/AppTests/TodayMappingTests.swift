import AppDB
import Foundation
import LiveAudio
import Receiver
import StatusUI
import Testing

/// The Today source's kit→display mapping, which had no tests at all — which is how
/// `snippet: nil` survived in the one place the Q6 rolling live preview is produced.
@Suite("today mapping") @MainActor
struct TodayMappingTests {

    @Test func pendingMinuteReplacesOnlyUnconfirmedTicksAndNeverCoversLoss() {
        let now: Int64 = 90_000
        func bar(_ step: Int64, _ state: WaveformBarState) -> LiveAudio.WaveformBar {
            .init(timeMs: now - step * 750, amplitude: 0, state: state, segmentId: nil)
        }
        let bars = [bar(8, .recorded), bar(6, .silence), bar(4, .gap),
                    bar(2, .suppressedSilence), bar(1, .inferredSilence)]
        func minute(_ pending: Int64?, hold: Int64? = nil) -> [WaveformBar?] {
            LiveTodayDataSource.minute(
                bars: bars, transcribed: [:], nowMs: now, pending: pending.map(StreamEvidence.PendingAudio.fromMs), holdingFromMs: hold)
        }
        let opening = minute(now - 120_000)
        #expect(opening.filter { $0?.pending == true }.count == 76)
        let draining = minute(now - 4_500)
        #expect(draining[70] == nil)
        #expect(draining[71]?.state == .captured)
        #expect(draining[73]?.state == .quiet)
        #expect(draining[75]?.state == .missing)
        #expect(draining[77]?.state == .skipped)
        #expect(draining[78]?.state == .pending(confirmed: true))
        #expect(draining[79]?.state == .pending(confirmed: true))
        // Keep both kinds of quiet and the loss marker out of the arrow spans.
        #expect(WaveformTransfer(draining).ranges == [74..<75, 76..<77, 78..<80])
        #expect(WaveformTransfer(draining).confirmed)
        #expect(!WaveformTransfer(minute(nil, hold: now - 4_500)).confirmed)
        #expect(minute(nil, hold: now - 4_500)[78]?.state == .pending(confirmed: false))
        #expect(minute(nil)[78]?.state == .skipped)
        #expect(minute(nil)[79] == nil)
    }

    @Test func olderAudioFillsFromTheLeftWithoutMovingNewerBars() {
        let now: Int64 = 90_000
        let step: Int64 = 750
        let oldest = now - 79 * step
        // Last 49 bars have already arrived, just as when opening the app during a burst.
        func minute(_ through: Int, _ waiting: StreamEvidence.PendingAudio?) -> [WaveformBar?] {
            let bars = (0..<80).map { i -> LiveAudio.WaveformBar in
                let known = i < through || i >= 31
                return .init(timeMs: oldest + Int64(i) * step, amplitude: 0.7,
                             state: known ? .recorded : .inferredSilence, segmentId: "s")
            }
            return LiveTodayDataSource.minute(
                bars: bars, transcribed: [:], nowMs: now, pending: waiting, holdingFromMs: nil)
        }
        let opening = minute(0, .durationMs(31 * step))
        #expect(WaveformTransfer(opening).ranges == [0..<31])
        #expect(WaveformTransfer(opening).label != nil)
        #expect(opening.prefix(31).allSatisfy { $0?.pending == true })
        #expect(opening.suffix(49).allSatisfy { $0?.state == .captured })
        for i in 1...31 {
            let next = minute(i, i == 31 ? nil : .fromMs(oldest + Int64(i) * step))
            let transfer = WaveformTransfer(next)
            #expect(transfer.ranges == (i == 31 ? [] : [i..<31]))
            #expect((transfer.label != nil) == (i < 31))
            #expect(next.prefix(i).allSatisfy { $0?.state == .captured })
            #expect(next[i..<31].allSatisfy { $0?.pending == true })
            #expect(next.suffix(49) == opening.suffix(49))
        }
        #expect(minute(0, nil).prefix(31).allSatisfy { $0?.state == .skipped })
        #expect(WaveformTransfer(minute(0, nil)).label == nil)
    }

    private func row(
        id: String = "c1", title: String? = nil, isLive: Bool = false,
        startMs: Int64 = 1_756_000_000_000, durationMs: Int64 = 24 * 60_000
    ) -> ConversationListRow {
        ConversationListRow(
            id: id, title: title, startMs: startMs, endMs: startMs + durationMs, isLive: isLive)
    }

    private func liveSnapshot(_ texts: [String]) -> LiveSnapshot {
        LiveSnapshot(
            startedLine: "started 12:04 PM",
            isLive: true,
            items: texts.enumerated().map { offset, text in
                .turn(
                    TranscriptTurn(
                        id: "t\(offset)", speakerLabel: "S1", name: "Roger", role: .you,
                        text: text))
            })
    }

    // MARK: - The rolling live line

    /// The defect: this mapper passed `snippet: nil` unconditionally while `PreviewTodayData`
    /// supplied the line, so the live preview rendered in every artboard and in no build.
    @Test func theLiveRowCarriesTheRollingLine() {
        let display = LiveTodayDataSource.conversationRow(
            row(title: "App redesign session", isLive: true),
            liveSnippet: LiveTodayDataSource.liveSnippet(
                liveSnapshot(["Earlier words.", "So the settings pages each push from one root."]))
        )

        let snippet = display.snippet
        #expect(snippet != nil, "the live row must show what is being said")
        #expect(snippet?.contains("settings pages each push from one root") == true)
        // Newest words, not the first thing said an hour ago.
        #expect(snippet?.contains("Earlier words") == false)
    }

    /// A finished row is not live and has no rolling anything — passing a stale line onto it
    /// would be worse than none.
    @Test func aFinishedRowNeverCarriesALiveLine() {
        let display = LiveTodayDataSource.conversationRow(
            row(title: "Coffee with Dana"), liveSnippet: "“…something…”")
        #expect(display.snippet == nil)
    }

    /// Nothing recognised yet is nothing to quote: an empty pair of quotation marks is
    /// decoration, and this screen does not decorate.
    @Test func noRecognisedWordsMeansNoSnippet() {
        #expect(LiveTodayDataSource.liveSnippet(liveSnapshot([])) == nil)
        #expect(LiveTodayDataSource.liveSnippet(liveSnapshot(["   "])) == nil)
        #expect(
            LiveTodayDataSource.liveSnippet(
                LiveSnapshot(startedLine: "", isLive: false, items: [])) == nil)
    }

    // MARK: - Row meta and title

    @Test func aLiveRowSaysSoFar() {
        let live = LiveTodayDataSource.conversationRow(row(isLive: true))
        let finished = LiveTodayDataSource.conversationRow(row())
        #expect(live.meta.hasSuffix(" so far"))
        #expect(!finished.meta.hasSuffix(" so far"))
    }

    /// An untitled row says which kind of untitled it is rather than rendering blank.
    @Test func anUntitledRowFallsBackByLiveness() {
        #expect(LiveTodayDataSource.conversationRow(row(isLive: true)).title == "Recording now")
        #expect(LiveTodayDataSource.conversationRow(row()).title == "Conversation")
        #expect(LiveTodayDataSource.conversationRow(row(title: "Named")).title == "Named")
    }

    // MARK: - Follow-ups

    /// Today shows the three that matter and says how many there are altogether. The old card
    /// counted done items in its "See all N" and capped the whole thing at 20, so a person with
    /// 40 open follow-ups was told there were 20 — and a ticked one still took up a row.
    @Test func todayShowsThreeFollowUpsAndCountsTheRest() {
        func item(_ id: String, dueInDays: Int?) -> FollowUpItem {
            FollowUpItem(
                id: id, text: id, done: false,
                dueAtMs: dueInDays.map { Int64(Date().timeIntervalSince1970 + Double($0) * 86_400) * 1000 },
                priority: .normal, quote: nil, why: nil, origin: .ai,
                createdAtMs: 1_000, completedAtMs: nil, archivedAtMs: nil,
                snoozedUntilMs: nil, sourceConversationId: nil, sourceConversationTitle: nil)
        }
        let model = TodayViewModel(
            dataSource: FixedTodaySource(
                recovering: false,
                followUps: [item("a", dueInDays: 0), item("b", dueInDays: 2), item("c", dueInDays: nil)],
                openFollowUpCount: 9))
        #expect(model.visibleFollowUps.count == 3)
        #expect(model.openFollowUpCount == 9)
    }

    /// The tick has to land on the row before the database has answered, or it reads exactly
    /// the way it used to: as nothing happening.
    @Test func tickingAFollowUpFillsTheCircleImmediately() {
        let item = FollowUpItem(
            id: "fu", text: "Take Theo at 7:00", done: false, dueAtMs: nil, priority: .normal,
            quote: nil, why: nil, origin: .ai, createdAtMs: 1_000, completedAtMs: nil,
            archivedAtMs: nil, snoozedUntilMs: nil, sourceConversationId: nil,
            sourceConversationTitle: nil)
        let source = FixedTodaySource(
            recovering: false, followUps: [item], openFollowUpCount: 1)
        let model = TodayViewModel(dataSource: source)
        #expect(model.visibleFollowUps.first?.done == false)
        model.toggleFollowUp(item)
        #expect(model.visibleFollowUps.first?.done == true)
        #expect(source.lastSetDone?.done == true)
    }

    // MARK: - The empty state during startup recovery

    /// A migrated first launch spends tens of seconds importing, during which Today is
    /// truthfully empty — and told a user with hundreds of recordings "Ready when you are."
    /// `StartupSequencer.onStep` reported every step of that all along, into a default no-op.
    @Test func anEmptyTodayDuringRecoveryDoesNotClaimThereIsNothing() {
        let model = TodayViewModel(dataSource: FixedTodaySource(recovering: true))
        #expect(model.isEmpty)
        #expect(model.isRecovering)
        #expect(!model.isFirstRun)
        #expect(model.emptyLine == Copy.Empty.todayRecovering)
    }

    @Test func anEmptyTodayAfterRecoveryIsTheFirstRun() {
        let model = TodayViewModel(dataSource: FixedTodaySource(recovering: false))
        #expect(model.isFirstRun)
        #expect(!model.isRecovering)
        #expect(model.emptyLine == Copy.Empty.todayFirstRun)
    }

    @Test func aTodayWithContentHasNoEmptyLineEitherWay() {
        let model = TodayViewModel(
            dataSource: FixedTodaySource(
                recovering: true,
                conversations: [
                    ConversationRowDisplay(
                        id: "c1", title: "Coffee with Dana", meta: "9:12 AM · 24 min",
                        snippet: nil, isLive: false)
                ]))
        #expect(!model.isEmpty)
        #expect(model.emptyLine == nil)
    }
}

/// A `TodayDataSource` that reports one fixed snapshot — enough to drive the view model's
/// derivations without a runtime behind it.
@MainActor
private final class FixedTodaySource: TodayDataSource {
    private let value: TodaySnapshot
    private(set) var lastSetDone: (id: String, done: Bool)?

    init(
        recovering: Bool, conversations: [ConversationRowDisplay] = [],
        followUps: [FollowUpItem] = [], openFollowUpCount: Int = 0
    ) {
        value = TodaySnapshot(
            status: StatusModel(
                family: .notRecording, headline: StatusCopy.notRecording,
                detail: StatusCopy.notRecordingLine, dot: .neutral, action: .start),
            liveMinute: [], coverage: nil, recap: nil, followUps: followUps,
            openFollowUpCount: openFollowUpCount,
            conversations: conversations, recovering: recovering)
    }

    func todaySnapshot() -> TodaySnapshot { value }
    func todayUpdates() -> AsyncStream<TodaySnapshot> {
        AsyncStream { $0.yield(value) }
    }
    func requestPause() {}
    func perform(_ action: StatusAction) {}
    func setFollowUpDone(id: String, done: Bool) { lastSetDone = (id, done) }
}
