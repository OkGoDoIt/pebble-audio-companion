import SwiftUI

// How two watches read on Settings and Today: the one in use is the subject, the other one quiet
// line. Plain values in, closures out (`WatchDisplay.swift`).

/// What the app already says with one watch when a person paused recording or turned it off, in
/// the same words and color. It takes the place of the state on the watch in use.
struct WatchStateWords: Equatable {
    let text: String
    let color: Color

    /// Nil while recording is on: the watch's own state is the answer then.
    init?(_ capture: CaptureStatus) {
        switch capture.intent {
        case .active: return nil
        case .paused: text = capture.line
        case .off: text = Copy.Status.notRecording
        }
        color = capture.color
    }
}

extension WatchDisplay.State {
    var dotColor: Color { self == .recording ? Tokens.good : Tokens.neutralDot }
}

// MARK: - Settings

/// The watch in use, on Settings: its tile, its name, and its state and battery.
struct WatchSubjectRow: View {
    let watch: WatchDisplay
    /// Set when the person paused recording or turned it off.
    var instead: WatchStateWords?

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                WatchStackedRow { tile } words: {
                    name
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        StatusDot(color: dotColor, size: .status)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 8 }
                        line(instead?.text ?? watch.state.word)
                    }
                    if instead == nil, let battery = watch.currentBattery {
                        line(Copy.Watches.battery(battery))
                    }
                }
            } else {
                HStack(spacing: 12) {
                    tile
                    VStack(alignment: .leading, spacing: 2) {
                        name
                        HStack(alignment: instead == nil ? .center : .firstTextBaseline, spacing: 6) {
                            StatusDot(color: dotColor, size: .lifecycle)
                                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                            line(instead?.text ?? watch.facts.joined(separator: " · "))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    RowChevron()
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(instead.map { watch.spoken($0.text) } ?? watch.spoken)
    }

    private var tile: some View {
        WatchTile(
            shape: watch.shape, side: 52, inUse: true,
            face: instead == nil && watch.state == .recording ? .sound : .pale)
    }

    private var name: some View {
        Text(watch.title)
            .font(AppFont.sectionTitle)
            .foregroundStyle(Tokens.label)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var dotColor: Color { instead?.color ?? watch.state.dotColor }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(AppFont.subBody)
            .foregroundStyle(instead?.color ?? Tokens.tertiary)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A watch that is not in use, on Settings: one quiet line.
struct WatchQuietRow: View {
    let watch: WatchDisplay

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                WatchStackedRow {
                    WatchGlyph(shape: watch.shape, height: 34).foregroundStyle(Tokens.meta)
                } words: {
                    line(watch.title)
                    ForEach(watch.facts, id: \.self) { line($0) }
                }
            } else {
                HStack(spacing: 12) {
                    WatchGlyph(shape: watch.shape, height: 22)
                        .foregroundStyle(Tokens.meta)
                        // Centered under the tile above it.
                        .frame(width: 52)
                    line(([watch.title] + watch.facts).joined(separator: " · "))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    RowChevron()
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(watch.spoken)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(AppFont.subBody)
            .foregroundStyle(Tokens.tertiary)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A watch at the largest text sizes: its drawing with the chevron across from it, then every fact
/// on a line of its own.
private struct WatchStackedRow<Picture: View, Words: View>: View {
    @ViewBuilder let picture: Picture
    @ViewBuilder let words: Words

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                picture
                Spacer()
                RowChevron()
            }
            VStack(alignment: .leading, spacing: 2) { words }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RowChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Tokens.chevron)
            .accessibilityHidden(true)
    }
}

/// "Add a Watch", in a card of its own, with the plus every "add another" row has. It was a small
/// link under the card, and Roger could not find it even when told where it was (12-26).
struct AddWatchCard: View {
    let action: () -> Void

    var body: some View {
        ListCard {
            Button(action: action) {
                HStack(spacing: 12) {
                    GlyphTile(systemName: "plus", style: .own)
                    Text(Copy.Watches.add)
                        .font(AppFont.bodyPlain)
                        .foregroundStyle(Tokens.tint)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Today

/// Takes the place of the secondary status while a batch arrives. The waveform
/// provides the same status, including the affected time, to VoiceOver.
struct WatchSyncLine: View {
    var battery: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(AppFont.microBold)
            ViewThatFits(in: .horizontal) {
                Text(Copy.Status.syncingFromWatch).fixedSize()
                Text(Copy.Status.syncing).fixedSize(horizontal: false, vertical: true)
            }
            if let battery {
                Text("· " + Copy.Watches.battery(battery))
                    .foregroundStyle(Tokens.meta)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
        .font(AppFont.footnote)
        .foregroundStyle(scheme == .dark ? Tokens.tintOnDark : Tokens.tint)
        .accessibilityHidden(true)
    }
}

/// The watch in use, inside Today's Recording card.
struct WatchInUseLine: View {
    let watch: WatchDisplay
    var syncing = false
    var now = Date()

    var body: some View {
        HStack(spacing: 12) {
            WatchTile(shape: watch.shape, side: 44, inUse: true, face: .sound)
            VStack(alignment: .leading, spacing: 2) {
                Text(watch.title)
                    .font(AppFont.headline)
                    .foregroundStyle(Tokens.label)
                    .fixedSize(horizontal: false, vertical: true)
                let facts = watch.todayFacts(now: now)
                if syncing {
                    WatchSyncLine(battery: watch.currentBattery)
                } else if !facts.isEmpty {
                    Text(facts.joined(separator: " · "))
                        .font(AppFont.footnote)
                        .foregroundStyle(Tokens.meta)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            watch.spoken(
                watch.state.word.lowercased(),
                and: watch.sinceToday(now: now).map {
                    [Copy.Watches.since(TimeFmt.time($0)).lowercasedFirst]
                } ?? []))
        .id(watch.id)
        .transition(.opacity)
    }
}

/// The watches not in use, at the foot of Today's Recording card. Not buttons: Settings has the
/// pages.
struct OtherWatchesLines: View {
    let watches: [WatchDisplay]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(Tokens.hairline).frame(height: 0.5).padding(.top, 2)
            ForEach(watches) { watch in
                QuietWatchLine(watch: watch)
                    .transition(.opacity)
            }
        }
    }
}

/// "Pebble Round 2 · Ready · 64%", small.
struct QuietWatchLine: View {
    let watch: WatchDisplay
    var showsBattery = true

    var body: some View {
        HStack(spacing: 8) {
            WatchGlyph(shape: watch.shape, height: 18)
                .foregroundStyle(Tokens.meta)
                .frame(width: 18)
            Text(
                ([watch.title] + (showsBattery ? watch.facts : [watch.state.word]))
                    .joined(separator: " · ")
            )
            .font(AppFont.footnote)
            .foregroundStyle(Tokens.tertiary)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            showsBattery ? watch.spoken : "\(watch.name), \(watch.state.word.lowercased())")
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Settings rows") {
    ScrollView {
        VStack(alignment: .leading, spacing: Tokens.blockGap) {
            ForEach(DemoWatches.Scenario.allCases, id: \.self) { scenario in
                if let inUse = WatchesInUse(scenario.watches) {
                    ListCard {
                        WatchSubjectRow(watch: inUse.lead)
                        ForEach(inUse.others) { WatchQuietRow(watch: $0) }
                    }
                }
            }
            AddWatchCard {}
        }
        .padding(Tokens.screenMargin)
    }
    .background(Tokens.ground)
}

#Preview("Today lines") {
    Card {
        VStack(alignment: .leading, spacing: 10) {
            if let inUse = WatchesInUse(DemoWatches.Scenario.swap.watches) {
                WatchInUseLine(watch: inUse.lead)
                OtherWatchesLines(watches: inUse.others)
            }
        }
    }
    .padding(Tokens.screenMargin)
    .background(Tokens.ground)
}
#endif
