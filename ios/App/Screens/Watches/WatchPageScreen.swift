import Firmware
import SwiftUI

/// One watch's own page, once there is more than one. With one watch, `SettingsWatchScreen` is
/// the page.
struct WatchPageScreen: View {
    /// Kept from when the page opened: a swap meanwhile must not turn it into the other watch's.
    @State private var id: WatchDisplay.ID
    let source: any WatchesSource

    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var link: WatchLinkAttempt = .idle
    /// About the watch in use, as everything about firmware is.
    @State private var firmware = SettingsFirmwareScreen.makeModel()
    @State private var opensFirmware = false
    @State private var addsWatch = false

    init(id: WatchDisplay.ID, source: any WatchesSource) {
        _id = State(initialValue: id)
        self.source = source
    }

    var body: some View {
        if let watch = source.watches.first(where: { $0.id == id }) {
            WatchPage(
                watch: watch,
                instead: isInUse ? WatchStateWords(CaptureStatus(settings)) : nil,
                isInUse: isInUse,
                recordingIsOn: settings.captureIntent == .active,
                link: link,
                record: { source.record(from: id) },
                rename: { source.rename(id, to: $0) },
                reconnect: reconnect,
                addWatch: { addsWatch = true },
                remove: {
                    Haptics.destructiveConfirmed()
                    dismiss()
                    source.remove(id)
                }
            ) {
                // The firmware screen speaks for the watch in use, so only that one's row opens it.
                if isInUse {
                    SettingsPushRow(
                        title: Copy.Settings.Watch.firmware, value: source.firmware(of: id)
                    ) {
                        SettingsFirmwareScreen(model: firmware)
                    }
                    if let update {
                        TintActionRow(
                            title: Copy.Firmware.updateWatch,
                            subtitle: Copy.Firmware.updateAvailable(update.version.label)
                        ) {
                            opensFirmware = true
                        }
                    }
                } else if let version = source.firmware(of: id) {
                    SettingsRow(
                        title: Copy.Settings.Watch.firmware, value: version, showsChevron: false)
                }
            }
            .navigationDestination(isPresented: $opensFirmware) {
                SettingsFirmwareScreen(model: firmware)
            }
            .sheet(isPresented: $addsWatch) { AddWatchSheet(source: source) }
            .task(id: isInUse) {
                if isInUse, firmware.availability == nil { await firmware.refresh() }
            }
            .onChange(of: SettingsDataSources.current.watch.identity) { firmware.reevaluate() }
        }
    }

    /// A newer build than the one this watch says it runs, as the page for a single watch offers it.
    private var update: FirmwareRelease? {
        guard let availability = firmware.availability, availability.isUpdate,
            firmware.known?.isFromWatch == true
        else { return nil }
        return availability.release
    }

    private var isInUse: Bool { WatchesInUse(source.watches)?.lead.id == id }

    /// Says what came of it, then lets it go: "Connected" is about that attempt, not about now.
    private func reconnect() {
        guard link != .connecting else { return }
        link = .connecting
        Task {
            link = await source.reconnect(id) ? .connected : .notFound
            let said = link
            try? await Task.sleep(for: .seconds(8))
            if link == said { link = .idle }
        }
    }
}

/// One tap of Reconnect, and what came of it.
enum WatchLinkAttempt: Equatable { case idle, connecting, connected, notFound }

/// The page itself. The firmware row is the caller's, because updating belongs to the firmware
/// screens.
struct WatchPage<Firmware: View>: View {
    let watch: WatchDisplay
    var instead: WatchStateWords?
    /// The one in use has nothing to take over.
    var isInUse = false
    /// Off while a person has paused recording or turned it off: nothing here may promise that
    /// putting the watch on records then.
    var recordingIsOn = true
    var link: WatchLinkAttempt = .idle
    let record: () -> Void
    let rename: (String) -> Void
    let reconnect: () -> Void
    let addWatch: () -> Void
    let remove: () -> Void
    @ViewBuilder let firmware: Firmware

    @State private var renaming = false
    @State private var draft = ""
    @State private var confirmsRemove = false

    var body: some View {
        SettingsScroll {
            stateCard
            ListCard {
                SettingsRow(title: Copy.Watches.name, value: watch.title) {
                    draft = watch.name
                    renaming = true
                }
                firmware
            }
            AddWatchCard(action: addWatch)
            ListCard {
                TintActionRow(
                    title: Copy.Settings.Watch.reconnect,
                    subtitle: Copy.Settings.Watch.reconnectSub, action: reconnect
                ) {
                    linkAccessory
                }
            }
            ListCard {
                DestructiveRow(title: Copy.Watches.remove) { confirmsRemove = true }
            }
            // On the card that raises it, so it comes up beside the row that was tapped.
            .confirmationDialog(
                Copy.Watches.removeTitle(watch.title), isPresented: $confirmsRemove,
                titleVisibility: .visible
            ) {
                Button(Copy.Watches.removeConfirm, role: .destructive, action: remove)
            } message: {
                Text(Copy.Watches.removeMessage)
            }
            SettingsFooter(text: Copy.Settings.Watch.footer)
        }
        .navigationTitle(watch.title)
        .alert(Copy.Watches.rename, isPresented: $renaming) {
            TextField(Copy.Watches.name, text: $draft)
            Button(Copy.Common.cancel, role: .cancel) {}
            Button(Copy.Common.save) {
                let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if name != watch.name { rename(name) }
            }
        }
    }

    private var canTakeOver: Bool {
        !isInUse && recordingIsOn && (watch.state == .ready || watch.state == .switchedOff)
    }

    private var stateCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    StatusDot(color: instead?.color ?? watch.state.dotColor, size: .status)
                    Text(instead?.text ?? watch.state.word)
                        .font(AppFont.headline)
                        .foregroundStyle(Tokens.label)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let battery = watch.currentBattery {
                        Text(Copy.Watches.battery(battery))
                            .font(AppFont.subBody)
                            .foregroundStyle(Tokens.meta)
                            .monospacedDigit()
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    watch.spoken(instead?.text ?? watch.state.word.lowercased()))
                if canTakeOver {
                    // Putting on a watch whose background audio is off records nothing.
                    if WatchesSources.followTheWrist, watch.state == .ready {
                        Text(Copy.Watches.recordsWhenWorn)
                            .font(AppFont.subBody)
                            .foregroundStyle(Tokens.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(Copy.Watches.recordFromThis) {
                        Haptics.captureStarted()
                        record()
                    }
                    .buttonStyle(.borderedTint)
                    .padding(.top, 2)
                }
            }
        }
        .motionAware(.snappy(duration: 0.25), value: watch.state)
    }

    @ViewBuilder
    private var linkAccessory: some View {
        switch link {
        case .idle:
            EmptyView()
        case .connecting:
            ProgressView().controlSize(.small)
        case .connected:
            Text(Copy.Settings.Watch.reconnected)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.good)
        case .notFound:
            Text(Copy.Onboarding.Failure.noPebbleFound)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.attention)
        }
    }
}
