import Foundation
import StatusUI

/// Mockup-replica data source: the EXACT sample content of the Main + LiveDetail artboards
/// (extraction §2.4/§2.17), with just enough behavior to demonstrate the approved state
/// transitions — Pause/Resume flips the status family (Q13 ends the live conversation),
/// Stop turns capture off, follow-up circles check off. The runtime replaces this via
/// `AppDataSources.current`.
@MainActor
final class PreviewTodayData {
    private enum Phase { case recording, paused, stopped }

    private var phase: Phase = .recording
    private static let day: Double = 86_400
    private static func ms(_ offsetDays: Double) -> Int64 {
        Int64((Date().timeIntervalSince1970 + offsetDays * day) * 1000)
    }

    private var followUps: [FollowUpItem] = [
        FollowUpItem(
            id: "fu-1", text: "Send Dana the new firmware build", done: false,
            dueAtMs: PreviewTodayData.ms(-1), priority: .high,
            quote: "I'll get the new build over to Dana before she leaves.",
            why: "Dana is blocked on it", origin: .ai, createdAtMs: PreviewTodayData.ms(-2),
            sourceConversationId: "planning-work",
            sourceConversationTitle: "App redesign session"),
        FollowUpItem(
            id: "fu-2", text: "Book the studio walkthrough for Tuesday", done: false,
            dueAtMs: PreviewTodayData.ms(0), priority: .normal,
            quote: "We should get the walkthrough booked for Tuesday.",
            why: "the slot goes to someone else", origin: .ai,
            createdAtMs: PreviewTodayData.ms(-1),
            sourceConversationId: "coffee-dana", sourceConversationTitle: "Coffee with Dana"),
        FollowUpItem(
            id: "fu-3", text: "Reply to Owen about the lease paperwork", done: false,
            priority: .normal, quote: "I still owe Owen an answer on the lease.",
            why: "Owen is waiting on the signature", origin: .ai,
            createdAtMs: PreviewTodayData.ms(-3),
            sourceConversationId: "evening-home", sourceConversationTitle: "Evening at home"),
        FollowUpItem(
            id: "fu-4", text: "Order spare straps for the Pebble", done: false,
            priority: .low, origin: .user, createdAtMs: PreviewTodayData.ms(-4)),
    ]

    private var todayContinuations: [UUID: AsyncStream<TodaySnapshot>.Continuation] = [:]
    private var liveContinuations: [UUID: AsyncStream<LiveSnapshot>.Continuation] = [:]

    // MARK: Sample content (artboard-exact)

    private static let deviceName = "Pebble 4F21"

    private static let recapDetail = RecapDetailDisplay(
        id: "day-2026-08-30",
        title: Copy.Today.recapTitle,
        generatedLine: "Generated 12:40 PM · GPT-5.6 Luna · from today",
        bullets: [
            RecapBullet(
                id: 1,
                text: "Quiet morning until coffee with Dana — she takes the new firmware build.",
                citations: [1]
            ),
            RecapBullet(
                id: 2,
                text: "Around noon you worked through the app redesign — simpler onboarding, "
                    + "conversations instead of segments.",
                citations: [2]
            ),
            RecapBullet(
                id: 3,
                text: "Decision: rebuild the app in Swift.",
                citations: [2]
            ),
        ],
        momentsFooter: "2 moments · Coffee with Dana, App redesign session"
    )

    /// The overrun case, so the artboards exercise the condensed card rather than only the
    /// happy two-sentence day: `digest` is what a full day's digest actually looks like, and
    /// `condensed` is the medium paragraph the second AI pass brings it back to. The card shows
    /// the short form (the approved artboard text); the pushed detail shows all of it.
    private static let recap = RecapDisplay(
        updatedText: Copy.Today.updatedAt("12:40 PM"),
        digest: "A quiet morning at home — mostly the radio and one short call about the "
            + "delivery window. Coffee with Dana at 9:12; she takes the new firmware build and "
            + "wants the studio walkthrough moved to Tuesday before the slot goes. Around noon "
            + "you worked through the app redesign for the best part of an hour: simpler "
            + "onboarding, conversations instead of segments, and a long stretch on how the "
            + "status card should read when the watch is out of range. The decision at the end "
            + "of that was to rebuild the app in Swift rather than keep patching the shared "
            + "layer. Afterwards, a short exchange about the lease paperwork Owen is still "
            + "waiting on.",
        condensed: "Quiet morning. Around noon you worked through the app redesign — simpler "
            + "onboarding, conversations instead of segments. Decision: rebuild in Swift.",
        detail: recapDetail
    )

    /// The artboard strip with Q11 popover lines derived from the 5 AM → 5 AM domain.
    private static let coverage: CoverageDisplay = {
        let spans: [CoverageSpanDisplay] = [CoverageSpan].sampleDay.map { span in
            let text: String?
            switch span.kind {
            case .off:
                text = nil
            case .recorded:
                text = "recorded \(rangeLabel(span.range))"
            case .quiet:
                text = Copy.Popover.quietSpan(rangeLabel(span.range))
            case .missing:
                text = Copy.Popover.missingSpan("1 min")
            case .paused:
                text = Copy.Popover.pausedSpan(rangeLabel(span.range))
            }
            return CoverageSpanDisplay(span: span, popoverText: text)
        }
        return CoverageDisplay(
            headline: Copy.Today.recorded("4 hr 12 min"),
            missingText: Copy.Today.missing("1 min"),
            spans: spans
        )
    }()

    /// "h:mm AM–h:mm PM" for a fraction range of the logical day (5 AM start).
    private static func rangeLabel(_ range: ClosedRange<Double>) -> String {
        "\(timeLabel(range.lowerBound))–\(timeLabel(range.upperBound))"
    }

    private static func timeLabel(_ fraction: Double) -> String {
        let minutes = 5 * 60 + Int((fraction * 24 * 60).rounded())
        let hour24 = (minutes / 60) % 24
        let minute = minutes % 60
        let meridiem = hour24 < 12 ? "AM" : "PM"
        var hour = hour24 % 12
        if hour == 0 { hour = 12 }
        return String(format: "%d:%02d %@", hour, minute, meridiem)
    }

    // The LiveDetail sample conversation lives beside the screen it feeds
    // (`LiveSnapshot.demo`, Screens/Live).

    // MARK: Snapshot builders

    private func buildToday() -> TodaySnapshot {
        var status: StatusModel
        switch phase {
        case .recording:
            status = StatusModel(
                family: .recording,
                headline: StatusCopy.recording,
                detail: StatusCopy.connected(device: Self.deviceName),
                dot: .active,
                action: .stop
            )
        case .paused:
            status = StatusModel(
                family: .paused,
                headline: StatusCopy.paused,
                detail: StatusCopy.pausedLine,
                dot: .attention,
                action: .resume
            )
        case .stopped:
            status = StatusModel(
                family: .notRecording,
                headline: StatusCopy.notRecording,
                detail: StatusCopy.notRecordingLine,
                dot: .neutral,
                action: .start
            )
        }
        // `-demo.needsFirmware`: the watch answered without the audio service (an official
        // update replaced it) — the card that opens the install sheet.
        if ProcessInfo.processInfo.arguments.contains("-demo.needsFirmware") {
            status = statusModel(
                state: .connectionFailed(kind: .audioServiceMissing, detail: nil), intent: .active
            )
        }

        var conversations: [ConversationRowDisplay] = []
        if phase == .recording {
            conversations.append(
                ConversationRowDisplay(
                    id: "app-redesign",
                    title: "App redesign session",
                    meta: "12:04 PM · 48 min so far",
                    snippet: "“…so the settings pages each push from one clean root…”",
                    isLive: true
                ))
        } else {
            // Q13: a pause or stop ends the conversation — the row finishes.
            conversations.append(
                ConversationRowDisplay(
                    id: "app-redesign",
                    title: "App redesign session",
                    meta: "12:04 PM · 48 min",
                    snippet: nil,
                    isLive: false
                ))
        }
        // The long-title row: Today has to clamp it the same way Library does.
        conversations.append(
            ConversationRowDisplay(
                id: "long-day",
                title: "Issues with Apple's AI-powered transcription service, Soniox, and a "
                    + "request for a missing API key",
                meta: "9:44 AM · 1 hr 4 min",
                snippet: nil,
                isLive: false
            ))
        conversations.append(
            ConversationRowDisplay(
                id: "coffee-dana",
                title: "Coffee with Dana",
                meta: "9:12 AM · 24 min",
                snippet: nil,
                isLive: false
            ))

        return TodaySnapshot(
            status: status,
            liveMinute: demoMinute,
            coverage: Self.coverage,
            recap: Self.recap,
            followUps: Array(followUps.prefix(3)),
            openFollowUpCount: followUps.filter { !$0.done }.count,
            conversations: conversations
        )
    }

    /// Synthetic catch-up snapshots for simulator review with -demo-data -demo.minute.
    private var demoMinute: [WaveformBar?] {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let key = args.firstIndex(of: "-demo.minute"), key + 1 < args.count {
            let mode = args[key + 1]
            // A late batch fills older slots while newer audio stays in place.
            let start = ["left": 0, "partial": 14, "gap": 8, "last": 28, "right": 44,
                         "before": 0, "opening": 0][mode] ?? 80
            let end = ["opening", "right"].contains(mode) ? 80 : 31
            return (0..<80).map { i in
                if mode == "gap" && (19...21).contains(i) { return WaveformBar(amplitude: 0, state: .missing) }
                if i >= start && i < end {
                    return mode == "before" ? WaveformBar(amplitude: 0, state: .skipped)
                        : WaveformBar(amplitude: 0, state: .pending(confirmed: true))
                }
                if (54...57).contains(i) { return WaveformBar(amplitude: 0, state: .quiet) }
                let t = Double(i)
                let level = abs(12 + 7 * sin(0.51 * t) + 4 * cos(1.73 * t) + 6 * cos(0.14 * t))
                return WaveformBar(amplitude: min(1, level / 24),
                                   state: (31...68).contains(i) ? .transcribed : .captured)
            }
        }
        #endif
        return .sampleLiveMinute
    }

    private func buildLive() -> LiveSnapshot {
        LiveSnapshot.demo(isLive: phase == .recording)
    }

    private func publish() {
        let today = buildToday()
        for continuation in todayContinuations.values { continuation.yield(today) }
        let live = buildLive()
        for continuation in liveContinuations.values { continuation.yield(live) }
    }
}

// MARK: - TodayDataSource

extension PreviewTodayData: TodayDataSource {
    func todaySnapshot() -> TodaySnapshot { buildToday() }

    func todayUpdates() -> AsyncStream<TodaySnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            todayContinuations[id] = continuation
            continuation.yield(buildToday())
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.todayContinuations[id] = nil }
            }
        }
    }

    func requestPause() {
        phase = .paused
        publish()
    }

    func perform(_ action: StatusAction) {
        switch action {
        case .start, .resume:
            phase = .recording
        case .stop:
            // The OFF position of the capture switch, on both Today and Settings. It used to
            // land on `.paused` here, which is what let the two surfaces tell different stories
            // about the same control; `.paused` is now only ever the opt-in timed pause
            // (`requestPause`). See `App/Components/CaptureToggle.swift`.
            phase = .stopped
        default:
            break
        }
        publish()
    }

    func setFollowUpDone(id: String, done: Bool) {
        guard let index = followUps.firstIndex(where: { $0.id == id }) else { return }
        followUps[index].done = done
        publish()
    }
}

// MARK: - LiveDataSource

extension PreviewTodayData: LiveDataSource {
    func liveSnapshot() -> LiveSnapshot { buildLive() }

    func liveUpdates() -> AsyncStream<LiveSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            liveContinuations[id] = continuation
            continuation.yield(buildLive())
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.liveContinuations[id] = nil }
            }
        }
    }

    func requestStop() {
        phase = .stopped
        publish()
    }
}
