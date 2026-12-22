import CompanionRuntime
import SwiftUI

/// Diagnostics · Two-microphone test: record both of the watch's microphones at once, one short
/// clip after another. Pick a condition once; from then on it is Record, read, Record, read.
struct DualMicTestScreen: View {
    private var test: DualMicTestController { .shared }
    @State private var confirmDeleteAll = false

    var body: some View {
        @Bindable var test = test
        SettingsScroll {
            ListCard {
                SettingsPushRow(
                    title: Copy.MicTest.condition,
                    value: Copy.MicTest.name(test.condition) + " · "
                        + Copy.MicTest.clips(test.count(of: test.condition))
                ) {
                    DualMicConditionScreen()
                }
                if test.condition.canRepeat {
                    Toggle(Copy.MicTest.keepRecording, isOn: $test.keepRecording)
                        .font(AppFont.callout)
                        .foregroundStyle(Tokens.label)
                        .tint(Tokens.good)
                }
            }
            // Kept in place while recording, so the passage does not move as the reading starts.
            .disabled(test.phase.isActive)
            DualMicTestCard(test: test)
            savedClips
        }
        .navigationTitle(Copy.MicTest.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var savedClips: some View {
        if !test.clips.isEmpty {
            SettingsSectionHeader(title: Copy.MicTest.savedClips)
            ListCard {
                ForEach(test.clips) { clip in
                    DualMicClipRow(clip: clip) { test.delete(clip) }
                }
            }
            ListCard {
                ShareLink(items: test.clips.flatMap { [$0.wav, $0.json] }) {
                    Text(Copy.MicTest.shareAll)
                        .font(AppFont.callout)
                        .foregroundStyle(Tokens.tint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                DestructiveRow(title: Copy.MicTest.deleteAll) { confirmDeleteAll = true }
                    .confirmationDialog(
                        Copy.MicTest.deleteAllTitle, isPresented: $confirmDeleteAll,
                        titleVisibility: .visible
                    ) {
                        Button(Copy.MicTest.deleteAllConfirm(test.clips.count), role: .destructive) {
                            test.deleteAll()
                        }
                    }
            }
        }
    }
}

/// What to do now: the words to read and Record, then how the clip is coming along.
private struct DualMicTestCard: View {
    let test: DualMicTestController

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                switch test.phase {
                case .idle:
                    header(readyHeadline, trailing: passageNumber)
                    line(Copy.MicTest.line(test.condition, keepRecording: test.keepRecording))
                    script
                    recordButton(Copy.MicTest.record)
                case .saved(let clip) where !clip.info.crcOk || clip.lostAudio:
                    header(
                        clip.info.crcOk ? Copy.MicTest.savedLostAudio : Copy.MicTest.savedFailedCheck,
                        dot: Tokens.attention, trailing: passageNumber)
                    line(clip.info.passageId == nil ? nil : Copy.MicTest.readAgain)
                    script
                    recordButton(Copy.MicTest.record)
                case .saved:
                    header(savedHeadline, dot: Tokens.good, trailing: passageNumber)
                    line(Copy.MicTest.line(test.condition, keepRecording: test.keepRecording))
                    script
                    recordButton(Copy.MicTest.record)
                case .failed(let failure):
                    let copy = Copy.MicTest.failure(failure)
                    header(copy.title, dot: Tokens.attention)
                    line(copy.line)
                    script
                    recordButton(Copy.MicTest.tryAgain)
                case .starting:
                    header(Copy.MicTest.starting, dot: Tokens.neutralDot)
                    line(Copy.MicTest.line(test.condition, keepRecording: test.keepRecording))
                    script
                    if test.repeats {
                        finishButton(Copy.MicTest.stop)
                    } else {
                        recordButton(Copy.MicTest.record)
                    }
                case .recording(let endsAtMs):
                    recording(until: Date(timeIntervalSince1970: Double(endsAtMs) / 1_000))
                case .copying(let percent, let waiting):
                    copying(percent: percent, waiting: waiting)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Pieces

    private func header(_ headline: String, dot: Color? = nil, trailing: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let dot { StatusDot(color: dot, size: .status) }
            Text(headline)
                .font(AppFont.headline)
                .foregroundStyle(Tokens.label)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(AppFont.subBody.monospacedDigit())
                    .foregroundStyle(Tokens.meta)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func line(_ text: String?) -> some View {
        if let text {
            Text(text)
                .font(AppFont.subBody)
                .foregroundStyle(Tokens.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The words to read, or what to tap. Large, and never cut short.
    @ViewBuilder private var script: some View {
        if let words = test.passage?.text
            ?? (test.condition == .findMicrophones ? Copy.MicTest.edges : nil)
        {
            Text(words)
                .font(AppFont.sectionTitle.weight(.regular))
                .foregroundStyle(Tokens.label)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func recordButton(_ title: String) -> some View {
        Button(title) { test.record() }
            .buttonStyle(.inCardFilled)
            .disabled(!test.canRecord)
            .padding(.top, 2)
        if !test.phase.isActive, !test.canRecord {
            Text(test.connected ? Copy.MicTest.needsFirmware : Copy.MicTest.connect)
                .font(AppFont.footnote)
                .foregroundStyle(Tokens.meta)
        }
    }

    private func recording(until end: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let total = Double(test.condition.seconds)
            let left = min(total, max(0, end.timeIntervalSince(context.date)))
            VStack(alignment: .leading, spacing: 12) {
                header(
                    Copy.MicTest.recording, dot: Tokens.good,
                    trailing: Copy.MicTest.timeLeft(Int(left.rounded(.up))))
                line(Copy.MicTest.line(test.condition, keepRecording: test.keepRecording))
                script
                ProgressView(value: total - left, total: total).tint(Tokens.tint)
                if test.repeats {
                    finishButton(Copy.MicTest.stop)
                } else if test.condition != .findMicrophones {
                    finishButton(Copy.MicTest.done)
                }
            }
        }
    }

    @ViewBuilder private func copying(percent: Int, waiting: Bool) -> some View {
        header(
            Copy.MicTest.copying, dot: waiting ? Tokens.attention : Tokens.tint,
            trailing: Copy.MicTest.percent(percent))
        if waiting {
            line(Copy.MicTest.waiting)
        } else if test.repeats && test.finishing {
            line(Copy.MicTest.stopping)
        }
        ProgressView(value: Double(percent), total: 100).tint(Tokens.tint)
        if waiting {
            Button(Copy.MicTest.cancel) { test.cancel() }.buttonStyle(.smallBordered)
        } else if test.repeats && !test.finishing {
            finishButton(Copy.MicTest.stop)
        }
    }

    private func finishButton(_ title: String) -> some View {
        Button(title) { test.finish() }
            .buttonStyle(.borderedTint)
            .disabled(test.finishing)
    }

    private var readyHeadline: String {
        test.allRead ? Copy.MicTest.allRead : Copy.MicTest.headline(test.condition)
    }

    private var savedHeadline: String {
        guard test.condition.hasPassage else { return Copy.MicTest.saved }
        return test.allRead ? Copy.MicTest.allRead : Copy.MicTest.savedNext
    }

    private var passageNumber: String? {
        guard let index = DualMicPassage.all.firstIndex(where: { $0.id == test.passage?.id }) else {
            return nil
        }
        return Copy.MicTest.passage(index + 1, of: DualMicPassage.all.count)
    }
}

/// One saved clip: what it is, and a warning only when something is wrong with it.
private struct DualMicClipRow: View {
    let clip: DualMicClip
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(clip.condition.map(Copy.MicTest.name) ?? clip.info.condition)
                    .font(AppFont.callout)
                    .foregroundStyle(Tokens.label)
                Text(Copy.MicTest.clipDetail(clip))
                    .font(AppFont.footnote.monospacedDigit())
                    .foregroundStyle(Tokens.meta)
                    .fixedSize(horizontal: false, vertical: true)
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.attention)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Menu {
                ShareLink(items: [clip.wav, clip.json]) {
                    Label(Copy.MicTest.share, systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive, action: delete) {
                    Label(Copy.MicTest.delete, systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Tokens.tint)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Copy.MicTest.clipActions(clip))
        }
    }

    private var warning: String? {
        if !clip.info.crcOk { return Copy.MicTest.failedCheck }
        return clip.lostAudio ? Copy.MicTest.lostAudio : nil
    }
}

/// The conditions, each with how many clips it has.
private struct DualMicConditionScreen: View {
    private var test: DualMicTestController { .shared }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SettingsScroll {
            ListCard {
                ForEach(DualMicCondition.allCases) { condition in
                    Button {
                        test.choose(condition)
                        dismiss()
                    } label: {
                        ChoiceRowLabel(
                            label: Copy.MicTest.name(condition),
                            consequence: Copy.MicTest.clips(test.count(of: condition)),
                            isSelected: condition == test.condition)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(condition == test.condition ? .isSelected : [])
                }
            }
        }
        .navigationTitle(Copy.MicTest.condition)
        .navigationBarTitleDisplayMode(.inline)
    }
}
