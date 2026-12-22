import SwiftUI

/// Settings · Diagnostics (artboard 2.14): live counters, recent segments in plain language
/// (never key=value dumps), Support Report + Detailed Logs (the raw lines live only behind
/// the push). DEBUG builds add a Design section (token/component galleries) and the
/// onboarding reset used by the M7 walkthrough.
struct SettingsDiagnosticsScreen: View {
    @Environment(AppSettings.self) private var settings

    private var diagnostics: DiagnosticsSource { SettingsDataSources.current.diagnostics }

    var body: some View {
        SettingsScroll { sections }
            .navigationTitle(Copy.Settings.Diagnostics.title)
            // The source only works while it is being looked at; see `DiagnosticsSource.setVisible`.
            .onAppear { diagnostics.setVisible(true) }
            .onDisappear { diagnostics.setVisible(false) }
    }

    /// The screen's cards, apart from the scroll view, so a test can render them whole.
    @ViewBuilder var sections: some View {
            ListCard {
                // First, because every row below it is read in its light: a report from a build
                // that is two deploys old answers a different question than the reader thinks.
                SettingsRow(
                    title: Copy.Settings.Diagnostics.build,
                    value: diagnostics.buildInfo,
                    showsChevron: false
                )
                if let alert = diagnostics.powerAlert {
                    DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.powerAlert, notice: alert)
                }
                SettingsRow(
                    title: Copy.Settings.Diagnostics.receiver,
                    value: diagnostics.receiverStatus,
                    showsChevron: false
                )
                if let residency = diagnostics.residency {
                    DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.residency, notice: residency)
                }
                SettingsRow(
                    title: Copy.Settings.Diagnostics.watchReports,
                    value: diagnostics.watchReports,
                    showsChevron: false
                )
                if let restart = diagnostics.watchRestart {
                    DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.watchRestart, notice: restart)
                }
                // The watch's own count of audio it could not hand over. Absent until a watch
                // has actually been read — and when the watch's firmware is older than the
                // counter it says "not reported by this watch", which is NOT "never": the
                // field is zero on that firmware, and reading it as a count would answer the
                // "was it the link or was it us?" question confidently and wrongly.
                if diagnostics.watchSend != .unknown {
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.watchCouldNotSend,
                        value: Copy.Settings.Diagnostics.watchCouldNotSendValue(
                            diagnostics.watchSend.count
                        ),
                        showsChevron: false
                    )
                }
                // Present only when it is non-zero, and then the link was out of step: the watch
                // sent audio while this app held no recording to put it in. Not loss in itself —
                // the watch kept that audio and resent it — but nothing else on this screen can
                // say it: the queue counts work we accepted, and the watch's own counter only
                // knows about audio it could not hand over at all.
                if diagnostics.orphanedFrames > 0 {
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.audioWithNowhereToGo,
                        value: Copy.Settings.Diagnostics.audioWithNowhereToGoValue(
                            diagnostics.orphanedFrames
                        ),
                        showsChevron: false
                    )
                }
                SettingsRow(
                    title: Copy.Settings.Diagnostics.transcriptionQueue,
                    value: Copy.Settings.Diagnostics.queueValue(
                        waiting: diagnostics.queueWaiting,
                        failed: diagnostics.queueFailed,
                        heldInBackground: diagnostics.transcriptionHeldInBackground,
                        parked: diagnostics.queueParked
                    ),
                    showsChevron: false
                )
                if let account = diagnostics.cloudAccount {
                    DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.cloudAccount, notice: account)
                }
                SettingsRow(
                    title: Copy.Settings.Diagnostics.aiEnrichment,
                    value: Copy.Settings.Diagnostics.enrichmentValue(
                        waiting: diagnostics.enrichmentWaiting,
                        running: diagnostics.enrichmentRunning
                    ),
                    showsChevron: false
                )
                DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.voices, notice: diagnostics.voices)
                if let archive = diagnostics.archive {
                    DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.archive, notice: archive)
                }
                // Whether the loop that does all of the above is turning at all. Everything
                // else on this card is a count of work; this is the one row that says whether
                // anything is picking that work up.
                SettingsRow(
                    title: Copy.Settings.Diagnostics.pipeline,
                    value: diagnostics.pipeline.summary,
                    showsChevron: false
                )
                // Last, because it is the answer to "why is nothing above moving?" on the days
                // the answer is the phone: hot, in Low Power Mode, or off the charger.
                DiagnosticNoticeRow(title: Copy.Settings.Diagnostics.phone, notice: diagnostics.phone)
            }

            // What the app's files add up to, bucketed — because the one number iOS shows for
            // the app is not the audio, and on 2026-10-12 the difference was 9 GB of model
            // cache and compiler leftovers on a phone that was 97% full. The two faults
            // (a refused write, the pause floor) lead the card when present; the sizes are
            // always there once measured, and the card is absent until then rather than
            // showing zeros.
            if let storage = diagnostics.storage {
                SettingsSectionHeader(title: Copy.Settings.Diagnostics.storageSection)
                ListCard {
                    if let fault = storage.writeFailure {
                        StorageFaultRow(fault: fault)
                    }
                    if let paused = storage.pausedLine {
                        SettingsRow(
                            title: Copy.Settings.Diagnostics.storagePaused, value: paused,
                            valueColor: Tokens.label, showsChevron: false)
                    } else if let low = storage.lowLine {
                        SettingsRow(
                            title: Copy.Settings.Diagnostics.storageLow, value: low,
                            showsChevron: false)
                    }
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.storageRecordings,
                        value: storage.recordings, showsChevron: false)
                    if let inCloud = storage.inCloud {
                        SettingsRow(
                            title: Copy.Settings.Diagnostics.storageInCloud, value: inCloud,
                            showsChevron: false)
                    }
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.storageTextAndIndex,
                        value: storage.textAndIndex, showsChevron: false)
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.storageModel, value: storage.model,
                        showsChevron: false)
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.storageTemporary,
                        value: storage.temporary, showsChevron: false)
                    SettingsRow(
                        title: Copy.Settings.Diagnostics.storageFree, value: storage.free,
                        showsChevron: false)
                }
            }

            // Absent while nothing is failing — like the watch-link and failed-transcription
            // sections, this appears because there is something to say.
            if !diagnostics.pipeline.failing.isEmpty {
                SettingsSectionHeader(title: Copy.Settings.Diagnostics.pipelineFailures)
                ListCard {
                    ForEach(diagnostics.pipeline.failing) { stage in
                        PipelineStageRow(stage: stage)
                    }
                }
            }

            // "Receiver: Connecting" above is true and useless when the watch has de-authorized
            // this phone: the reconnect loop really is connecting, forever. The watch says
            // precisely why it refused — this is where that reaches a person. Absent when there
            // is nothing wrong, rather than a reassuring "link OK" nobody asked for.
            if let link = diagnostics.watchLink {
                ListCard {
                    WatchLinkRow(fault: link)
                }
            }

            // "6 failed" above is a count without a cause, which is the one thing a person
            // reading Diagnostics is actually trying to find out. The reason has always been
            // persisted (`transcription_tasks.lastError`); these rows are where it surfaces.
            // The stored string is never shown — it is classified into the app's own vocabulary
            // first, because the cloud paths splice the provider's response body into it (B20).
            if !diagnostics.failedItems.isEmpty {
                SettingsSectionHeader(title: Copy.Settings.Diagnostics.failures)
                ListCard {
                    ForEach(diagnostics.failedItems) { item in
                        FailedTranscriptionRow(item: item)
                    }
                }
            }

            // Before the first recording there are no segments; a header over an empty card
            // reads like something failed to load.
            if !diagnostics.recentSegments.isEmpty {
                SettingsSectionHeader(title: Copy.Settings.Diagnostics.recentSegments)
                ListCard {
                    ForEach(diagnostics.recentSegments) { segment in
                        SettingsRow(
                            title: segment.title,
                            value: segment.detail,
                            showsChevron: false
                        )
                    }
                }
            }

            // What Ask kept and what it left out, the last few times a question was too large
            // to read in full — and whether the meaning search added anything the keyword
            // search missed. It is a claim about the product ("meaning can only add"), so it
            // is shown with its evidence rather than asserted. DEBUG builds can replay every
            // recent question through both searches to judge recall on real recordings.
            SettingsSectionHeader(title: Copy.Settings.Diagnostics.AskRecall.header)
            ListCard {
                AskRecallRecordsRows(
                    records: diagnostics.askRecallRecords,
                    semanticAvailable: diagnostics.askRecallSemanticAvailable
                )
                #if DEBUG
                AskRecallReplayRows(state: diagnostics.askRecallReplay) {
                    await diagnostics.replayAskRecall()
                }
                AskRecallProbeRow()
                #endif
            }
            SettingsFooter(text: Copy.Settings.Diagnostics.AskRecall.footer)

            ListCard {
                ShareLink(item: diagnostics.supportReportText) {
                    HStack {
                        Text(Copy.Settings.Diagnostics.supportReport)
                            .font(AppFont.callout)
                            .foregroundStyle(Tokens.tint)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // The support report is a snapshot of NOW; this is the history. Sharing it as a
                // file rather than text is deliberate: it spans days and runs to megabytes, which
                // is precisely why it is worth having and exactly what a share sheet cannot carry
                // as a string.
                if let log = AppRuntimeLog.shared.flightRecorder?.exportFile() {
                    ShareLink(item: log) {
                        HStack {
                            Text(Copy.Settings.Diagnostics.shareLogFile)
                                .font(AppFont.callout)
                                .foregroundStyle(Tokens.tint)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                // Navigation, not an action: label colour + chevron, like every other pushed
                // row in Settings. Tint text is reserved for things that DO something.
                SettingsPushRow(title: Copy.Settings.Diagnostics.detailedLogs) {
                    DetailedLogsScreen()
                }
            }

            SettingsFooter(text: Copy.Settings.Diagnostics.footer)

            // The recovery path for a stale or half-written index: Search and Spotlight are
            // derived from the database, so this can always put them right. It lives next to
            // the support report because that is where someone goes when something is wrong,
            // and it says plainly what it does NOT touch — near "Delete All Data", a button
            // called "Rebuild" needs to.
            ListCard {
                SettingsPushRow(title: Copy.Muse.levelCheckRow) { MuseLevelCheckScreen() }
                if DualMicTestController.shared.isAvailable {
                    SettingsPushRow(title: Copy.MicTest.title) { DualMicTestScreen() }
                }
            }

            ListCard {
                RebuildIndexRow(state: diagnostics.indexRebuild) {
                    await diagnostics.rebuildSearchIndex()
                }
            }
            SettingsFooter(text: Copy.Settings.Diagnostics.rebuildIndexFooter)

            // Re-runs the setup flow. It used to be `#if DEBUG`, which put it in exactly the
            // build nobody tests onboarding in: the flow is about pairing a real watch, and a
            // real watch means a release install. It sits beside Rebuild Index because both are
            // "do the thing again", and like that one it states what it does not touch.
            ListCard {
                TintActionRow(title: Copy.Settings.Diagnostics.redoOnboarding) {
                    OnboardingRerun.reopen(settings)
                }
            }
            SettingsFooter(text: Copy.Settings.Diagnostics.redoOnboardingFooter)

            #if DEBUG
            designSection
            #endif
    }

    #if DEBUG
    /// Debug-only design references.
    @ViewBuilder
    private var designSection: some View {
        SettingsSectionHeader(title: "Design")
        ListCard {
            SettingsPushRow(title: "Token gallery") { TokenGallery() }
            SettingsPushRow(title: "Component gallery") { ComponentGallery() }
        }
    }
    #endif
}

// MARK: - Redo onboarding

/// "Redo onboarding" — re-running the FLOW, which is not the same thing as undoing the setup.
///
/// The distinction is the whole point, so it is a named operation with a test suite rather than
/// a closure in a row, and this comment is the list the test pins.
///
/// **What onboarding itself writes**, and therefore the only things resetting it could
/// legitimately touch:
/// - `onboardingComplete` — the flag the full-screen gate in `PebbleAudioApp` reads, and the
///   only gate there is. Reset.
/// - `transcriptionMode`, `aiMode`, `transcriptsConfigured` — step 3. NOT reset: the flow now
///   seeds itself from them (`OnboardingViewModel.seed(from:)`), so it opens on the answer the
///   person already gave, and clearing them first would both lose that answer and drop Today
///   into "Transcripts are off" for as long as the re-run lasted.
/// - Provider keys — the key screen. NOT reset; they are in the Keychain and the screen shows
///   them masked, so a re-run can skip past it exactly as a first run can.
/// - `captureIntent` — set by the explicit "Connect Watch" tap in step 1, and provisional until
///   the flow completes: `AppSettings.onboardingCaptureRestore` puts it back if the person backs
///   out on step 2 OR walks away later (the marker is durable, so an abandoned run is undone at
///   the next launch). NOT reset by this button: capture is opt-in, and switching it off to
///   re-show a screen would stop a live recording.
///
/// **What it deliberately does NOT do**, i.e. everything `SettingsWatchScreen.forgetWatch()`
/// does: drop the binding (`WatchStatusSource.forget()` → `ReceiverService
/// .revokeReceiverLocally()`, which stops the session, disconnects the link and clears the
/// resume store), force `captureIntent` to `.off`, and pop the Settings stack. Those belong to
/// "Forget This Watch". This is "show me the flow again", and the binding surviving is what
/// makes step 2 pass straight through — a re-run does not cost you a fresh consent tap on the
/// watch, and someone who WANTS to see that prompt runs Forget Receiver on the watch itself.
///
/// Recordings, transcripts, notes and follow-ups live in the database and are not mentioned by
/// any of the above — no path from this button reaches them.
enum OnboardingRerun {
    /// Reopens the onboarding gate. One write; the flow does the rest.
    @MainActor
    static func reopen(_ settings: AppSettings) {
        settings.onboardingComplete = false
    }
}

/// One failed recording: when it was made, then the reason in full underneath.
///
/// A `SettingsRow` would truncate the reason to one trailing line, and the reason is the whole
/// point of the row — so this stacks instead, in the same shape the local-model rows use.
private struct FailedTranscriptionRow: View {
    let item: DiagnosticFailure

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text(item.title)
                    .font(AppFont.callout)
                    .foregroundStyle(Tokens.label)
                Spacer(minLength: 10)
                Text(item.attemptsLine)
                    .font(AppFont.subBody)
                    .foregroundStyle(Tokens.meta)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text(item.reason)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.secondaryBody)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A row whose value sometimes needs a sentence: a plain row until there is one, then the
/// sentence beneath it in full, where a trailing value would have truncated it.
private struct DiagnosticNoticeRow: View {
    let title: String
    let notice: DiagnosticNotice

    var body: some View {
        if let detail = notice.detail {
            // The row itself is a `SettingsRow`, so it stacks at accessibility sizes like the
            // rows around it instead of truncating both halves.
            VStack(alignment: .leading, spacing: 3) {
                SettingsRow(title: title, value: notice.value, showsChevron: false)
                Text(detail)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.secondaryBody)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        } else {
            SettingsRow(title: title, value: notice.value, showsChevron: false)
        }
    }
}

/// A write the store refused: what happened, then what it means for the audio (nothing was
/// marked as saved, so none of it is lost). Same two-line shape as the failed-transcription row.
private struct StorageFaultRow: View {
    let fault: DiagnosticStorage.Fault

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(fault.title)
                .font(AppFont.callout)
                .foregroundStyle(Tokens.label)
            Text(fault.detail)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.secondaryBody)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// One step of the processing pass that keeps throwing: what it does, how long it has been
/// failing and when it will be tried again, then the error itself.
///
/// The error text is NOT classified the way a transcription failure is — there is no fixed
/// vocabulary for "the grouping threw", and inventing a reassuring sentence for an unknown
/// fault would be worse than showing the fault. It is diagnostics-only, exactly like the
/// detailed log two rows below it, and it is the line that tells whoever reads this screen
/// what to actually go and fix.
private struct PipelineStageRow: View {
    let stage: DiagnosticStage

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text(stage.title)
                    .font(AppFont.callout)
                    .foregroundStyle(Tokens.label)
                Spacer(minLength: 10)
                Text(stage.detail)
                    .font(AppFont.subBody)
                    .foregroundStyle(Tokens.meta)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if let reason = stage.reason {
                Text(reason)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.secondaryBody)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Why the watch is turning this phone away: the verdict on the right, the sentence beneath.
///
/// Built like `FailedTranscriptionRow` for the same reason — the reason IS the row, and a
/// trailing value would truncate it. The raw code the watch sent never appears here; it goes to
/// the support report and Detailed Logs (B20).
private struct WatchLinkRow: View {
    let fault: DiagnosticLinkFault

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text(WatchLinkCopy.rowTitle)
                    .font(AppFont.callout)
                    .foregroundStyle(Tokens.label)
                Spacer(minLength: 10)
                Text(fault.short)
                    .font(AppFont.subBody)
                    .foregroundStyle(Tokens.meta)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text(fault.reason)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.secondaryBody)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The newest recall experiments: the question, when, and the outcome line beneath. Empty is
/// a sentence, not a zero — most libraries are read whole and never produce a record.
///
/// The newest few are inline; the rest of the ledger sits behind a push, so a screen that is
/// read on the day something is wrong is not twenty rows of numbers.
private struct AskRecallRecordsRows: View {
    let records: [AskRecallCheckRow]
    let semanticAvailable: Bool

    /// Rows shown inline before the push to the full ledger.
    static let inlineCount = 5

    var body: some View {
        if records.isEmpty {
            SettingsRow(
                title: Copy.Settings.Diagnostics.AskRecall.row,
                value: semanticAvailable
                    ? Copy.Settings.Diagnostics.AskRecall.noRecords
                    : Copy.Settings.Diagnostics.AskRecall.semanticUnavailable,
                showsChevron: false
            )
        } else {
            ForEach(records.prefix(Self.inlineCount)) { record in
                AskRecallRecordRow(record: record)
            }
            if records.count > Self.inlineCount {
                SettingsPushRow(
                    title: Copy.Settings.Diagnostics.AskRecall.row,
                    value: "\(records.count)"
                ) {
                    AskRecallLedgerScreen(records: records)
                }
            }
        }
    }
}

/// One recorded question: the question and when it was asked, then the outcome in full. The
/// same stacked shape as a failed transcription — the detail is the point of the row and a
/// trailing value would truncate it.
private struct AskRecallRecordRow: View {
    let record: AskRecallCheckRow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(record.question)
                    .font(AppFont.callout)
                    .foregroundStyle(Tokens.label)
                    .lineLimit(2)
                Spacer(minLength: 10)
                Text(record.when)
                    .font(AppFont.subBody)
                    .foregroundStyle(Tokens.meta)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(record.detail)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.secondaryBody)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The whole ledger, newest first.
private struct AskRecallLedgerScreen: View {
    let records: [AskRecallCheckRow]

    var body: some View {
        SettingsScroll {
            ListCard {
                ForEach(records) { record in
                    AskRecallRecordRow(record: record)
                }
            }
            SettingsFooter(text: Copy.Settings.Diagnostics.AskRecall.footer)
        }
        .navigationTitle(Copy.Settings.Diagnostics.AskRecall.row)
        .navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
/// "Replay recent questions": tinted because it does something, disabled while it runs, and
/// the per-question results stay on screen underneath so they can be read against the library.
private struct AskRecallReplayRows: View {
    let state: AskRecallReplayState
    let run: () async -> Void

    var body: some View {
        TintActionRow(
            title: state == .running
                ? Copy.Settings.Diagnostics.AskRecall.replayBusy
                : Copy.Settings.Diagnostics.AskRecall.replay,
            subtitle: Copy.Settings.Diagnostics.AskRecall.replaySubtitle,
            action: { Task { await run() } }
        ) {
            if state == .running { ProgressView().controlSize(.small) }
        }
        .disabled(state == .running)

        switch state {
        case .idle, .running:
            EmptyView()
        case .failed:
            Text(Copy.Settings.Diagnostics.AskRecall.replayFailed)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.secondaryBody)
        case .done(let rows):
            if rows.isEmpty {
                Text(Copy.Settings.Diagnostics.AskRecall.replayNothing)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.secondaryBody)
            }
            ForEach(rows) { row in
                AskRecallReplayResultRow(row: row)
            }
        }
    }
}

/// "Check meaning search": does the OS rank this app's donations by meaning on THIS device?
/// Donates two probe conversations, asks a paraphrase, removes them, and says which it was.
/// The verdict stays on the row; the same line goes to the detailed log.
private struct AskRecallProbeRow: View {
    @State private var running = false
    @State private var verdict: AskRecallSemanticProbe.Verdict?

    var body: some View {
        TintActionRow(
            title: running
                ? Copy.Settings.Diagnostics.AskRecall.probeBusy
                : Copy.Settings.Diagnostics.AskRecall.probe,
            subtitle: verdict?.line ?? Copy.Settings.Diagnostics.AskRecall.probeSubtitle,
            action: {
                guard !running else { return }
                running = true
                Task {
                    verdict = await AskRecallSemanticProbe.run()
                    running = false
                }
            }
        ) {
            if running { ProgressView().controlSize(.small) }
        }
        .disabled(running)
    }
}

private struct AskRecallReplayResultRow: View {
    let row: AskRecallReplayRow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.question)
                .font(AppFont.callout)
                .foregroundStyle(Tokens.label)
                .lineLimit(2)
            Text(
                Copy.Settings.Diagnostics.AskRecall.replayDetail(
                    keyword: row.keyword, semantic: row.semantic, both: row.both,
                    semanticRan: row.semanticRan)
            )
            .font(AppFont.footnote)
            .foregroundStyle(Tokens.secondaryBody)
            if !row.semanticOnlyTitles.isEmpty {
                Text(
                    Copy.Settings.Diagnostics.AskRecall.onlyMeaningFound + " "
                        + row.semanticOnlyTitles.joined(separator: " · ")
                )
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.meta)
                .fixedSize(horizontal: false, vertical: true)
            }
            if !row.keywordOnlyTitles.isEmpty {
                Text(
                    Copy.Settings.Diagnostics.AskRecall.onlyKeywordFound + " "
                        + row.keywordOnlyTitles.joined(separator: " · ")
                )
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.meta)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
#endif

/// Rebuild Search Index. Tinted because it DOES something, disabled while it runs, and it keeps
/// the result on screen afterwards — a repair that finishes invisibly leaves the person who ran
/// it no better off than before they tapped it.
private struct RebuildIndexRow: View {
    let state: IndexRebuildState
    let run: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                Task { await run() }
            } label: {
                HStack(spacing: 10) {
                    Text(
                        state == .running
                            ? Copy.Settings.Diagnostics.rebuildIndexBusy
                            : Copy.Settings.Diagnostics.rebuildIndex
                    )
                    .font(AppFont.callout)
                    .foregroundStyle(state == .running ? Tokens.meta : Tokens.tint)
                    Spacer(minLength: 0)
                    if state == .running { ProgressView().controlSize(.small) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(state == .running)

            if let result {
                Text(result)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.secondaryBody)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var result: String? {
        switch state {
        case .done(let line): return line
        case .failed: return Copy.Settings.Diagnostics.rebuildIndexFailed
        case .idle, .running: return nil
        }
    }
}

/// The raw technical view — the one place protocol vocabulary is allowed. Counters and gap
/// metadata only; never audio or transcript text.
private struct DetailedLogsScreen: View {
    private var diagnostics: DiagnosticsSource { SettingsDataSources.current.diagnostics }

    var body: some View {
        // Lines WRAP rather than scrolling sideways: the two-axis scroll view centred short
        // content in the middle of the screen and clipped every long line at the right edge,
        // so the one place with the real detail was the one place you could not read it.
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if diagnostics.detailedLogLines.isEmpty {
                    Text(Copy.Settings.Diagnostics.noLogs)
                        .font(AppFont.callout)
                        .foregroundStyle(Tokens.meta)
                }
                ForEach(Array(diagnostics.detailedLogLines.enumerated()), id: \.offset) {
                    _, line in
                    Text(line)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Tokens.secondaryBody)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Tokens.screenMargin)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Tokens.ground)
        .navigationTitle(Copy.Settings.Diagnostics.detailedLogs)
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview("Diagnostics") {
    NavigationStack {
        SettingsDiagnosticsScreen()
    }
    .environment(AppSettings())
    .tint(Tokens.tint)
}
