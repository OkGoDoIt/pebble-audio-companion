import CompanionRuntime
import Receiver
import StatusUI
import SwiftUI
import UserNotifications

/// Settings root (artboard 2.9) — fits one screen; everything else is a pushed screen (Q7).
/// Registers the `.settings(page)` navigation destinations for the settings stack, so deep
/// links (`companion://settings/...`) resolve here.
struct SettingsScreen: View {
    @Environment(AppSettings.self) private var settings

    private var sources: SettingsDataSources { SettingsDataSources.current }

    /// iOS-level notification permission, re-read whenever this screen appears (it can be
    /// revoked in iOS Settings while the app's own switch stays on).
    @State private var notificationsDenied = false

    /// Set when a chosen "remind me" pause could not be scheduled because iOS notifications are
    /// off. The pause still happened; only the reminder did not, and the row says which.
    @State private var pauseReminderUnavailable = false

    /// Where reminders are kept, for the Reminders row's value.
    @State private var reminderHome: ReminderHome = .app

    /// Set once there is more than one watch.
    private var watches: WatchesInUse? { WatchesSources.inUse }
    @State private var addsWatch = WatchesSources.opensAdding

    var body: some View {
        SettingsScroll {
            titleRow
            watchCard
            // With no watch at all, setup is where one is added.
            if let source = WatchesSources.current, !source.watches.isEmpty {
                AddWatchLink { addsWatch = true }
                    .sheet(isPresented: $addsWatch) { AddWatchSheet(source: source) }
            }
            groupCard
            SettingsFooter(text: PrivacyModel.rootFooter(PrivacyModel.inputs(settings)))
        }
        // The tab roots own their titles. A system large title would reserve a full 54 pt
        // navigation-bar row above it, and this root — unlike Today, which puts Ask there —
        // has nothing to put in that row, so it rendered as dead space above "Settings".
        // Library already draws its title inline for the same reason; this matches it and the
        // artboards' 54 pt top inset. `navigationTitle` stays: it is what the pushed settings
        // screens use as their back label (B15).
        .toolbar(.hidden, for: .navigationBar)
        .navigationTitle(Copy.Settings.Root.title)
        .navigationDestination(for: Route.self) { route in
            destination(for: route)
        }
        .task {
            for await preferences in ReminderHomeSources.current.preferenceUpdates() {
                if reminderHome != preferences.home { reminderHome = preferences.home }
            }
        }
    }

    private var titleRow: some View {
        Text(Copy.Settings.Root.title)
            .font(AppFont.tabTitle)
            .foregroundStyle(Tokens.label)
            .padding(.top, 2)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Watch card

    private var oneWatchRow: some View {
        NavigationLink(value: Route.settings(.watch)) {
            HStack(alignment: .top, spacing: 12) {
                WatchIconTile(side: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sources.watch.deviceName)
                        .font(AppFont.rowTitle)
                        .foregroundStyle(Tokens.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(watchStatusLine)
                        .font(AppFont.footnote)
                        .foregroundStyle(watchStatusColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Tokens.chevron)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var watchCard: some View {
        ListCard {
            if let watches, let source = WatchesSources.current {
                WatchSettingsRows(watches: watches, source: source, capture: captureStatus)
            } else {
                oneWatchRow
            }

            // The capture switch — the SAME control Today's status card draws, from the same
            // `CaptureController` policy, so the two surfaces cannot answer "is recording on?"
            // differently. It used to be a bare `Toggle` labelled "Background audio", which is
            // what made this read as a separate mode rather than as the app's on/off switch.
            CaptureToggle(
                controller: captureController, layout: .row,
                title: watches == nil ? Copy.Capture.title : Copy.Watches.recordTitle,
                showsLine: watches == nil
            ) {
                pauseReminderUnavailable = true
            }

            // The visible door to the opt-in timed pause. The same options live behind a
            // long-press on the switch above (where Focus keeps its), but a long-press nobody
            // discovers is the same as no affordance at all, so exactly one surface shows them
            // — here, one row, and only while there is something to pause.
            if captureStatus.canPause {
                Menu {
                    CapturePauseMenuItems(controller: captureController) {
                        pauseReminderUnavailable = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(Copy.Capture.pauseMenu)
                            .font(AppFont.callout)
                            .foregroundStyle(Tokens.tint)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityHint(Copy.Capture.pauseMenuHint)
            }

            // Only while it is still true: the reminder failed, so `capturePause` was reset and
            // the pause is a plain one. Any later state — a pause that DID arm a timer, a
            // resume, a switch off — makes the sentence stale, and it disappears on its own
            // rather than needing something to remember to clear it.
            if pauseReminderUnavailable, captureStatus.isPaused,
                !captureStatus.schedule.isArmed
            {
                Text(Copy.Capture.reminderUnavailable)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Two-line toggle row, same shape as Storage's auto-export row.
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Copy.Settings.Root.lossAlerts)
                        .font(AppFont.callout)
                        .foregroundStyle(Tokens.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(lossAlertsSubline)
                        .font(AppFont.footnote)
                        .foregroundStyle(notificationsDenied ? Tokens.attention : Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 10)
                Toggle(Copy.Settings.Root.lossAlerts, isOn: lossAlertsBinding)
                    .labelsHidden()
                    .tint(Tokens.good)
            }

            // The recap-ready notification: the same row shape, and the same rule — turning it
            // on is what asks iOS for permission (`RecapReadyNotifier`).
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Copy.RecapNotification.settingTitle)
                        .font(AppFont.callout)
                        .foregroundStyle(Tokens.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(
                        settings.recapNotificationsEnabled && notificationsDenied
                            ? Copy.Settings.Root.lossAlertsDenied
                            : Copy.RecapNotification.settingSub
                    )
                    .font(AppFont.footnote)
                    .foregroundStyle(
                        settings.recapNotificationsEnabled && notificationsDenied
                            ? Tokens.attention : Tokens.meta)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 10)
                Toggle(
                    Copy.RecapNotification.settingTitle,
                    isOn: Binding(
                        get: { settings.recapNotificationsEnabled },
                        set: { enabled in
                            settings.recapNotificationsEnabled = enabled
                            guard enabled else { return }
                            Task {
                                _ = await UserNotificationLossNotifier()
                                    .requestAuthorizationIfNeeded()
                                await refreshNotificationPermission()
                            }
                        })
                )
                .labelsHidden()
                .tint(Tokens.good)
            }
        }
        .task { await refreshNotificationPermission() }
    }

    /// Turning it ON is the moment to ask iOS — asking during a gap, months later, is an
    /// ambush. A denial is shown on the row instead of leaving a switch that does nothing.
    private var lossAlertsBinding: Binding<Bool> {
        Binding(
            get: { settings.lossAlertsEnabled },
            set: { enabled in
                settings.lossAlertsEnabled = enabled
                guard enabled else { return }
                Task {
                    _ = await UserNotificationLossNotifier().requestAuthorizationIfNeeded()
                    await refreshNotificationPermission()
                }
            }
        )
    }

    private var lossAlertsSubline: String {
        settings.lossAlertsEnabled && notificationsDenied
            ? Copy.Settings.Root.lossAlertsDenied
            : Copy.Settings.Root.lossAlertsSub
    }

    private func refreshNotificationPermission() async {
        let status = await UNUserNotificationCenter.current().notificationSettings()
            .authorizationStatus
        notificationsDenied = status == .denied
    }

    /// Settings' half of the shared capture control.
    ///
    /// The policy — what on/off/pause each mean, what they write, what they clear — lives in
    /// `CaptureController`; this only supplies the transport. `applyCaptureIntent` is the
    /// runtime follow-through every capture surface makes (`ae5758a`, `d4ec3a5`): the write
    /// alone is a preference, and a switch that wrote one used to lie in both directions — ON
    /// left the watch uncontacted while every surface said "Recording", OFF left the receiver
    /// running on someone who had just switched recording off.
    private var captureController: CaptureController {
        CaptureController(settings: settings) { intent in
            sources.capture.applyCaptureIntent(intent, source: .settingsSwitch)
        }
    }

    private var captureStatus: CaptureStatus { CaptureStatus(settings) }

    /// The watch card's own line. Sourced from the same `CaptureStatus` as the switch below it,
    /// so the two rows on this one screen can never disagree about whether the watch is
    /// capturing — and so a timed pause names its end here too rather than only on Today.
    private var watchStatusLine: String {
        switch settings.captureIntent {
        case .active: return Copy.Settings.Root.recordingConnected
        case .paused: return captureStatus.line
        case .off: return Copy.Status.notRecording
        }
    }

    private var watchStatusColor: Color { captureStatus.color }

    // MARK: Groups

    private var groupCard: some View {
        ListCard {
            SettingsNavRow(
                title: Copy.Settings.Root.transcriptionAI,
                value: accountIssue.map(Copy.CloudAccount.settingsValue) ?? transcriptionPreview,
                valueColor: accountIssue == nil ? Tokens.meta : Tokens.attention,
                route: .settings(.transcription)
            )
            SettingsNavRow(title: Copy.Voices.title, route: .settings(.voices))
            MuseSettingsRow()
            AssistantsSettingsRow()
            SettingsNavRow(
                title: Copy.Reminders.title,
                value: reminderHome == .apple
                    ? Copy.Reminders.appleReminders : Copy.Reminders.pebbleAudio,
                route: .settings(.reminders)
            )
            if watches != nil {
                QuietTimeSettingsRow()
                PluginSettingsRow()
            }
            SettingsNavRow(
                title: Copy.Settings.Root.storage,
                value: storagePreview,
                route: .settings(.storage)
            )
            SettingsNavRow(
                title: Copy.Settings.Root.privacy,
                value: privacyPreview,
                route: .settings(.privacy)
            )
            SettingsNavRow(title: Copy.Settings.Root.aboutYou, route: .settings(.aboutyou))
            // Watch firmware lives on the Watch screen, as its Firmware row.
            SettingsNavRow(title: Copy.Settings.Root.diagnostics, route: .settings(.diagnostics))
        }
    }

    /// A refused account takes the row's value: which service is named there matters less than
    /// that it has stopped.
    private var accountIssue: CloudAccountIssue? { CloudAccountAlerts.shared.issues.first }

    /// e.g. "Soniox · GPT-5.6", or just "Local only" when neither half uses a service.
    ///
    /// Each half names the engine that half actually uses. The AI half used to print the cloud
    /// model unconditionally, so a fully-local phone read "Local only · GPT-5.6" — a service
    /// named on a screen whose whole promise is that no service is involved.
    private var transcriptionPreview: String {
        let transcription = settings.transcriptionMode == .localOnly
            ? Copy.Settings.TranscriptionAI.localOnly
            : settings.cloudTranscriptionProvider.displayName
        guard settings.aiMode != .localOnly else {
            return settings.transcriptionMode == .localOnly
                ? Copy.Settings.TranscriptionAI.localOnly
                : "\(transcription) · \(Copy.Settings.TranscriptionAI.localOnly)"
        }
        return "\(transcription) · \(sources.aiModelShortName(for: settings.aiModel))"
    }

    /// e.g. "2.1 GB · 383 recordings", and what is in iCloud once anything is.
    private var storagePreview: String {
        Copy.Settings.Root.storagePreview(
            size: sources.storage.recordingsSize,
            recordings: sources.storage.recordingCount,
            inCloud: sources.storage.overview.map { $0.audioInCloudBytes > 0 ? Formatting.storageSize($0.audioInCloudBytes) : nil } ?? nil)
    }

    /// Where data goes, in a few words — the same derivation the Privacy screen tells at length.
    private var privacyPreview: String {
        PrivacyModel.rowValue(PrivacyModel.inputs(settings), nowMs: Int64(Date().timeIntervalSince1970 * 1000))
    }

    // MARK: Destinations

    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .settings(.watch):
            if let watches, let source = WatchesSources.current {
                WatchPageScreen(id: WatchesSources.pageOpened(watches), source: source)
            } else {
                SettingsWatchScreen()
            }
        case .settings(.transcription): SettingsTranscriptionScreen()
        case .settings(.storage): SettingsStorageScreen()
        case .settings(.privacy): SettingsPrivacyScreen()
        case .settings(.aboutyou): SettingsAboutYouScreen()
        case .settings(.diagnostics): SettingsDiagnosticsScreen()
        case .settings(.reminders): SettingsRemindersScreen()
        case .settings(.server): SettingsServerScreen()
        case .settings(.voices): VoiceSettingsScreen()
        default: EmptyView()  // non-settings routes never land on the settings stack
        }
    }
}

/// The tinted watch icon tile (36pt on the root card, 44pt on the Watch screen).
struct WatchIconTile: View {
    let side: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: side / 4)
            .fill(Tokens.tintFill12)
            .frame(width: side, height: side)
            .overlay(
                Image(systemName: "applewatch")
                    .font(.system(size: side * 0.55, weight: .regular))
                    .foregroundStyle(Tokens.tint)
            )
            .accessibilityHidden(true)
    }
}

#Preview("Settings root") {
    NavigationStack {
        SettingsScreen()
    }
    .environment(AppSettings())
    .tint(Tokens.tint)
}
