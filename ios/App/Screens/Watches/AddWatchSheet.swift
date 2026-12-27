import SwiftUI
import UIKit

/// Adding a watch, over Settings (docs/two-watches-design.md, "Adding a watch").
struct AddWatchSheet: View {
    @State private var model: AddWatchModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(source: any WatchesSource) {
        _model = State(initialValue: AddWatchModel(source: source))
    }

    var body: some View {
        VStack(spacing: 0) {
            // None once it is over.
            if !isOver { cancel }
            if let setup = model.setup {
                WatchSetupScreen(
                    watch: setup.watch, at: setup.step, install: setup.install,
                    recording: model.recording
                ) { dismiss() }
            } else {
                switch model.step {
                case .choosing, .installing:
                    AddWatchList(
                        rows: model.rows, nothingToAdd: model.nothingToAdd, blocked: model.blocked,
                        choose: { model.choose($0) }, openSettings: openPhoneSettings)
                case .asking(let watch):
                    AddWatchAsking(watch: watch, recording: model.recording)
                case .stopped(let watch, let why):
                    AddWatchStopped(watch: watch, why: why, recording: model.recording) {
                        act(on: why)
                    }
                case .added(let watch):
                    AddWatchDone(
                        watch: watch, recording: model.recording,
                        followsTheWrist: model.followsTheWrist
                    ) { dismiss() }
                }
            }
        }
        .task(id: model.isLooking) { if model.isLooking { await model.look() } }
        .motionAware(.snappy(duration: 0.25), value: model.step)
        .background(Tokens.ground.ignoresSafeArea())
        .presentationBackground(Tokens.ground)
        .presentationCornerRadius(Tokens.sheetRadius)
        .onDisappear { model.close() }
        #if DEBUG
        .onAppear { if let watch = DemoWatches.chosenAtOnce { model.choose(watch) } }
        #endif
    }

    private var isOver: Bool { if case .added = model.step { true } else { false } }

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
                                .accessibilityHint(watch.needsFirmware ? Copy.Watches.setUp : "")
                        }
                        looking
                    }
                    if nothingToAdd {
                        StatusCard(
                            dotColor: Tokens.neutralDot, headline: Copy.Watches.noneToAdd,
                            line: Copy.Watches.noneToAddLine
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
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Beside the largest text the pill would leave the name a few letters to a line.
        let stacks = typeSize.isAccessibilitySize && watch.needsFirmware
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                tile
                words
                if !stacks { trailing }
            }
            if stacks { trailing }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(watch.spoken)
    }

    @ViewBuilder
    private var tile: some View {
        if watch.needsFirmware, watch.hardware == nil {
            Text(verbatim: "?")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Tokens.tint)
                .frame(width: 36, height: 36)
                .background(Tokens.tintFill12, in: RoundedRectangle(cornerRadius: 9))
        } else {
            WatchTile(shape: watch.shape ?? .rectangular, side: 36)
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(watch.title)
                .font(AppFont.rowTitle)
                .foregroundStyle(Tokens.label)
                .fixedSize(horizontal: false, vertical: true)
            if let line = watch.line {
                Text(line)
                    .font(AppFont.footnote)
                    .foregroundStyle(Tokens.meta)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var trailing: some View {
        if !watch.needsFirmware {
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Tokens.chevron)
        } else {
            Text(Copy.Watches.setUp)
                .font(typeSize.isAccessibilitySize ? AppFont.cardHead : AppFont.smallButton)
                .foregroundStyle(Tokens.tint)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(Tokens.tintFill12, in: Capsule())
        }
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
    /// Wearing one is enough, whichever it is.
    var followsTheWrist = false
    let done: () -> Void

    var body: some View {
        AddWatchStage {
            WatchGlyph(shape: watch.shape ?? .rectangular, height: 96)
                .foregroundStyle(Tokens.tint)
                .overlay(alignment: .bottomTrailing) {
                    WatchReadyBadge().offset(x: 5, y: 1)
                }
                .accessibilityHidden(true)
            Text(Copy.Watches.added(watch.title))
                .font(AppFont.screenTitle)
                .foregroundStyle(Tokens.label)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if followsTheWrist {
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
