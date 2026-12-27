import Firmware
import Receiver
import SwiftUI

private typealias Words = Copy.Watches.SetUp

/// Adding a watch that does not have the audio firmware: one screen with every step on it, because
/// the person leaves for the Pebble app halfway and has to know where they are when they come back.
///
/// Design of record: docs/two-watches-design.md, "A watch that needs the firmware".
struct WatchSetupScreen: View {
    let watch: FoundWatch
    let at: AddWatchModel.SetupStep
    @Bindable var install: FirmwareInstallModel
    var recording: WatchDisplay?
    let done: () -> Void

    @State private var showAbout = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// What its owner said it is, while it has not said so itself.
    private var answered: FirmwareRelease? {
        install.firmware.isHardwareAnswered ? install.release : nil
    }
    private var name: String {
        WatchDisplay.keepingNumberAttached(answered?.board.displayName ?? watch.name)
    }
    private var shape: WatchShape { answered?.hardware?.shape ?? watch.shape ?? .rectangular }
    /// What the build is for, which is the model and not what this one watch is called.
    private var model: String {
        WatchDisplay.keepingNumberAttached(install.release?.board.displayName ?? watch.name)
    }
    /// The iOS menu covers the bottom half, so the top is the one place left to say what to tap.
    private var isChoosing: Bool { install.showMenu && at < .allow }
    private var asksWhich: Bool {
        at == .send && watch.hardware == nil && !install.firmware.isHardwareAnswered
    }

    var body: some View {
        // In the largest text the buttons would leave the steps no room, so they come after them.
        let endScrolls = typeSize.isAccessibilitySize
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    Group {
                        if asksWhich {
                            WatchQuestion(name: watch.title) { install.firmware.chooseWatch($0) }
                        } else if isChoosing {
                            choosing
                        } else {
                            steps
                        }
                    }
                    .padding(.horizontal, Tokens.screenMargin)
                    .padding(.bottom, 12)
                    if endScrolls { end }
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            if !endScrolls { end }
        }
        .installsFirmware(install)
        .sheet(isPresented: $showAbout) {
            if let release = install.release {
                FirmwareAboutSheet(release: release, install: install)
            }
        }
        .motionAware(.snappy(duration: 0.25), value: at)
        .motionAware(.snappy(duration: 0.25), value: asksWhich)
    }

    // MARK: The steps

    private var steps: some View {
        VStack(spacing: 20) {
            picture.frame(height: 172)
            Text(title)
                .font(AppFont.screenTitle)
                .foregroundStyle(Tokens.label)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            list
        }
        // Where Cancel was, once there is nothing left to cancel.
        .padding(.top, at == .ready ? 48 : 4)
    }

    private var choosing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Copy.FirmwareInstall.chooseTitle)
                .font(AppFont.screenTitle)
                .foregroundStyle(Tokens.label)
                .accessibilityAddTraits(.isHeader)
            Text(Words.chooseLine)
                .font(AppFont.bodyPlain)
                .foregroundStyle(Tokens.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            list.padding(.top, 10)
        }
    }

    private var title: String {
        switch at {
        case .send, .install: return Words.title(name)
        case .allow: return Copy.Onboarding.confirmTitle
        case .ready: return Copy.Watches.added(name)
        }
    }

    @ViewBuilder
    private var picture: some View {
        switch at {
        case .send, .install: WatchPicture(shape: shape, height: 160)
        case .allow:
            switch shape {
            case .round: RoundWatchFaceMock(diameter: 132)
            case .rectangular:
                WatchFaceMock().scaleEffect(165 / 242).frame(width: 130, height: 165)
            }
        case .ready:
            WatchPicture(shape: shape, height: 160, showsTime: true)
                .overlay(alignment: .bottomTrailing) {
                    WatchReadyBadge().offset(x: -9, y: -23)
                }
                .accessibilityHidden(true)
        }
    }

    private var list: some View {
        ListCard {
            step(.send, Words.send, line: sendLine)
            step(.install, Words.install, line: installLine) {
                if at == .install, !install.sentElsewhere {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        StatusDot(color: Tokens.tint, size: .lifecycle)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                        Text(Words.waiting(name))
                            .font(AppFont.footnote)
                            .foregroundStyle(Tokens.tertiary)
                    }
                    .padding(.top, 6)
                }
            }
            step(.allow, Copy.FirmwareInstall.stepAllow, line: allowLine)
        }
    }

    private func step<More: View>(
        _ step: AddWatchModel.SetupStep, _ title: String, line: String?,
        @ViewBuilder more: () -> More = { EmptyView() }
    ) -> some View {
        TrackerStep(
            state: at > step ? .done : at == step ? .now : .later, number: step.rawValue,
            title: title, line: line, accessory: more)
    }

    private var sendLine: String? {
        if at == .send {
            return install.release != nil || install.isChecking ? Words.madeFor(model) : nil
        }
        return install.release.map { Words.sent($0.version.label, model) }
    }

    private var installLine: String {
        switch at {
        case .send: return Words.restarts
        case .install:
            return install.sentElsewhere
                ? Copy.FirmwareInstall.stepInstallingElsewhereLine : Words.installing
        case .allow, .ready: return Words.installed
        }
    }

    private var allowLine: String {
        switch at {
        case .send, .install: return Words.asks
        case .allow: return Words.allow
        case .ready: return Words.allowed
        }
    }

    // MARK: Under them

    private var end: some View {
        VStack(spacing: 12) {
            if !asksWhich, !isChoosing { foot }
            if let recording { QuietWatchLine(watch: recording, showsBattery: false) }
        }
        .padding(.top, 12)
        .padding(.horizontal, 24)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var foot: some View {
        switch at {
        case .send:
            FirmwareInstallProblem(model: install)
            FirmwareInstallButton(model: install, title: Words.installFor(name))
            links(about: install.release != nil)
        case .install:
            Text(Words.nothingHappening)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(Copy.FirmwareInstall.sendAgain) { install.install() }
                .buttonStyle(.borderedTint)
                .disabled(install.firmware.download.isBusy)
            // The Pebble app says nothing when it refuses another watch's file, so a wrong answer
            // looks exactly like this screen.
            links(about: false)
        case .allow: EmptyView()
        case .ready: Button(Copy.Common.done, action: done).buttonStyle(.primaryFilled)
        }
    }

    @ViewBuilder
    private func links(about: Bool) -> some View {
        let changes = install.firmware.isHardwareAnswered
        if about || changes {
            HStack(spacing: 24) {
                if about { link(Copy.FirmwareInstall.about) { showAbout = true } }
                if changes { link(Copy.FirmwareInstall.changeWatch) { install.changeWatch() } }
            }
        }
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppFont.subBody)
                .foregroundStyle(Tokens.tint)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Asked only of a watch that has not said which one it is, by what tells the two apart on a wrist.
private struct WatchQuestion: View {
    let name: String
    let choose: (FirmwareHardware) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let cards = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        VStack(alignment: .leading, spacing: 16) {
            Text(Words.which(name))
                .font(AppFont.screenTitle)
                .foregroundStyle(Tokens.label)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            cards {
                // The round one first: it is the one nobody can take for the other.
                ForEach(FirmwareHardware.choices.reversed(), id: \.self) { hardware in
                    Button {
                        Haptics.impact(.light)
                        choose(hardware)
                    } label: {
                        card(hardware)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card(_ hardware: FirmwareHardware) -> some View {
        VStack(spacing: 4) {
            WatchPicture(shape: hardware.shape ?? .rectangular, height: 128)
                .padding(.bottom, 10)
            Text(WatchDisplay.keepingNumberAttached(hardware.displayName ?? hardware.hwrev))
                .font(AppFont.rowTitle)
                .foregroundStyle(Tokens.label)
            Text(Copy.FirmwareInstall.watchShape(hardware))
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.meta)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 18)
        .padding(.horizontal, 10)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background(Tokens.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Tokens.cardBorder))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

extension FirmwareHardware {
    /// The shape of the screen on the watch it names.
    var shape: WatchShape? { WatchHardware(revision: hwrev).shape }
}
