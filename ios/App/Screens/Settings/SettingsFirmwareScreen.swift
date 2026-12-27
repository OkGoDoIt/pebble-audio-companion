import Firmware
import SwiftUI

/// Settings → Watch → **Firmware** (pushed).
///
/// ## What this screen is for
///
/// The watch runs firmware that is built and published by hand, and it keeps moving as upstream
/// PebbleOS does. Without this screen, getting a new build onto a watch means a laptop, a cable
/// and a toolchain. With it, the whole job is: see that there is a new build, read what changed,
/// and hand the file to the app that can flash it. The Watch screen's Update Watch row is the
/// one-tap version of the same thing, sharing this screen's model.
///
/// ## What it can and cannot know
///
/// - **Which watch it is, once the watch has said.** A build fits one exact kind of watch. One
///   that has not said (older or official firmware) is asked about, never guessed at.
/// - **What is installed, once the watch has connected.** The watch states its exact build in
///   its Device Information Service. Before that has been read the screen *offers* rather than
///   *recommends*, and when this app has handed a build over before, that is shown, labelled as
///   what it is.
/// - **Not what happened after the hand-off.** iOS reports which app was chosen and nothing
///   else. So the screen says "sent", never "installed", until the watch reports the new build.
///
/// ## Order of the screen
///
/// The available build first, because that is the question that brought someone here; what this
/// app knows about the watch second, because it is context, and thin context at that.
///
/// The screen is only reachable when a feed is configured — see `isReachable`.
struct SettingsFirmwareScreen: View {
    @State private var model: FirmwareUpdateModel

    /// Set between the consent dialog and the Open In menu.
    @State private var consentingTo: FirmwareRelease?
    @State private var showOpenInMenu = false
    @State private var showFilesExport = false
    @State private var showNoOpenerAlert = false
    /// The one-line result of the last hand-off. Cleared by any new action, so it can never
    /// describe something that is no longer true.
    @State private var handoffNote: String?

    /// - Parameter model: the Watch screen's, so a download started there is the one shown
    ///   here. Nil builds a fresh one (previews).
    init(model: FirmwareUpdateModel? = nil) {
        _model = State(initialValue: model ?? Self.makeModel())
    }

    /// The model every firmware surface uses: the feed this build is configured with, judged
    /// against the hardware and the build the watch itself reports.
    static func makeModel() -> FirmwareUpdateModel {
        FirmwareUpdateModel(watch: { SettingsDataSources.current.watch.identity })
    }

    /// Whether the Watch screen should draw a row leading here.
    ///
    /// With no feed the screen could report nothing but a dead source, which would read as the
    /// app being broken. A development build always shows it so the screen is reachable while
    /// it is being worked on — with no feed it says so calmly and does nothing.
    static var isReachable: Bool {
        #if DEBUG
            return true
        #else
            return FirmwareFeedSource.isConfigured()
        #endif
    }

    /// The asset the guide's first step should link to, when there is one to offer. Nil in every
    /// other state — no feed configured, still checking, failed, or nothing published — and the
    /// guide then says builds are not published yet rather than offering a dead link.
    private var offeredAssetURL: URL? {
        guard case .loaded(let availability, _, _) = model.check else { return nil }
        return availability.release?.assetURL
    }

    var body: some View {
        // Headers and cards are siblings of the scroll's own stack, not nested inside grouping
        // properties: `SettingsScroll` spaces its direct children by `Tokens.blockGap`, and a
        // property returning a header plus a card would collapse to one child and lose the gap.
        SettingsScroll {
            SettingsSectionHeader(title: Copy.Firmware.availableHeading)
            availableCard
                // Anchored to the card that raises it. Attached to `SettingsScroll` the source
                // rect is the whole screen and iOS 26 places the panel against the top of it,
                // far from the Hand Off button that was tapped — and this dialog hands straight
                // on to the Open In menu, which is anchored to that button, so the two used to
                // appear at opposite ends of the screen. Same fix as `SettingsWatchScreen` and
                // `SettingsStorageScreen`.
                .confirmationDialog(
                    Copy.Firmware.consentTitle,
                    isPresented: Binding(
                        get: { consentingTo != nil }, set: { if !$0 { consentingTo = nil } }
                    ),
                    titleVisibility: .visible,
                    presenting: consentingTo
                ) { _ in
                    Button(Copy.Firmware.consentConfirm) {
                        Haptics.impact(.medium)
                        // After the dialog's own dismissal animation, not during it. The Open In
                        // menu is a UIKit presentation from this screen's view controller, and
                        // asking for one while the confirmation dialog is still on its way out
                        // is the classic "attempt to present while a presentation is in
                        // progress" — which fails silently and leaves a button that did nothing.
                        Task {
                            try? await Task.sleep(for: .milliseconds(400))
                            showOpenInMenu = true
                        }
                    }
                } message: { _ in
                    Text(Copy.Firmware.consentMessage)
                }
            SettingsSectionHeader(title: Copy.Firmware.installedHeading)
            installedCard
            // The same four steps onboarding shows, from the same file — someone who reaches
            // this screen after setup should not have to remember what the flow told them once,
            // and two descriptions of one procedure would be two things to keep in step.
            // Passing the selected release turns its first step into a real link rather than
            // "builds are not published yet".
            // Not shown to a watch with nothing to install, where its first step could only say so
            // again.
            if model.availability != .watchUnknown, model.availability != .noReleases {
                SettingsSectionHeader(title: Copy.Firmware.howToHeading)
                FirmwareSetupGuide(releaseURL: offeredAssetURL)
            }
            footer
        }
        .navigationTitle(Copy.Firmware.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
        .onChange(of: SettingsDataSources.current.watch.identity) { model.reevaluate() }
        .alert(Copy.Firmware.noOpenerTitle, isPresented: $showNoOpenerAlert) {
            Button(Copy.Common.done, role: .cancel) {}
        } message: {
            Text(Copy.Firmware.noOpenerMessage)
        }
        .firmwareFilesExport(
            isPresented: $showFilesExport,
            fileURL: model.download.verifiedFile,
            onOutcome: handle
        )
    }

    // MARK: - Available

    @ViewBuilder
    private var availableCard: some View {
        switch model.check {
        case .idle, .checking:
            Card {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(Copy.Firmware.checking)
                        .font(AppFont.callout)
                        .foregroundStyle(Tokens.meta)
                }
            }
        case .failed(let failure):
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    noticeLine(Copy.Firmware.failure(failure), color: Tokens.attention)
                    Button(Copy.Firmware.checkAgain) { Task { await model.refresh() } }
                        .buttonStyle(.borderedTint)
                }
            }
        case .loaded(let availability, _, let fromCache):
            availabilityCard(availability, fromCache: fromCache)
        }
    }

    @ViewBuilder
    private func availabilityCard(
        _ availability: FirmwareAvailability, fromCache: Bool
    ) -> some View {
        switch availability {
        case .notConfigured:
            Card { noticeLine(Copy.Firmware.notConfigured, color: Tokens.meta) }
        case .noReleases:
            // No Check Again here: the footer already carries one for every loaded state, and
            // two identical buttons a thumb apart is a screen arguing with itself.
            Card { noticeLine(Copy.Firmware.noReleases, color: Tokens.meta) }
        case .watchUnknown:
            ListCard {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Copy.FirmwareInstall.whichWatchTitle)
                        .font(AppFont.cardHead)
                        .foregroundStyle(Tokens.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(Copy.FirmwareInstall.whichWatchLine)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                WatchChoiceRows { model.chooseWatch($0) }
            }
        case .available(let release), .update(let release, _),
            .upToDate(let release, _), .installedIsNewer(let release, _):
            releaseCard(release, standing: availability, fromCache: fromCache)
        }
    }

    /// The one card that matters: what the build is, what changed, and the two things you can
    /// do with it.
    private func releaseCard(
        _ release: FirmwareRelease, standing: FirmwareAvailability, fromCache: Bool
    ) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(release.version.label)
                        .font(AppFont.sectionTitle)
                        .foregroundStyle(Tokens.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if standing.isUpdate {
                        Text(Copy.Firmware.rowUpdateAvailable)
                            .font(AppFont.footnote)
                            .foregroundStyle(Tokens.tint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Tokens.tintFill12))
                    }
                }

                // Watch, date, size — the three facts someone checks before installing firmware.
                // The build is the one for this watch's own hardware, or for the watch its owner
                // said it is, and an owner can have tapped the wrong one.
                VStack(alignment: .leading, spacing: 6) {
                    Text(subtitleLine(release))
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.isHardwareAnswered {
                        Button(Copy.FirmwareInstall.changeWatch) {
                            handoffNote = nil
                            model.chooseWatch(nil)
                        }
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.tint)
                    }
                }

                if let standingNote = standingNote(standing) {
                    Text(standingNote)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.secondaryBody)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !release.notes.isEmpty {
                    hairline
                    // Verbatim, never parsed or trimmed: the notes are the one thing on this
                    // screen the person reads to decide, and this app has no business
                    // editorialising a firmware changelog.
                    Text(release.notes)
                        .font(AppFont.subBody)
                        .foregroundStyle(Tokens.secondaryBody)
                        .fixedSize(horizontal: false, vertical: true)
                }

                hairline
                actions(for: release)

                if fromCache {
                    Text(Copy.Firmware.offlineNote)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Dropping a release this app cannot vouch for is right; doing it silently is
                // not — the list would just look shorter than it is.
                if model.feedRejectedCount > 0 {
                    Text(Copy.Firmware.partiallyUnreadable(model.feedRejectedCount))
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.attention)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func subtitleLine(_ release: FirmwareRelease) -> String {
        var parts = [Copy.Firmware.forBoard(release.board)]
        if let publishedAt = release.publishedAt { parts.append(Copy.Firmware.published(publishedAt)) }
        if let size = release.sizeBytes { parts.append(Copy.Firmware.size(size)) }
        return parts.joined(separator: " · ")
    }

    /// The sentence that says where this build stands relative to the watch — including the
    /// case where the honest answer is "you decide".
    private func standingNote(_ standing: FirmwareAvailability) -> String? {
        switch standing {
        case .available: return Copy.Firmware.judgeForYourself
        case .upToDate: return Copy.Firmware.upToDate
        case .installedIsNewer: return Copy.Firmware.installedIsNewer
        case .update, .noReleases, .notConfigured, .watchUnknown: return nil
        }
    }

    // MARK: Actions

    @ViewBuilder
    private func actions(for release: FirmwareRelease) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.download {
            case .idle:
                Button(Copy.Firmware.download) {
                    handoffNote = nil
                    model.startDownload()
                }
                .buttonStyle(.inCardFilled)

            case .downloading(let received, let total):
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: fraction(received, total))
                        .tint(Tokens.tint)
                    HStack {
                        Text(Copy.Firmware.downloadProgress(received, total))
                            .font(AppFont.footnote)
                            .foregroundStyle(Tokens.meta)
                        Spacer(minLength: 8)
                        Button(Copy.Common.cancel) { model.cancelDownload() }
                            .font(AppFont.footnote)
                            .foregroundStyle(Tokens.tint)
                    }
                }

            case .ready:
                // Downloaded AND verified — nothing reaches this state without matching the
                // published digest, which is the one guarantee worth stating out loud.
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Tokens.good)
                        .accessibilityHidden(true)
                    Text(Copy.Firmware.downloaded)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                }
                Button(Copy.Firmware.handOff) {
                    handoffNote = nil
                    consentingTo = release
                }
                .buttonStyle(.inCardFilled)
                .firmwareOpenInMenu(
                    isPresented: $showOpenInMenu,
                    fileURL: model.download.verifiedFile,
                    onOutcome: handle
                )
                Button(Copy.Firmware.handOffFallback) { showFilesExport = true }
                    .font(AppFont.callout)
                    .foregroundStyle(Tokens.tint)
                    .accessibilityHint(Copy.Firmware.handOffFallbackHint)

            case .failed(let failure):
                noticeLine(Copy.Firmware.downloadFailure(failure), color: Tokens.attention)
                Button(Copy.Common.tryAgain) {
                    model.discardDownload()
                    model.startDownload()
                }
                .buttonStyle(.borderedTint)
            }

            if let handoffNote {
                Text(handoffNote)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.secondaryBody)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func fraction(_ received: Int64, _ total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(received) / Double(total)))
    }

    private func handle(_ outcome: PebbleAppHandoffOutcome) {
        if outcome == .noOpener { showNoOpenerAlert = true }
        if let note = model.recordHandoff(outcome) { handoffNote = note }
    }

    // MARK: - What is on the watch

    /// A `Card`, not a `ListCard`: this is one fact plus the sentence explaining it, and a list
    /// card would draw a hairline between the value and its own explanation — making the
    /// explanation read as a second setting.
    private var installedCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                SettingsRow(
                    title: Copy.Settings.Watch.firmware,
                    value: installedValue,
                    valueColor: model.known?.isFromWatch == true ? Tokens.label : Tokens.meta,
                    showsChevron: false
                )
                // The reason the row above says "Not known", stated once rather than left to be
                // read as a bug in this app.
                if model.known == nil {
                    Text(Copy.Firmware.installedUnknownNote)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The hand-off memory carries its own disclaimer, because it is the one line on
                // this screen that could be mistaken for the watch's own word.
                if model.lastHandoff != nil, model.known?.isFromWatch != true {
                    Text(Copy.Firmware.handedOverNote)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(Copy.Firmware.forgetHandoff) {
                        model.forgetHandoff()
                        Task { await model.refresh() }
                    }
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.tint)
                    .accessibilityHint(Copy.Firmware.forgetHandoffHint)
                }
            }
        }
    }

    private var installedValue: String {
        guard let known = model.known else { return Copy.Firmware.installedUnknown }
        switch known.source {
        case .watchReported:
            return Copy.Firmware.installedReported(known.version.label)
        case .handedOff(let date):
            return Copy.Firmware.handedOver(known.version.label, on: date)
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        if case .loaded(let availability, let checkedAt, _) = model.check,
            availability != .notConfigured
        {
            VStack(alignment: .leading, spacing: 10) {
                checkAgainButton
                SettingsFooter(text: Copy.Firmware.lastChecked(checkedAt))
            }
        }
    }

    private var checkAgainButton: some View {
        Button(Copy.Firmware.checkAgain) {
            handoffNote = nil
            Task { await model.refresh() }
        }
        .buttonStyle(.smallBordered)
    }

    /// The same 0.5pt rule `ListCard` draws between rows, for use inside a plain `Card`.
    private var hairline: some View {
        Rectangle().fill(Tokens.hairline).frame(height: 0.5)
    }

    private func noticeLine(_ text: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            StatusDot(color: color, size: .lifecycle)
                .padding(.top, 5)
            Text(text)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.secondaryBody)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview("Watch firmware") {
    NavigationStack {
        SettingsFirmwareScreen()
    }
    .tint(Tokens.tint)
}
