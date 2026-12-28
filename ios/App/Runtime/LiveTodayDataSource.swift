import AppDB
import CompanionRuntime
import Foundation
import Intelligence
import LiveAudio
import Receiver
import SearchKit
import SegmentStore
import StatusUI
import Transcription
import UIKit

// The real Today + Live sources. `PreviewTodayData` renders the artboards; this renders the
// database, the spool and the receiver — the mapping from kit types into the screens' display
// models lives here and nowhere else.
//
// One rebuild path: every trigger (receiver state, diagnostics, library changes, follow-up
// changes, the waveform, a slow tick for coverage) coalesces into `refresh()`, which publishes
// one `TodaySnapshot` and one `LiveSnapshot`.

@MainActor
final class LiveTodayDataSource {
    private let composition: AppComposition
    private var todaySnapshotValue: TodaySnapshot
    private var liveSnapshotValue = LiveSnapshot(startedLine: "", isLive: false, items: [])

    private var todayContinuations: [UUID: AsyncStream<TodaySnapshot>.Continuation] = [:]
    private var liveContinuations: [UUID: AsyncStream<LiveSnapshot>.Continuation] = [:]

    private var tasks: [Task<Void, Never>] = []
    private var refreshTask: Task<Void, Never>?
    private var momentTask: Task<Void, Never>?
    private var markedMoments: [Moment] = []
    /// The monitor's raw bars, kept in kit form so the row can be re-placed on the time axis at
    /// every publish — a snapshot built ten seconds ago must not be redrawn as if it were now.
    private var liveBars: [LiveAudio.WaveformBar] = []
    /// What transcription has heard, per segment, as stream sample ranges (everything, once a
    /// durable transcript covers the segment as it stands). This is what turns a live bar from
    /// captured to transcribed — without it the row had no path to the transcribed colour at
    /// all and stayed lilac no matter how well live transcription was keeping up. Ranges, not a
    /// boundary: audio held on the watch and sent late is heard after what came later.
    private var transcribedThrough: [String: SampleRanges] = [:]
    /// Wall clock of the last transcription-boundary poll, so the 4 Hz waveform tick re-reads the
    /// live previews about once a second instead of on every frame.
    private var lastBoundaryPollMs: Int64 = 0

    init(composition: AppComposition) {
        self.composition = composition
        todaySnapshotValue = TodaySnapshot(
            status: LiveTodayDataSource.status(composition),
            liveMinute: [],
            coverage: nil,
            recap: nil,
            followUps: [],
            openFollowUpCount: 0,
            conversations: []
        )
    }

    /// Starts the observations. Called once, from `AppComposition.install`.
    func start() {
        guard tasks.isEmpty else { return }
        let composition = self.composition

        tasks.append(
            Task { [weak self] in
                for await _ in composition.runtime.receiverState.stream() {
                    self?.scheduleRefresh()
                }
            })
        tasks.append(
            Task { [weak self] in
                // `lastRefreshedAtMs` changes on every diagnostics refresh — the pipeline runs
                // one per pass, every 1–5 s while recording — so comparing raw values would
                // rebuild the whole Today model on a timer that never stops. Only a change in
                // what the snapshot SAYS is worth a rebuild.
                var previous: RuntimeDiagnostics?
                for await value in composition.runtime.diagnostics.stream() {
                    var normalized = value
                    normalized.lastRefreshedAtMs = 0
                    var previousNormalized = previous
                    previousNormalized?.lastRefreshedAtMs = 0
                    previous = value
                    if normalized == previousNormalized { continue }
                    self?.scheduleRefresh()
                }
            })
        tasks.append(
            Task { [weak self] in
                for await _ in composition.runtime.library.observeLibrary() {
                    self?.scheduleRefresh()
                }
            })
        tasks.append(
            Task { [weak self] in
                for await _ in composition.runtime.library.observeOpenFollowUps() {
                    self?.scheduleRefresh()
                }
            })
        tasks.append(
            Task { [weak self] in
                for await bars in await composition.monitor.barsUpdates() {
                    guard let self else { return }
                    liveBars = bars
                    // The boundary moves on the transcribers' own schedule (~5 s), not on
                    // `refresh()`'s ten-second tick, so poll it here — cheap, throttled, and on
                    // the one path that already runs whenever the row is redrawn.
                    await pollTranscribedBoundary()
                    // The published snapshot has to carry the new row, not just the new field:
                    // `publish()` yields `todaySnapshotValue`, so assigning a private property
                    // and publishing left the waveform on screen frozen until the next full
                    // refresh — up to ten seconds behind the audio it was drawing.
                    //
                    // Today only: this ticks at 4 Hz while recording, and yielding the live
                    // snapshot too made the Live screen re-diff its whole transcript four
                    // times a second for a waveform it does not draw.
                    todaySnapshotValue.liveMinute = liveMinuteSlots()
                    publishToday()
                }
            })
        // Coverage, the recap card and the elapsed-time lines are wall-clock derived, so they
        // need a slow tick even when nothing else changes.
        tasks.append(
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    self?.scheduleRefresh()
                }
            })
        // Everything above is deferred while the app is in the background (see `refresh`), so the
        // first thing a returning app does is rebuild what it deferred.
        tasks.append(
            Task { [weak self] in
                let notifications = NotificationCenter.default.notifications(
                    named: UIApplication.didBecomeActiveNotification)
                for await _ in notifications {
                    self?.updateMomentObservation()
                    self?.scheduleRefresh()
                }
            })
        tasks.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didEnterBackgroundNotification) {
                self?.momentTask?.cancel()
                self?.momentTask = nil
            }
        })
        scheduleRefresh()
    }

    /// Whether a rebuild is worth doing right now: someone can see the result.
    ///
    /// The Today model is rebuilt on every receiver, diagnostics and library event and on a
    /// ten-second tick -- a library query, the follow-ups, the recap, the live transcript walk.
    /// It used to do that around the clock while the app sat in the background (residency keeps
    /// the process awake for as long as the watch streams), which a CPU profile put at a tenth of
    /// a core, for a screen with nobody in front of it. In the background only the timed-pause
    /// resolver runs; the model is rebuilt on the way back to the foreground.
    private var canRebuild: Bool {
        UIApplication.shared.applicationState != .background
    }

    deinit {
        for task in tasks { task.cancel() }
        refreshTask?.cancel()
        momentTask?.cancel()
    }

    private func updateMomentObservation() {
        guard canRebuild, !todayContinuations.isEmpty || !liveContinuations.isEmpty else {
            momentTask?.cancel(); momentTask = nil
            return
        }
        guard momentTask == nil else { return }
        let store = MomentStore(db: composition.database)
        momentTask = Task { [weak self] in
            do {
                for try await marks in store.observe() {
                    guard !Task.isCancelled, let self else { return }
                    guard markedMoments != marks else { continue }
                    markedMoments = marks
                    scheduleRefresh()
                }
            } catch { /* A later foreground entry retries. */ }
        }
    }

    // MARK: - Rebuild

    /// Set when a trigger arrives while a refresh is already running, so the newest state is
    /// picked up by one follow-up pass instead of being silently dropped.
    private var refreshAgain = false

    private func scheduleRefresh() {
        guard refreshTask == nil else {
            refreshAgain = true
            return
        }
        refreshTask = Task { [weak self] in
            repeat {
                self?.refreshAgain = false
                // A short settle: DB-write bursts (transcription landing, regrouping) tick the
                // observations several times back to back, and one rebuild that sees the final
                // state beats five that each redraw an intermediate one.
                try? await Task.sleep(for: .milliseconds(150))
                await self?.refresh()
            } while self?.refreshAgain == true
            self?.refreshTask = nil
        }
    }

    private func refresh() async {
        let composition = self.composition
        let nowMs = composition.clock.nowMs
        let zone = TimeZone.current.identifier
        let dateKey = LogicalDay.dateKey(forMs: nowMs, timeZoneID: zone)

        // An opt-in timed pause that has come due resumes HERE — on the runtime's own refresh
        // tick, which runs every ten seconds and on every receiver/library event for as long as
        // the process lives. Deliberately not in a view model: a pause the person set must end
        // whether or not Today is on screen, and it must end correctly after a relaunch (the
        // schedule is persisted, and this is the first thing that reads it). See
        // `App/Services/CapturePauseSchedule.swift`.
        CapturePauseResolver.resolveIfDue(settings: composition.settings, nowMs: nowMs) {
            [weak self] intent in
            self?.applyCaptureIntent(intent, source: .schedule)
            // An auto-resume is the one capture change nobody taps, so it is the one the widget
            // is most likely to be looking at when it happens.
            CaptureController.reloadWidgetSurfaces()
        }

        // The pause resolver above must run whether or not anyone is looking; nothing below it
        // needs to. `willEnterForeground` schedules the rebuild this skips.
        guard canRebuild else { return }

        let openSegmentId = await composition.store.openSegmentId(
            of: composition.receiver.watches.registry.active.value.id)
        composition.openSegment.set(openSegmentId)

        let segments = await composition.store.listSegments()
        let pauses = (try? await composition.pauseJournal.intervals(
            overlappingMs: nowMs - 48 * 60 * 60 * 1000, nowMs)) ?? []

        let sections = (try? await composition.runtime.library.library()) ?? []
        let todaySection = sections.first { $0.dateKey == dateKey }
        let rows = todaySection?.rows ?? []
        let marked = markedMoments.sorted { ($0.wallMs, $0.id) < ($1.wallMs, $1.id) }
        // `.open` INCLUDES snoozed rows — the Follow-ups list wants them, sectioned under "Put
        // off". Today does not: something deliberately deferred is by definition not on today's
        // list, and a row that came back the moment you put it off read as the snooze failing.
        // Filtering here rather than at the query keeps `openFollowUpCount` honest too — it was
        // counting deferred items into "See all N".
        let openFollowUps =
            ((try? await composition.followUps.list(scope: .open, nowMs: nowMs)) ?? [])
            .filter { ($0.snoozedUntilMs ?? 0) <= nowMs }
        let followUps = await Self.followUpItems(
            Array(openFollowUps.prefix(Self.followUpsShown)), composition: composition)
        let recap = try? await composition.recapStore.load(dateKey: dateKey)

        // Live first: the rolling line the live row shows comes out of the live transcript this
        // builds, so the Today snapshot below has something to put in `snippet` instead of the
        // hard-coded nil it used to carry.
        // `pauses` goes in too: the live screen's timeline draws the conversation's own span
        // with the same coverage computation this day strip uses, and a paused window has to
        // render as paused there for the same reason it does here.
        await refreshLive(
            openSegmentId: openSegmentId, rows: rows, pauses: pauses, moments: marked)
        let liveLine = Self.liveSnippet(liveSnapshotValue)

        let status = Self.status(composition)
        // The row's live-silence fill is gated on exactly the claim the card makes, so a quiet
        // minute can never be drawn as quiet under a headline that says we are not hearing the
        // watch — and the fill stops the moment "Recording" does. Not while the watch is HOLDING
        // audio either: the seconds it has not sent yet are audio on their way, not silence, and
        // drawing them as the faint quiet tick was the dotted stretch under a held recording.
        let verdict = composition.runtime.streamEvidence.value.verdict(nowMs: nowMs)
        await composition.monitor.setStreamLive(
            status.family == .recording && verdict != .watchHoldsAudio)

        todaySnapshotValue = TodaySnapshot(
            status: status,
            liveMinute: liveMinuteSlots(),
            coverage: Self.coverage(
                nowMs: nowMs, zone: zone, dateKey: dateKey, segments: segments, pauses: pauses
            ),
            recap: Self.recap(
                recap, rows: todaySection?.rows ?? []
            ),
            followUps: followUps,
            openFollowUpCount: openFollowUps.count,
            conversations: (todaySection?.rows ?? []).map {
                Self.conversationRow(
                    $0,
                    liveSnippet: liveLine,
                    // Only when there are no words to quote: a row already showing what is
                    // being said has answered the question the status line asks.
                    liveStatusLine: liveLine == nil ? liveSnapshotValue.status.rowLine : nil,
                    moments: marked, nowMs: nowMs
                )
            },
            recovering: composition.startup.isRecovering
        )
        publish()
    }

    /// The live conversation, whole.
    ///
    /// This used to render ONLY the open segment's rolling preview, so everything captured
    /// before the current segment vanished from the screen the moment the link dropped and
    /// the watch opened a new one — while the user was watching. The conversation's members
    /// are walked in order instead: durable transcripts for the ones already transcribed,
    /// the live preview for the segment still open, and the newest block marked as the tail
    /// still being written.
    ///
    /// Its PIECES, that is. The live conversation usually starts partway through a recording —
    /// the one before it ended there — so its first member is a range of that segment, and
    /// rendering the whole member opened the live screen on the end of a conversation that
    /// had already finished. (The timeline strip needs no such cut: it is clipped to the
    /// conversation's own start, `live.startMs`, whatever its members hold before that.)
    private func refreshLive(
        openSegmentId: String?, rows: [ConversationListRow], pauses: [PauseInterval], moments: [Moment]
    ) async {
        guard let live = rows.first(where: \.isLive) else {
            liveSnapshotValue = LiveSnapshot(
                startedLine: "", isLive: false, items: [], status: liveStatus())
            pruneTranscribedThrough(keeping: [])
            return
        }
        let nowMs = composition.clock.nowMs
        let started = Date(timeIntervalSince1970: Double(live.startMs) / 1000)

        // Both live sources can have produced text for the open segment — the realtime socket
        // while it was up, the chunk path for whatever it never heard — so the screen shows
        // their union rather than dropping one, and names whichever produced the newest words.
        var preview: LiveTranscriptPreview?
        if let openSegmentId { preview = await mergedPreview(openSegmentId) }
        // Stored audio no transcriber has heard yet gets a row of its own, worded for whether
        // live transcription is actually working — and none at all when transcription was never
        // set up, where the status line already says so and every stretch would be one.
        let status = liveStatus()
        let pendingLabel: String? =
            switch status {
            case .transcriptsOff: nil
            case .liveTranscriptionDown: Copy.Live.notTranscribedYet
            case .listening, .quiet, .notHearingWatch: Copy.Live.transcribing
            }

        let detail = try? await composition.runtime.library.conversation(id: live.id)
        let assignments =
            (try? await composition.people.assignments(forConversation: live.id)) ?? []
        var items: [TranscriptItem] = []
        var zone: TimeZone?
        var memberIds: Set<String> = []

        // One off-main pass for the members' sidecars and durable transcripts. This refresh
        // runs on every pipeline tick while recording, and decoding a long conversation's
        // word-timing JSON inline here was the recurring main-thread stall that made the whole
        // app feel laggy while a recording was live.
        let pieces = detail?.pieces ?? []
        let allMemberIds = pieces.map(\.segmentId)
        let identities = (try? await SpeakerCorrectionStore(db: composition.database)
            .snapshot(segmentIds: allMemberIds)) ?? .init()
        let metas = await LiveWorld.loadMetas(allMemberIds, files: composition.files)
        let durables = await LiveWorld.loadTranscripts(allMemberIds, store: composition.transcripts)

        for member in pieces {
            // The open segment's meta places the transcript in time and carries the gaps the
            // watch has already reported, so quiet/missing show up while recording rather
            // than only at the end.
            guard let meta = metas[member.segmentId] else { continue }
            if zone == nil { zone = TranscriptItems.timeZone(meta) }
            let isOpen = member.segmentId == openSegmentId
            memberIds.insert(member.segmentId)
            // A transcript in the store counts only if it covers the segment AS IT NOW STANDS
            // (`SegmentMeta.hasCurrentTranscript`). After a relaunch mid-recording the segment
            // can be closed, transcribed within seconds, and then reattached by the watch: the
            // file holds the first minute, the recording runs on for a quarter of an hour, and
            // reading the file as the transcript showed that minute and then "quiet" for the
            // rest. An open segment always renders from the live preview; a closed one renders
            // from it too until its transcription has settled again.
            // Settled includes "no speech", which has no transcript file and needs none.
            let settled = !isOpen && meta.hasCurrentTranscript
            let memberPreview =
                settled ? nil
                : isOpen ? preview : await mergedPreview(member.segmentId)
            // A closed member with neither shows what the store has — a migrated recording, or
            // one whose preview has already been let go — rather than nothing. Never the open one.
            let stored =
                settled || (!isOpen && memberPreview == nil) ? durables[member.segmentId] : nil
            // Cut to the conversation's piece of the segment; `TranscriptItems.member` is told
            // the piece too, which is what cuts the live preview (on the wall clock, where
            // `piece` cannot reach) and the quiet and missing rows.
            let durable = stored?.piece(member)
            // A finished transcript covers its whole segment, so every bar of it is transcribed.
            if settled { transcribedThrough[member.segmentId] = SampleRanges([0..<UInt64.max]) }
            // Durable text wins wherever it is current — it is the same text this conversation
            // will keep. The preview covers the recording still being made.
            let segments: [SearchKit.TranscriptSegment]
            if let durable {
                segments = durable.segments.map {
                    SearchKit.TranscriptSegment(
                        text: $0.text, startMs: $0.startMs, endMs: $0.endMs, speaker: $0.speaker)
                }
            } else if let memberPreview {
                segments = memberPreview.segments.map {
                    SearchKit.TranscriptSegment(
                        text: $0.text, startMs: $0.startMs, endMs: $0.endMs, speaker: $0.speaker)
                }
            } else {
                segments = []
            }

            // No timings yet on the preview: one unstamped, still-growing row. Text that cannot
            // be placed goes to the piece that STARTS its segment (the rule
            // `SegmentTranscript.piece` applies), so a piece that begins partway through shows
            // nothing until the preview has timings to be cut by.
            if durable == nil, segments.isEmpty, let memberPreview,
                !memberPreview.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                if member.startMediaMs == nil {
                    items.append(
                        contentsOf: TranscriptItems.untimedTail(
                            segmentId: member.segmentId, text: memberPreview.text))
                }
                continue
            }

            // What of this member's stored audio nothing has heard yet: the stretch held on the
            // watch and sent late, recorded while the app was away, or not reached yet after a
            // relaunch. Only for the recording still being made, or a just-closed one still
            // showing its preview — never over a settled one, or one whose transcription failed.
            let unheard: [Range<Int64>] =
                durable == nil && pendingLabel != nil && (isOpen || memberPreview != nil)
                ? LiveTranscriptPreview.unheardWallMs(meta: meta, heard: memberPreview?.coverage)
                : []

            let built = TranscriptItems.member(
                segmentId: member.segmentId,
                meta: meta,
                segments: segments,
                words: (durable?.words ?? []).map {
                    SearchKit.TranscriptWord(
                        text: $0.text, startMs: $0.startMs, endMs: $0.endMs)
                },
                assignments: assignments,
                identities: identities,
                // The two producers disagree about which clock they are on: a durable
                // transcript is timed against the stored audio (the processor feeds the
                // provider the decoded frame log, gaps absent), while the live preview offsets
                // each chunk by `sampleOffsetMs`, which counts wall samples.
                timebase: durable != nil ? .media : .wall,
                piece: member,
                pending: unheard,
                pendingLabel: pendingLabel ?? Copy.Live.transcribing
            )
            var memberItems = built.items
            // Only the newest block of the open, not-yet-durable segment is still growing.
            if isOpen, durable == nil, let lastTurnId = built.lastTurnId,
                let index = memberItems.firstIndex(where: { $0.id == lastTurnId }),
                case .turn(var turn) = memberItems[index]
            {
                turn.isInProgress = true
                memberItems[index] = .turn(turn)
            }
            items.append(contentsOf: memberItems)
        }

        items = TranscriptItems.insertingMoments(
            moments, into: items, startMs: live.startMs, endMs: max(nowMs, live.endMs) + 1,
            timeZone: zone ?? .current)
        pruneTranscribedThrough(keeping: memberIds)

        liveSnapshotValue = LiveSnapshot(
            // The SAME id the Library will show, which is what lets the live screen carry the
            // conversation's own summary and its [Ask][Notes][Follow-ups].
            conversationId: live.id,
            startedLine: Copy.Live.startedLine(
                time: TimeFmt.time(started),
                elapsed: Formatting.duration(max(0, nowMs - live.startMs))
            ),
            isLive: live.isLive,
            items: items,
            timeZone: zone ?? .current,
            provenance: Self.liveProvenance(preview),
            status: status,
            // Provisional while the conversation is open: `EnrichmentWorker`'s live pass writes
            // one once there is enough text and rewrites it as the text grows. The screen says
            // so; nil renders nothing rather than an empty card.
            summary: live.summary,
            timeline: LiveTimeline.display(
                metas: pieces.compactMap { metas[$0.segmentId] },
                pauses: pauses,
                startMs: live.startMs,
                nowMs: nowMs,
                timeZone: zone ?? .current
            )
        )
    }

    /// Both live sources' text for one segment, as the screen shows it.
    private func mergedPreview(_ segmentId: String) async -> LiveTranscriptPreview? {
        LiveTranscriptPreview.merged(
            cloud: await composition.cloudLive.previews[segmentId],
            local: await composition.localLive.previewFor(segmentId)
        )
    }

    /// Why the live transcript has nothing new — the four honest answers behind what used to be
    /// one calm line for all of them (see `LiveTranscriptStatus`).
    ///
    /// The order is worst-first in terms of what a person can act on: a transcription that was
    /// never set up will never produce a word, so it outranks a missing link, which outranks a
    /// quiet room, which outranks an engine that is failing on audio we do have.
    private func liveStatus() -> LiveTranscriptStatus {
        Self.liveStatus(
            transcriptsConfigured: composition.settings.transcriptsConfigured,
            // The same evidence the status card weighs, so the two surfaces can never disagree
            // about whether this phone is hearing the watch.
            verdict: composition.runtime.streamEvidence.value.verdict(
                nowMs: composition.clock.nowMs),
            mode: composition.settings.transcriptionMode,
            cloudStatus: composition.cloudHealth.state.status,
            liveLocalFailing: composition.runtime.pipelineHealth.health[.liveLocal]
                .isPersistentlyFailing
        )
    }

    /// Pure, so the four answers can be tested without a composition root.
    ///
    /// Order is worst-first in terms of what a person can act on: transcription that was never
    /// set up will never produce a word, so it outranks a missing link, which outranks a quiet
    /// room, which outranks an engine failing on audio we do have.
    static func liveStatus(
        transcriptsConfigured: Bool,
        verdict: StreamVerdict,
        mode: TranscriptionMode,
        cloudStatus: CloudHealthStatus,
        liveLocalFailing: Bool
    ) -> LiveTranscriptStatus {
        if !transcriptsConfigured { return .transcriptsOff }

        switch verdict {
        case .unverified, .watchSaysNotStreaming: return .notHearingWatch
        case .watchSaysStreaming: return .quiet
        // Held delivery ends the moment the app is on screen (the watch is told to send what it
        // holds), so here it is the second before the held audio arrives.
        case .hearingAudio, .watchHoldsAudio, .unchecked: break
        }

        // Audio IS arriving, so anything missing now is the live engine's own trouble. The two
        // live paths report through different channels — the realtime socket through cloud
        // health, the chunk path through the pipeline's stage health — and either one working
        // is enough to say nothing is wrong, because the screen shows whichever produced words.
        // Hence `remoteOnly` for the cloud half: in a `-first` mode the other path is a real
        // fallback, and calling live transcription down while it is quietly working would be
        // its own kind of lie.
        let cloudLiveDown = mode == .remoteOnly && cloudStatus == .failed
        if cloudLiveDown || liveLocalFailing { return .liveTranscriptionDown }
        return .listening
    }

    private func publish() {
        publishToday()
        for continuation in liveContinuations.values { continuation.yield(liveSnapshotValue) }
    }

    private func publishToday() {
        for continuation in todayContinuations.values { continuation.yield(todaySnapshotValue) }
    }

    /// The live row, placed on a time axis ending NOW rather than right-aligned on whatever
    /// arrived last. Audio that stops therefore drains leftwards out of the window instead of
    /// standing still against the right edge while the headline says "Recording".
    private func liveMinuteSlots() -> [WaveformBar?] {
        let now = composition.clock.nowMs
        let evidence = composition.runtime.streamEvidence.value
        let streaming = composition.runtime.receiverState.value.isStreaming
        return Self.minute(
            bars: liveBars, transcribed: transcribedThrough, nowMs: now,
            pending: streaming ? evidence.pendingAudio(nowMs: now) : nil,
            holdingFromMs: streaming && evidence.verdict(nowMs: now).isHeld
                ? evidence.heldDelivery?.waitingSinceMs : nil)
    }

    /// A hold alone may be entirely skipped silence. Use neutral copy until the watch
    /// reports unsent frames. Never paint over audio, reported quiet, or an explicit gap.
    static func minute(
        bars: [LiveAudio.WaveformBar], transcribed: [String: SampleRanges], nowMs: Int64,
        pending: StreamEvidence.PendingAudio?, holdingFromMs: Int64?
    ) -> [WaveformBar?] {
        let count = WaveformView.slotCount
        let step = WaveformView.windowMs / Int64(count)
        let oldest = nowMs / step - Int64(count - 1)
        let slots = WaveformWindow.slots(
            bars: bars, nowMs: nowMs, slotCount: count, windowMs: WaveformView.windowMs)
        var result = slots.map { slot in
            slot.map { WaveformBar(kit: $0, transcribedThrough: transcribed) }
        }
        // The first report counts unsent frames, not seconds back from now. Newer audio can
        // already occupy the right side. Spend that count only on unresolved slots. Once the
        // first packet is dated, its clock takes over and no earlier slots are guessed.
        guard let waiting = pending ?? holdingFromMs.map(StreamEvidence.PendingAudio.fromMs)
        else { return result }
        var assignedMs: Int64 = 0
        for i in slots.indices.reversed() {
            switch waiting {
            case .durationMs(let ms):
                if assignedMs >= ms { return result }
            case .fromMs(let start):
                if oldest + Int64(i) < start / step { return result }
            }
            guard slots[i] == nil || slots[i]?.state == .inferredSilence else { continue }
            result[i] = WaveformBar(amplitude: 0, state: .pending(confirmed: pending != nil))
            assignedMs += step
        }
        return result
    }

    /// Re-reads how far the live transcribers have consumed the open segment. Throttled to ~1 s:
    /// the waveform ticks at 4 Hz and the previews advance far more slowly than that.
    private func pollTranscribedBoundary() async {
        let nowMs = composition.clock.nowMs
        guard nowMs - lastBoundaryPollMs >= 1_000 else { return }
        lastBoundaryPollMs = nowMs
        guard let openSegmentId = composition.openSegment.value else { return }
        guard let merged = await mergedPreview(openSegmentId) else { return }
        // Monotonic: a preview that briefly loses its tail (a socket dying mid-segment, a prune)
        // must not repaint seconds that were already shown as transcribed.
        let previous = transcribedThrough[openSegmentId] ?? SampleRanges()
        transcribedThrough[openSegmentId] = previous.union(merged.coverage)
    }

    /// Bounded to the segments the live row can actually be drawing, so a long day's worth of
    /// boundaries never accumulates behind a screen that only shows one minute.
    private func pruneTranscribedThrough(keeping ids: Set<String>) {
        transcribedThrough = transcribedThrough.filter { ids.contains($0.key) }
    }

    // MARK: - Mapping

    /// The status card. `transcriptsOff` wins until the user has actually chosen where
    /// transcription happens (6.7) — recording is safe either way, so the card says so rather
    /// than implying something is broken.
    private static func status(_ composition: AppComposition) -> StatusModel {
        let settings = composition.settings
        if !settings.transcriptsConfigured, settings.captureIntent != .off {
            return .transcriptsOff
        }
        let capture = statusModel(
            state: composition.runtime.receiverState.value,
            intent: settings.captureIntent,
            storagePauseRequested: composition.runtime.diagnostics.value.pauseRequested,
            watchServiceStateRaw: composition.runtime.watchServiceState.value,
            // The watch's own advertised name, so the sub-line names the device actually on the
            // other end. Without it the card rendered the constant "Pebble · connected" — a
            // sentence about a watch nobody had asked and a link nobody had checked.
            deviceName: composition.runtime.deviceName.value,
            // What the watch said when it refused, if it did. Without this the connect →
            // authorize → resync loop of a de-authorized receiver reads as "Connecting…" forever.
            linkFault: composition.watchLinkFault,
            // What still backs `.streaming`. The latch alone survives a watch that stops sending
            // without a clean stop, which is how the card came to say "Recording" with no live
            // conversation anywhere.
            streamVerdict: composition.runtime.streamEvidence.value.verdict(
                nowMs: composition.clock.nowMs
            )
        )
        return Self.applyingTranscriptionHealth(
            to: capture,
            transcriptionFailing: composition.runtime.pipelineHealth.health
                .transcriptionIsPersistentlyFailing
        )
    }

    /// The precedence rule for the transcripts-failing card: a capture problem ALWAYS wins.
    ///
    /// Only a card that is already saying the good thing — `.recording`, capture healthy and
    /// audio arriving — may be replaced by "Transcripts are behind". Every other family is
    /// about capture itself (paused, reconnecting, Bluetooth off, needs attention, …) and is
    /// both more urgent and more actionable, so it stays. This mirrors `transcriptsOff`, which
    /// is the same trade in the other direction: transcription may speak on this card, but
    /// never over a capture state a person needs to act on.
    static func applyingTranscriptionHealth(
        to capture: StatusModel,
        transcriptionFailing: Bool
    ) -> StatusModel {
        guard transcriptionFailing, capture.family == .recording else { return capture }
        return .transcriptsFailing
    }

    /// Internal rather than private so `CUCoverageQuietRecutTests` can pin the quiet recut on
    /// the real mapping. It is a pure static — no composition, no database, no watch — which is
    /// exactly why the recut was testable enough to be worth doing here.
    static func coverage(
        nowMs: Int64,
        zone: String,
        dateKey: String,
        segments: [SegmentMeta],
        pauses: [PauseInterval]
    ) -> CoverageDisplay? {
        guard !segments.isEmpty || !pauses.isEmpty else { return nil }
        let day = CoverageComputer.todaySoFar(
            nowMs: nowMs,
            timeZoneID: zone,
            segments: segments.map { SegmentCoverageInput(meta: $0) },
            pauses: pauses
        )
        guard let bounds = LogicalDay.bounds(ofDateKey: dateKey, timeZoneID: zone),
            bounds.endMs > bounds.startMs, !day.spans.isEmpty
        else { return nil }

        // THE QUIET LAYER. `CoverageComputer` can only separate VAD quiet from audio when it is
        // handed the frame log's sample ranges, and reading the frame log is megabytes on a path
        // that runs every ten seconds — so this call passes none, and everything the watch chose
        // not to send was counted as RECORDED. On a quiet day that is the headline: "1 hr
        // recorded" for an hour in which the watch sent a few minutes of speech, on a product
        // whose promise is that quiet and loss are never dressed up as each other or as audio.
        // The `.quiet` colour was literally unreachable from real data; only the artboard drew it.
        //
        // The watch already tells us where it suppressed silence — a reported gap whose reason is
        // `silenceSuppressed`, in the sidecars this refresh has ALREADY loaded — so this is free:
        // no extra read, no decode, one pass over gap metadata that is in memory anyway. The live
        // screen's timeline has done exactly this since it was written; running its code here is
        // what keeps the day strip and the conversation strip from disagreeing about the same
        // minute (`App/Screens/Live/LiveTimeline.swift`).
        //
        // Totals are recomputed from the recut spans rather than reused from `day`: quiet time
        // comes out of recorded, so the headline has to come out with it.
        let recut = LiveTimeline.merged(
            LiveTimeline.applyingQuiet(day.spans, silence: LiveTimeline.silenceWindows(segments)))
        let recordedMs = LiveTimeline.total(recut, .recorded)
        let missingMs = LiveTimeline.total(recut, .missing)

        let domain = Double(bounds.endMs - bounds.startMs)
        let spans = recut.map { span -> CoverageSpanDisplay in
            let lower = Double(span.startMs - bounds.startMs) / domain
            let upper = Double(span.endMs - bounds.startMs) / domain
            let range = min(max(lower, 0), 1)...min(max(upper, lower), 1)
            return CoverageSpanDisplay(
                span: CoverageSpan(kind: span.kind.displayKind, range: range),
                popoverText: popoverText(span)
            )
        }
        return CoverageDisplay(
            headline: Copy.Today.recorded(Formatting.duration(recordedMs)),
            missingText: missingMs > 0
                ? Copy.Today.missing(Formatting.duration(missingMs)) : nil,
            spans: spans
        )
    }

    private static func popoverText(_ span: AppDB.CoverageSpan) -> String? {
        let range = "\(clockLabel(span.startMs))–\(clockLabel(span.endMs))"
        switch span.kind {
        case .off: return nil
        case .recorded: return "recorded \(range)"
        case .quiet: return Copy.Popover.quietSpan(range)
        case .missing: return Copy.Popover.missingSpan(Formatting.duration(span.durationMs))
        case .paused: return Copy.Popover.pausedSpan(range)
        }
    }

    private static func clockLabel(_ ms: Int64) -> String {
        TimeFmt.time(Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    private static func recap(
        _ recap: DailyRecap?, rows: [ConversationListRow]
    ) -> RecapDisplay? {
        guard let recap, !recap.text.isEmpty else { return nil }
        let updated = Date(timeIntervalSince1970: Double(recap.updatedAtMs) / 1000)
        let titles = rows.compactMap(\.title).filter { !$0.isEmpty }
        let momentsFooter =
            titles.isEmpty
            ? ""
            : "\(titles.count) moment\(titles.count == 1 ? "" : "s") · "
                + titles.prefix(3).joined(separator: ", ")

        let bullets = recap.text
            .split(whereSeparator: { $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { RecapBullet(id: $0.offset + 1, text: $0.element, citations: []) }

        return RecapDisplay(
            updatedText: Copy.Today.updatedAt(TimeFmt.time(updated)),
            digest: recap.text,
            // `condensation(of:)` re-checks the stored fingerprint against THIS digest, so a
            // short form left behind by a regenerated digest is never rendered over it.
            condensed: RecapCondenser.condensation(of: recap),
            detail: RecapDetailDisplay(
                id: RecapIndex.documentId(dateKey: recap.dateKey),
                title: Copy.Today.recapTitle,
                // The model that WROTE this recap, by what it recorded. `AiModels.byId` falls
                // back to the default for anything it does not know, so every recap the phone
                // or Apple's cloud wrote — and every dated OpenAI id — read "GPT-5.6 Luna". An
                // old row with nothing recorded says nothing rather than guess from the setting.
                generatedLine: Self.generatedLine(
                    at: updated,
                    model: AiModels.displayName(
                        modelUsed: recap.model, providerId: recap.provider),
                    from: "from today"),
                bullets: bullets,
                momentsFooter: momentsFooter
            )
        )
    }

    /// "Generated 10:21 PM · On-device Apple model · from today" — the model omitted when the
    /// record does not say which one it was.
    nonisolated static func generatedLine(at date: Date, model: String?, from source: String)
        -> String
    {
        [ "Generated \(TimeFmt.time(date))", model, source ]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// How many follow-ups Today can show. Three: enough to be a reminder that the list has
    /// something on it, few enough that the card cannot become the list.
    static let followUpsShown = 3

    /// Maps store rows to the shared display model, resolving each distinct source
    /// conversation's title once so a row can say where it came from.
    static func followUpItems(
        _ rows: [FollowUp], composition: AppComposition
    ) async -> [FollowUpItem] {
        var titles: [String: String] = [:]
        for conversationId in Set(rows.compactMap(\.sourceConversationId)) {
            let detail = try? await composition.runtime.library.conversation(id: conversationId)
            if let title = detail?.row.title { titles[conversationId] = title }
        }
        return rows.map { row in
            FollowUpItem(
                id: row.id,
                text: row.text,
                done: row.done,
                dueAtMs: row.dueAtMs,
                priority: row.priority,
                quote: row.quote,
                why: row.why,
                origin: row.origin,
                createdAtMs: row.createdAtMs,
                completedAtMs: row.completedAtMs,
                archivedAtMs: row.archivedAtMs,
                snoozedUntilMs: row.snoozedUntilMs,
                sourceConversationId: row.sourceConversationId,
                sourceConversationTitle: row.sourceConversationId.flatMap { titles[$0] },
                sourceSegmentId: row.sourceSegmentId,
                sourceStartMs: row.sourceStartMs,
                sourceEndMs: row.sourceEndMs,
                model: row.model,
                modelName: AiModels.displayName(modelUsed: row.model))
        }
    }

    /// One Today row. `liveSnippet` is the rolling line for the conversation being recorded
    /// (Q6) — it belongs to the LIVE row and to no other, so a finished row never carries one.
    ///
    /// This used to pass `snippet: nil` unconditionally while `PreviewTodayData` supplied the
    /// line, so the calm rolling preview existed in every artboard and in no build: the live
    /// row on a real phone showed a title and a duration and nothing of what was being said.
    static func conversationRow(
        _ row: ConversationListRow, liveSnippet: String? = nil, liveStatusLine: String? = nil,
        moments: [Moment] = [], nowMs: Int64? = nil
    ) -> ConversationRowDisplay {
        let start = Date(timeIntervalSince1970: Double(row.startMs) / 1000)
        var meta =
            "\(TimeFmt.time(start)) · "
            + ConversationDuration.label(durationMs: row.durationMs, isLive: row.isLive)
        if row.isLive { meta += " so far" }
        return ConversationRowDisplay(
            id: row.id,
            title: row.title ?? (row.isLive ? "Recording now" : "Conversation"),
            meta: meta,
            snippet: row.isLive ? liveSnippet : nil,
            statusLine: row.isLive ? liveStatusLine : nil,
            isLive: row.isLive,
            moments: moments.filter {
                let end = row.isLive ? max(row.endMs, nowMs ?? row.endMs) + 1 : max(row.startMs + 1, row.endMs)
                return $0.wallMs >= row.startMs && $0.wallMs < end
            }
        )
    }

    /// The newest thing actually said, quoted for the Today row: the last transcript turn of
    /// the live conversation, trimmed to its final sentence. Nil while nothing has been
    /// recognised yet — an empty quote would be a decoration, not information.
    static func liveSnippet(_ live: LiveSnapshot) -> String? {
        guard live.isLive else { return nil }
        let texts = live.items.compactMap { item -> String? in
            guard case .turn(let turn) = item else { return nil }
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        guard let line = AppComposition.lastLine(of: texts, limit: 120) else { return nil }
        return "“…\(line)”"
    }

    /// The rolling live transcript, derived by the same `transcriptTimelineItems` the finished
    /// Conversation uses — so a turn keeps its wall-clock stamp, and the quiet/missing rows the
    /// watch already reported render inline while recording instead of only appearing at the
    /// end. Turn times are the segment's start plus the provider's offset; the tail is marked
    /// in-progress (dimmed, unstamped) because its text is still being revised.
    /// Names the engine actually producing the live text — a cloud preview must not claim to be
    /// on-device, and an on-device fallback must not claim a cloud provider.
    ///
    /// Matched by PREFIX because the realtime backends carry their own ids ("soniox-realtime",
    /// "openai-realtime"): before this, a working Soniox live socket labelled itself
    /// "soniox-realtime" in the UI, and the on-device recognizer labelled itself
    /// "speechanalyzer" — accurate, but not what either of them is called.
    private static func liveProvenance(_ preview: LiveTranscriptPreview?) -> String {
        guard let providerId = preview?.providerId, !providerId.isEmpty else {
            // No engine has claimed this text; say nothing rather than assert on-device.
            return Copy.Live.provenance(source: Copy.Live.unknownSource)
        }
        if providerId.hasPrefix("soniox") { return Copy.Live.provenance(source: "Soniox") }
        if providerId.hasPrefix("openai") { return Copy.Live.provenance(source: "OpenAI") }
        // Every local engine (the system recognizer, "cactus-local") is on-device.
        return isOnDeviceProvider(providerId)
            ? Copy.Live.provenance()
            : Copy.Live.provenance(source: providerId)
    }

    private static func isOnDeviceProvider(_ providerId: String) -> Bool {
        providerId.hasSuffix("-local") || providerId.hasPrefix("apple")
            || providerId == SpeechAnalyzerProvider.providerId
    }
}

// MARK: - TodayDataSource

extension LiveTodayDataSource: TodayDataSource {
    func todaySnapshot() -> TodaySnapshot { todaySnapshotValue }

    func todayUpdates() -> AsyncStream<TodaySnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            todayContinuations[id] = continuation
            updateMomentObservation()
            continuation.yield(todaySnapshotValue)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.todayContinuations[id] = nil
                    self?.updateMomentObservation()
                }
            }
        }
    }

    /// Q13: pausing ends the conversation on the watch and writes a pause-journal row, so the
    /// coverage strip can render the window as paused rather than missing.
    func requestPause() {
        setIntent(.paused, source: .statusCard)
    }

    func perform(_ action: StatusAction) {
        switch action {
        case .start:
            // The one place the watch prompt is armed: an explicit Start. The settings write
            // comes first so the card flips the moment the user taps, rather than waiting for
            // a watch that may not be in range.
            composition.settings.captureIntent = .active
            CaptureController.reloadWidgetSurfaces()
            Task { [composition] in
                await composition.runtime.startCapture()
                await self.refresh()
            }
        case .resume:
            setIntent(.active, source: .statusCard)
        case .stop:
            // `.off`, not `.paused`. This is the OFF position of the capture switch on Today,
            // and the Settings switch has always written `.off` — two surfaces writing two
            // different intents from what a person reads as one control is the confusion this
            // round is fixing. `.paused` now means exactly one thing: the deliberate, temporary
            // pause armed from the "Pause for…" menu. See `App/Components/CaptureToggle.swift`.
            setIntent(.off, source: .statusCard)
        case .findWatch:
            Task { [composition] in
                await composition.runtime.reconnect()
                await self.refresh()
            }
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        case .setUpTranscripts:
            // Through the app's own URL scheme, so a status-card tap and a pasted deep link
            // take exactly the same navigation path.
            UIApplication.shared.open(Route.settings(.transcription).url)
        case .openDiagnostics:
            // Diagnostics is where the failing step is named, with its retry countdown and its
            // raw error. The card itself never carries either.
            UIApplication.shared.open(Route.settings(.diagnostics).url)
        case .tryAgain, .troubleshoot, .setUpAgain:
            UIApplication.shared.open(Route.settings(.watch).url)
        case .installFirmware:
            // Today presents the install sheet itself and never routes this here; anything else
            // that does lands on the watch's own screen, which offers the same install.
            UIApplication.shared.open(Route.settings(.watch).url)
        }
    }

    func setFollowUpDone(id: String, done: Bool) {
        Task { [composition] in
            try? await composition.followUps.setDone(
                id: id, done, nowMs: composition.clock.nowMs)
            await self.refresh()
        }
    }

    private func setIntent(_ intent: CaptureIntent, source: PauseSource) {
        let composition = self.composition
        composition.settings.captureIntent = intent
        // The widget and the Control Center toggle read the App Group we have just written, and
        // nothing asks them to look again — so Today's Stop, the live screen's Stop and every
        // "Pause for…" left both surfaces showing the previous state until iOS next happened to
        // refresh them. `CaptureController` has done this since it was written; this is the same
        // call for the transport that does NOT go through it.
        CaptureController.reloadWidgetSurfaces()
        Task {
            await composition.runtime.setCaptureIntent(intent, source: source)
            await self.refresh()
        }
    }
}

// MARK: - CaptureControlling

extension LiveTodayDataSource: CaptureControlling {
    /// The Settings "Background audio" switch, on the same rails as everything else that changes
    /// capture. `applyExternalCaptureIntent` is the runtime's one entry point for "apply this
    /// intent, whole": `.active` goes through `startCapture()` (arm the on-watch prompt, set the
    /// receiver's intent, dial the link) and `.off` through `setCaptureIntent` (stop receiving,
    /// close any open pause interval). The caller has already written `AppSettings.captureIntent`
    /// — same order as Today's Start and the Control Center intent — so the row flips at once.
    func applyCaptureIntent(_ intent: CaptureIntent, source: PauseSource) {
        let composition = self.composition
        Task {
            await composition.runtime.applyExternalCaptureIntent(intent, source: source)
            await self.refresh()
        }
    }
}

// MARK: - LiveDataSource

extension LiveTodayDataSource: LiveDataSource {
    func liveSnapshot() -> LiveSnapshot { liveSnapshotValue }

    func liveUpdates() -> AsyncStream<LiveSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            liveContinuations[id] = continuation
            updateMomentObservation()
            continuation.yield(liveSnapshotValue)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.liveContinuations[id] = nil
                    self?.updateMomentObservation()
                }
            }
        }
    }

    /// Explicit stop from the live screen: capture goes off entirely, not just paused.
    func requestStop() {
        setIntent(.off, source: .liveScreen)
    }
}

// MARK: - Kit → display

extension WaveformBar {
    /// The audio taxonomy, mapped from the kit's live monitor.
    ///
    /// `transcribedThrough` is what transcription has heard of each segment, as stream sample
    /// ranges. The kit reports what the AUDIO is and leaves transcription to the display — but
    /// this mapping used to answer `.captured` unconditionally, so the transcribed colour was
    /// unreachable from live data and the row stayed lilac however well live transcription was
    /// doing. Every bar carries the highest sample index in its bucket, which is looked up in
    /// the live preview's `coverage`.
    init(kit bar: LiveAudio.WaveformBar, transcribedThrough: [String: SampleRanges]) {
        let state: WaveformBar.State
        switch bar.state {
        case .recorded:
            state = Self.isTranscribed(bar, transcribedThrough) ? .transcribed : .captured
        case .silence: state = .quiet
        // No audio, but a live link that chose not to send it: quiet, drawn fainter than quiet
        // we decoded, and never confused with the blank of a slot we know nothing about.
        case .suppressedSilence, .inferredSilence: state = .skipped
        case .preparing: state = .pending(confirmed: false)
        case .gap: state = .missing
        }
        self.init(amplitude: Double(bar.amplitude), state: state)
    }

    private static func isTranscribed(
        _ bar: LiveAudio.WaveformBar, _ transcribedThrough: [String: SampleRanges]
    ) -> Bool {
        guard let segmentId = bar.segmentId, let heard = transcribedThrough[segmentId],
            let sample = bar.maxSampleIndex
        else { return false }
        return heard.contains(sample)
    }
}

extension CoverageKind {
    var displayKind: CoverageSpan.Kind {
        switch self {
        case .recorded: return .recorded
        case .quiet: return .quiet
        case .missing: return .missing
        case .paused: return .paused
        case .off: return .off
        }
    }
}
