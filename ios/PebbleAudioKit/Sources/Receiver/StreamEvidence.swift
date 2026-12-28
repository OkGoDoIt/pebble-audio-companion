import Foundation
import WireProtocol

// What backs the claim "Recording", separated from the claim itself.
//
// `ReceiverSessionState.streaming` is a LATCH: STREAM_START sets it and only STREAM_STOP, a link
// drop or a revoke clears it. No arriving frame refreshes it and no timer demotes it, so a watch
// that goes quiet without a clean stop leaves the phone asserting "Recording" indefinitely — when
// the link is up but starved, when a STREAM_STOP or STATE_CHANGED is lost, when the watch's own
// liveness watchdog trips, or after the app is resumed from a long suspension.
//
// A frame timeout on its own cannot fix that, because THIS PRODUCT SUPPRESSES SILENCE. While the
// watch is in voice-activity silence suppression it stops its drain timer entirely and sends
// nothing at all — no frames, no gap record — until audio resumes, which in a quiet room is
// minutes or hours. "No frames for N seconds" would therefore call ordinary quiet a failure, which
// is exactly the confusion the four-state taxonomy exists to prevent.
//
// So the discriminator is THE WATCH'S OWN ANSWER, never inference:
//   * throughout suppressed silence the watch's service state stays `streaming` (it also skips its
//     own receiver-liveness check while suppressing), and
//   * when its liveness watchdog trips it stops capture and drops to `authorizedIdle`.
// Re-reading Info during data silence therefore tells quiet apart from loss with no guessing.
// Frame age is only ever the trigger to go and ask.

/// What the phone has actually observed lately about a stream it still believes is open.
public struct StreamEvidence: Sendable, Equatable {
    /// Wall clock of the last STREAM_START / STREAM_DATA / STREAM_GAP on the open stream.
    public var lastAudioAtMs: Int64?

    /// Wall clock of the last time the WATCH reported its own service state — the Info read at
    /// handshake, a STATE_CHANGED push, or a re-verify read during data silence.
    ///
    /// Deliberately NOT refreshed by an ACK. A starved link still ACKs RECEIVER_HEALTH while
    /// sending no audio at all (that is the shape of the four-hour blackout), so "the watch
    /// answered something" is no evidence that the watch is recording. Only a reported state is.
    public var lastWatchReportAtMs: Int64?

    /// What that report said (`ServiceState` raw value), or nil when the watch has not reported.
    public var lastWatchReportRaw: Int?

    /// Set while the watch holds audio and sends it in bursts (protocol Section 4.8); nil while
    /// audio comes as it is captured. Between bursts nothing arrives at all, by design.
    public var heldDelivery: HeldDelivery?

    /// Display only. The options ACK ends the hold BEFORE the queued audio arrives. The
    /// watch's unsent count, then the sample clock of the stream being drained, tell Today
    /// what is outstanding. A count alone gives no position. A dated packet does.
    /// Neither can keep the recording verdict alive.
    public enum PendingAudio: Equatable, Sendable {
        case durationMs(Int64)
        case fromMs(Int64)
    }

    private var pending: PendingAudio?
    private var pendingAtMs: Int64 = 0

    /// A stalled transfer stops showing, but the first dated packet after the stall can
    /// resume it without waiting for another periodic queue report.
    var trackingBacklog: Bool { pending != nil }

    mutating func noteBacklog(_ audio: PendingAudio, nowMs: Int64) {
        let duration: Int64
        switch audio {
        case .durationMs(let ms): duration = ms
        case .fromMs(let start): duration = nowMs - start
        }
        // Two display slots. Ordinary packet latency and sample clock drift should not
        // flash an indicator as live audio arrives.
        pending = duration >= 1_500 ? audio : nil
        pendingAtMs = pending == nil ? 0 : nowMs
    }

    /// Do not extend a last observation indefinitely into a quiet room or across a stalled link.
    public func pendingAudio(nowMs: Int64) -> PendingAudio? {
        guard let pending, nowMs >= pendingAtMs,
            nowMs - pendingAtMs <= 10_000,
            verdict(nowMs: nowMs).supportsRecording
        else { return nil }
        return pending
    }

    /// The watch's held delivery, as the session last confirmed it.
    public struct HeldDelivery: Sendable, Equatable {
        /// The longest the watch may hold audio before sending it, in seconds.
        public var holdSeconds: Int
        /// When the current wait began: the watch's last delivery, or the moment the hold took
        /// effect, whichever is later.
        public var waitingSinceMs: Int64

        public init(holdSeconds: Int, waitingSinceMs: Int64) {
            self.holdSeconds = holdSeconds
            self.waitingSinceMs = waitingSinceMs
        }

        /// How long the wait may last before a burst counts as overdue.
        public var allowanceMs: Int64 {
            StreamEvidence.heldDeliveryAllowanceMs(holdSeconds: holdSeconds)
        }
    }

    public init(
        lastAudioAtMs: Int64? = nil,
        lastWatchReportAtMs: Int64? = nil,
        lastWatchReportRaw: Int? = nil,
        heldDelivery: HeldDelivery? = nil
    ) {
        self.lastAudioAtMs = lastAudioAtMs
        self.lastWatchReportAtMs = lastWatchReportAtMs
        self.lastWatchReportRaw = lastWatchReportRaw
        self.heldDelivery = heldDelivery
    }

    /// Nothing observed yet (a fresh session, or one whose link just went down).
    public static let none = StreamEvidence()

    /// True when the watch's last report said it is capturing.
    public var watchReportedStreaming: Bool {
        lastWatchReportRaw.flatMap { raw -> Bool? in
            guard raw >= 0, raw <= Int(UInt8.max) else { return nil }
            return ServiceState(rawValue: UInt8(raw)) == .streaming
        } ?? false
    }

    // MARK: - Thresholds
    //
    // Every bound here sits ABOVE the watch's silence-suppression window in the only sense that
    // matters: none of them can be crossed by silence alone, because the re-verify keeps the
    // watch's own report fresh for as long as the watch keeps answering. They are crossed only
    // when the watch stops answering or answers "not streaming".

    /// How long the arrival of audio alone vouches for the stream.
    ///
    /// Comfortably longer than the session's verify cadence plus a round trip, so an ordinary
    /// quiet stretch is already covered by a fresh watch report before this lapses — the two
    /// kinds of evidence overlap rather than leaving a window where neither holds.
    public static let audioMaxAgeMs: Int64 = 60_000

    /// How long the watch's own report of its state stands before it must be re-confirmed.
    ///
    /// Two and a half minutes, because of how a backgrounded app now hears from a quiet watch:
    /// it sleeps, and the watch's own probe wakes it once a minute. A report is therefore
    /// routinely a minute old at the moment something reads the verdict (the widget snapshot,
    /// the archive's device status), and one late probe must not flip "Recording" to "not
    /// hearing anything". On screen the verify read still refreshes it every cycle, and a watch
    /// that stops answering is caught by the failed reads long before this lapses.
    public static let reportMaxAgeMs: Int64 = 150_000

    /// How late a burst may be, beyond the hold the watch agreed to, before the wait counts as
    /// overdue: the burst itself (minutes of audio at the watch's catch-up rate take most of a
    /// minute to send) plus the watch's own timer slack. Shared by the status verdict and by the
    /// session's stall timers, so the card and the recovery agree on when a burst is late.
    public static let heldDeliverySlackMs: Int64 = 60_000

    public static func heldDeliveryAllowanceMs(holdSeconds: Int) -> Int64 {
        Int64(holdSeconds) * 1_000 + heldDeliverySlackMs
    }

    /// Weighs the evidence at `nowMs`. Pure — the caller supplies the clock.
    public func verdict(
        nowMs: Int64,
        audioMaxAgeMs: Int64 = StreamEvidence.audioMaxAgeMs,
        reportMaxAgeMs: Int64 = StreamEvidence.reportMaxAgeMs
    ) -> StreamVerdict {
        let reportIsFresh = lastWatchReportAtMs.map {
            nowMs - $0 <= reportMaxAgeMs && nowMs >= $0
        } ?? false
        // Held delivery first: while the watch holds, minutes without audio are the plan, and a
        // burst that is still within its allowance is all the evidence there is to have. Only
        // the watch itself saying it stopped outranks it.
        if let heldDelivery, nowMs >= heldDelivery.waitingSinceMs,
            nowMs - heldDelivery.waitingSinceMs <= heldDelivery.allowanceMs,
            !(reportIsFresh && !watchReportedStreaming)
        {
            return .watchHoldsAudio
        }
        if let lastAudioAtMs, nowMs - lastAudioAtMs <= audioMaxAgeMs, nowMs >= lastAudioAtMs {
            return .hearingAudio
        }
        guard reportIsFresh else { return .unverified }
        return watchReportedStreaming ? .watchSaysStreaming : .watchSaysNotStreaming
    }
}

/// Whether a latched `.streaming` still has something behind it, and what.
public enum StreamVerdict: Sendable, Equatable {
    /// Audio arrived recently. The watch is streaming and we are hearing it.
    case hearingAudio

    /// No audio recently, but the watch itself says it is still capturing. This is the silence
    /// the product suppresses on purpose: calm quiet, never loss, and never demoted.
    case watchSaysStreaming

    /// The watch is holding what it records and sends it every few minutes (held delivery,
    /// protocol Section 4.8), and its next burst is not overdue. Calm: nothing is missing, it
    /// is on its way.
    case watchHoldsAudio

    /// The watch answered and said it is NOT capturing. It stopped without us hearing it stop.
    case watchSaysNotStreaming

    /// Neither recent audio nor a recent answer from the watch. Nothing supports the claim; the
    /// honest thing to say is that we are not hearing anything, not that recording stopped.
    case unverified

    /// No liveness evidence is being gathered at all — previews, artboard fixtures, and unit
    /// cases about some other axis. The latch is taken at face value. Production status call
    /// sites must never pass this; `LiveTodayDataSourceStatusSourceTests` pins that they don't.
    case unchecked

    /// True while the claim "Recording" is still supported by something observed.
    public var supportsRecording: Bool {
        switch self {
        case .hearingAudio, .watchSaysStreaming, .watchHoldsAudio, .unchecked: return true
        case .watchSaysNotStreaming, .unverified: return false
        }
    }

    /// True when the stream is alive but deliberately sending nothing — the quiet the watch
    /// suppresses. The status card says so instead of implying a microphone that went dead.
    public var isQuiet: Bool { self == .watchSaysStreaming }

    /// True while the watch sends its audio in bursts rather than as it is captured.
    public var isHeld: Bool { self == .watchHoldsAudio }
}
