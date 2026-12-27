import SwiftUI
import UIKit

/// Adding a watch, over Settings (docs/two-watches-design.md, "Adding a watch").
struct AddWatchSheet: View {
    @State private var model: AddWatchModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var installsFirmware = false

    init(source: any WatchesSource) {
        _model = State(initialValue: AddWatchModel(source: source))
    }

    var body: some View {
        VStack(spacing: 0) {
            switch model.step {
            case .choosing:
                cancel
                AddWatchList(
                    rows: model.rows, nothingToAdd: model.nothingToAdd, blocked: model.blocked,
                    choose: { model.choose($0) },
                    install: { installsFirmware = true }, openSettings: openPhoneSettings
                )
                .task { await model.look() }
            case .asking(let watch):
                cancel
                AddWatchAsking(watch: watch, recording: model.recording)
            case .stopped(let watch, let why):
                cancel
                AddWatchStopped(watch: watch, why: why, recording: model.recording) {
                    act(on: why)
                }
            case .added(let watch):
                // No Cancel: it is over.
                AddWatchDone(watch: watch, recording: model.recording) { dismiss() }
            }
        }
        .motionAware(.snappy(duration: 0.25), value: model.step)
        .background(Tokens.ground.ignoresSafeArea())
        .presentationBackground(Tokens.ground)
        .presentationCornerRadius(Tokens.sheetRadius)
        .sheet(isPresented: $installsFirmware) {
            FirmwareInstallSheet(newWatchIsHere: !model.rows.isEmpty)
        }
        .onDisappear { model.close() }
        #if DEBUG
        .onAppear { if let watch = DemoWatches.askedAtOnce { model.choose(watch) } }
        #endif
    }

    private var cancel: some View {
        Button { dismiss() } label: {
            Text(Copy.Common.cancel)
                .font(AppFont.bodyPlain)
                .foregroundStyle(Tokens.tint)
                .padding(.top, 8)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func act(on why: AddWatchStop) {
        switch why {
        case .refused(.cantSendAudio): installsFirmware = true
        case .refused(.bluetoothDenied), .refused(.bluetoothOff): openPhoneSettings()
        default: model.tryAgain()
        }
    }

    private func openPhoneSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

// MARK: - Choose

/// The watches that can be added, and the look going on.
struct AddWatchList: View {
    let rows: [FoundWatch]
    let nothingToAdd: Bool
    var blocked: OnboardingFailure?
    let choose: (FoundWatch) -> Void
    let install: () -> Void
    let openSettings: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Tokens.blockGap) {
                Text(Copy.Watches.add)
                    .font(AppFont.screenTitle)
                    .foregroundStyle(Tokens.label)
                    .padding(.bottom, 16)
                    .accessibilityAddTraits(.isHeader)
                if let blocked {
                    StatusCard(
                        dotColor: blocked.dotStyle.color, headline: blocked.headline,
                        line: blocked.line,
                        action: .init(
                            title: blocked.actionTitle, style: .bordered, handler: openSettings))
                } else {
                    ListCard {
                        ForEach(rows) { watch in
                            Button { choose(watch) } label: { AddWatchRow(watch: watch) }
                                .buttonStyle(.plain)
                        }
                        looking
                    }
                    if nothingToAdd {
                        StatusCard(
                            dotColor: Tokens.neutralDot, headline: Copy.Watches.noneToAdd,
                            line: Copy.Watches.noneToAddLine,
                            action: .init(
                                title: Copy.FirmwareInstall.install, style: .bordered,
                                handler: install)
                        )
                        .transition(.opacity)
                    }
                }
            }
            .padding(.horizontal, Tokens.screenMargin)
            .padding(.bottom, 24)
            .motionAware(.snappy(duration: 0.25), value: rows)
            .motionAware(.snappy(duration: 0.25), value: nothingToAdd)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var looking: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small).frame(width: 36)
            Text(Copy.Watches.looking)
                .font(AppFont.subBody)
                .foregroundStyle(Tokens.meta)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Copy.Watches.looking)
    }
}

private struct AddWatchRow: View {
    let watch: FoundWatch

    var body: some View {
        HStack(spacing: 12) {
            WatchTile(shape: watch.shape ?? .rectangular, side: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(watch.title)
                    .font(AppFont.rowTitle)
                    .foregroundStyle(Tokens.label)
                    .fixedSize(horizontal: false, vertical: true)
                if let reach = watch.reachText {
                    Text(reach)
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Tokens.chevron)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(watch.spoken)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Allow, stopped, done

/// The prompt, drawn as the watch that is asking.
struct AddWatchAsking: View {
    let watch: FoundWatch
    var recording: WatchDisplay?

    var body: some View {
        AddWatchStage {
            switch watch.shape {
            case .round: RoundWatchFaceMock()
            case .rectangular, nil: WatchFaceMock()
            }
            Text(Copy.Onboarding.confirmTitle)
                .font(AppFont.screenTitle)
                .foregroundStyle(Tokens.label)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StatusDot(color: Tokens.tint, size: .lifecycle)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                Text(Copy.Watches.asking(watch.title))
                    .font(AppFont.subBody)
                    .foregroundStyle(Tokens.tertiary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 300)
        } end: {
            if let recording { QuietWatchLine(watch: recording, showsBattery: false) }
        }
    }
}

struct AddWatchStopped: View {
    let watch: FoundWatch
    let why: AddWatchStop
    var recording: WatchDisplay?
    let action: () -> Void

    var body: some View {
        AddWatchStage {
            StatusCard(
                dotColor: why.dotStyle.color, headline: why.headline(), line: why.line(for: watch),
                action: .init(title: why.actionTitle, style: .bordered, handler: action))
        } end: {
            if let recording { QuietWatchLine(watch: recording, showsBattery: false) }
        }
    }
}

struct AddWatchDone: View {
    let watch: FoundWatch
    var recording: WatchDisplay?
    let done: () -> Void

    var body: some View {
        AddWatchStage {
            WatchGlyph(shape: watch.shape ?? .rectangular, height: 96)
                .foregroundStyle(Tokens.tint)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Tokens.good, in: Circle())
                        .padding(3)
                        .background(Tokens.ground, in: Circle())
                        .offset(x: 5, y: 1)
                }
                .accessibilityHidden(true)
            Text(Copy.Watches.added(watch.title))
                .font(AppFont.screenTitle)
                .foregroundStyle(Tokens.label)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if WatchesSources.followTheWrist {
                Text(Copy.Watches.addedLine)
                    .font(AppFont.bodyPlain)
                    .foregroundStyle(Tokens.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
        } end: {
            Button(Copy.Common.done, action: done).buttonStyle(.primaryFilled)
            if let recording { QuietWatchLine(watch: recording, showsBattery: false) }
        }
    }
}

/// One thing in the middle of the sheet, and what belongs at its foot. Scrolls when large type
/// leaves no room.
private struct AddWatchStage<Middle: View, End: View>: View {
    @ViewBuilder let middle: Middle
    @ViewBuilder let end: End

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 20) { middle }
                    .padding(.horizontal, Tokens.screenMargin)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        VStack(spacing: 12) { end }
            .padding(.top, 12)
            .padding(.horizontal, 24)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
    }
}

extension OnboardingFailure.DotStyle {
    fileprivate var color: Color {
        switch self {
        case .neutral: return Tokens.neutralDot
        case .attention: return Tokens.attention
        case .destructive: return Tokens.destructive
        }
    }
}
