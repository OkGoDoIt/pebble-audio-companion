import Foundation
import SegmentStore

// Port of `app/.../LiveAudioMonitor.kt` (the monitor half; TeeSegmentSink lives in its own file).

public enum WaveformBarState: Sendable, Equatable {
    case recorded
    case silence

    /// Voice-activity silence the watch skipped sending: known-quiet, rendered as a subtle tick.
    case suppressedSilence
    /// A live tick without a watch report. Outstanding audio can replace only these ticks.
    case inferredSilence
    /// Already received while the screen was off, awaiting the live display decoder.
    case preparing
    case gap
}

/// One ~250 ms bar of the live waveform.
public struct WaveformBar: Sendable, Equatable {
    public let timeMs: Int64
    /// 0..1 display amplitude.
    public let amplitude: Float
    public let state: WaveformBarState
    /// Segment the audio belongs to, for transcribed-state coloring in the UI.
    public let segmentId: String?
    /// Highest stream sample index in this bucket; compares against the live-transcribed boundary.
    public let maxSampleIndex: UInt64?

    public init(
        timeMs: Int64,
        amplitude: Float,
        state: WaveformBarState,
        segmentId: String?,
        maxSampleIndex: UInt64? = nil
    ) {
        self.timeMs = timeMs
        self.amplitude = amplitude
        self.state = state
        self.segmentId = segmentId
        self.maxSampleIndex = maxSampleIndex
    }
}

/// Live waveform source (MVP requirement; ux plan Section 8 "Visual Waveform"): keeps a bounded
/// ring of the last `windowMs` of *encoded* frames and decodes them to RMS bars only while the
/// UI is visible (`setActive`). Nothing is decoded on the BLE receive path; when the view is
/// hidden, frames just accumulate (bounded by the window) and are decoded in one catch-up batch
/// on the next activation.
///
/// The Kotlin class serialized state behind a Mutex; the actor provides the same discipline
/// (decode happens outside isolation, exactly like the Kotlin code decoding outside the lock).
public actor LiveAudioMonitor {
    private let decoder: LiveFrameDecoder?
    private let nowMs: @Sendable () -> Int64
    private let frameSamples: Int
    private let frameDurationMs: Int64
    public nonisolated let barMs: Int64
    public nonisolated let windowMs: Int64
    private let maxDecodeFramesPerPass: Int
    private let maxActivationCatchUpFrames: Int

    public init(
        decoder: LiveFrameDecoder?,
        nowMs: @escaping @Sendable () -> Int64,
        frameSamples: Int = 320,
        frameDurationMs: Int64 = 20,
        barMs: Int64 = 250,
        windowMs: Int64 = 60_000,
        maxDecodeFramesPerPass: Int = 250,
        // One window's worth (60 s of 20 ms frames). This was 500 — ten seconds — so coming back
        // to the app drew the last ten seconds of the minute and left the rest of it empty, or
        // dotted as skipped silence, over audio that was sitting in the backlog. Decoding a
        // minute of Speex costs tens of milliseconds, once, on activation.
        maxActivationCatchUpFrames: Int = 3_000
    ) {
        precondition(maxDecodeFramesPerPass > 0)
        precondition(maxActivationCatchUpFrames >= maxDecodeFramesPerPass)
        self.decoder = decoder
        self.nowMs = nowMs
        self.frameSamples = frameSamples
        self.frameDurationMs = frameDurationMs
        self.barMs = barMs
        self.windowMs = windowMs
        self.maxDecodeFramesPerPass = maxDecodeFramesPerPass
        self.maxActivationCatchUpFrames = maxActivationCatchUpFrames
    }

    private struct Entry {
        let timeMs: Int64
        let segmentId: String?
        let payload: [UInt8]?
        let gapDurationMs: Int64
        var sampleIndex: UInt64?
        /// True for voice-activity silence the watch skipped: render as quiet, not as a gap.
        var silenceFill: Bool = false
    }

    private final class BarAccum {
        let timeMs: Int64
        var segmentId: String?
        var sumSquares: Double = 0.0
        var sampleCount: Int = 0
        var hasGap = false
        var reportedQuiet = false
        var preparing = false
        var maxSampleIndex: UInt64?

        init(timeMs: Int64, segmentId: String?) {
            self.timeMs = timeMs
            self.segmentId = segmentId
        }
    }

    private var pending: [Entry] = []
    /// For tests: how much is waiting to be drawn.
    var pendingCount: Int { pending.count }
    private var buckets: [Int64: BarAccum] = [:]
    private var activeTask: Task<Void, Never>?
    private var idleTickTask: Task<Void, Never>?
    private var wakeups: AsyncStream<Void>.Continuation?

    /// Whether the phone currently believes the watch is capturing — the same claim the status
    /// card makes. While it holds, seconds with no audio in them are the silence the watch
    /// deliberately skipped, so they are drawn (faintly) rather than left blank.
    private var streamLive = false
    /// How far the live-silence fill has been laid down. nil = nothing filled yet, so the fill
    /// starts at NOW and never invents a past nobody was watching.
    private var silenceFillCursorMs: Int64?

    /// Latest published bars, oldest first (the Kotlin `StateFlow.value`).
    public private(set) var bars: [WaveformBar] = []
    private var barsContinuations: [UUID: AsyncStream<[WaveformBar]>.Continuation] = [:]

    /// Live updates for the UI; each subscriber immediately receives the current value.
    public func barsUpdates() -> AsyncStream<[WaveformBar]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            barsContinuations[id] = continuation
            continuation.yield(bars)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeBarsContinuation(id) }
            }
        }
    }

    private func removeBarsContinuation(_ id: UUID) {
        barsContinuations.removeValue(forKey: id)
    }

    /// STREAM_TIME names the next sample at the watch when it sends the message. Anchor
    /// that sample on our clock, independent of any difference between the two wall clocks.
    /// Unlike an arrival estimate this works on the first packet after a reconnect or rotation.
    struct CaptureHead: Sendable {
        let streamId: UInt32
        let sampleIndex: UInt64
        let receivedAtMs: Int64
    }

    /// Called from the receive path; cheap (no decode).
    ///
    /// EVERY FRAME IS DRAWN WHEN IT WAS RECORDED, not when it arrived. The watch holds audio
    /// while the app is in the background on battery and sends it later — minutes of it, at
    /// several times real time — so arrival time says nothing about when a held frame was
    /// spoken. Laid back from its arrival, a five-minute burst was crushed into the half-minute
    /// it took to arrive, and the stretch it really covered stayed empty: drawn as the faint
    /// tick of skipped silence over minutes of somebody talking.
    ///
    /// Prefer the watch's capture head. Older watches fall back to `clockAnchor`, set by
    /// the batches that arrive soonest after they were recorded (`reanchor`). Audio that
    /// arrives late is then drawn back where it belongs, and live audio — which defines the
    /// anchor — lands exactly where the arrival-time layout put it: behind its arrival, never in
    /// the future (dating a batch forwards once pushed `trimBuckets`' edge past now and quietly
    /// shortened the window).
    public func onFrames(segmentId: String?, frames: [SegmentFrame], receivedAtMs: Int64) {
        onFrames(segmentId: segmentId, frames: frames, receivedAtMs: receivedAtMs, head: nil)
    }

    func onFrames(segmentId: String?, frames: [SegmentFrame], receivedAtMs: Int64, head: CaptureHead?) {
        guard let newest = frames.last else { return }
        let offset = head.map { $0.receivedAtMs - sampleMs($0.sampleIndex) }
            ?? reanchor(segmentId: segmentId, newestSampleIndex: newest.sampleIndex,
                        receivedAtMs: receivedAtMs).offsetMs
        for frame in frames {
            pending.append(
                Entry(
                    timeMs: min(sampleMs(frame.sampleIndex) + offset, receivedAtMs),
                    segmentId: segmentId,
                    payload: frame.payload,
                    gapDurationMs: 0,
                    sampleIndex: frame.sampleIndex
                )
            )
        }
        trimPending()
        wakeups?.yield(())
    }

    /// The sample clock on the wall clock: wall time = sample time + `offsetMs`, as measured by
    /// the batch that arrived soonest after it was recorded. `atMs` is when that was.
    private struct ClockAnchor {
        var segmentId: String?
        var offsetMs: Int64
        var atMs: Int64
    }
    private var clockAnchor: ClockAnchor?

    /// Moves the anchor to this batch when it is at least as live as the anchor allows for, and
    /// returns the anchor to place it with.
    ///
    /// A batch's own offset is its arrival minus its newest frame's sample time, so it can only
    /// be too LATE — never early. The smallest offset seen is the live one; a bigger one is audio
    /// that waited somewhere. Two allowances keep that honest:
    ///
    /// - The watch's sample clock drifts against the phone's (it loses about a minute an hour),
    ///   so the live offset creeps; the anchor follows a batch whose offset is within
    ///   `driftAllowance` of the time since it was set.
    /// - A batch later than `maxLatenessMs` is not late audio, it is a different clock — a new
    ///   stream whose counter started again, a segment we had not seen — and re-anchors outright,
    ///   as does a new segment.
    private func reanchor(segmentId: String?, newestSampleIndex: UInt64, receivedAtMs: Int64)
        -> ClockAnchor
    {
        let candidate = ClockAnchor(
            segmentId: segmentId, offsetMs: receivedAtMs - sampleMs(newestSampleIndex),
            atMs: receivedAtMs)
        guard let anchor = clockAnchor, anchor.segmentId == segmentId else {
            clockAnchor = candidate
            return candidate
        }
        let allowed = anchor.offsetMs + max(receivedAtMs - anchor.atMs, 0) / Self.driftAllowanceDivisor
        if candidate.offsetMs <= allowed || candidate.offsetMs - allowed > Self.maxLatenessMs {
            clockAnchor = candidate
            return candidate
        }
        return anchor
    }

    /// Milliseconds of audio before `sampleIndex` on the stream's own clock.
    private func sampleMs(_ sampleIndex: UInt64) -> Int64 {
        let samplesPerMs = max(1, Int64(frameSamples) / max(frameDurationMs, 1))
        return Int64(sampleIndex / UInt64(samplesPerMs))
    }

    /// The anchor may creep by one part in this many of the time since it was set (3.3 %; the
    /// measured drift is about 1.7 %).
    static let driftAllowanceDivisor: Int64 = 30
    /// Legacy arrival-time fallback only. A reported capture head has no lateness limit.
    static let maxLatenessMs: Int64 = 6 * 60_000

    /// Records a span with no received audio. `silence` = true marks voice-activity silence the
    /// watch withheld to save power: it renders as quiet (flat) bars, never as an amber gap,
    /// because no audio was lost. `silence` = false marks a genuine gap (audio that should have
    /// arrived but did not).
    ///
    /// - Parameter sampleIndex: where the missing audio begins in the stream's sample clock,
    ///   when the watch said. The notice can arrive long after the gap, even before the
    ///   first batch of audio in a burst. Filling backward from the arrival
    ///   time painted the notice over bars of real audio, and since a gap outranks a recorded
    ///   bar in a bucket, a recording that had lost nothing at all showed amber. With the sample
    ///   index the span lands on the audio it describes; without one it falls back to arrival.
    public func onGap(
        receivedAtMs: Int64, approxDurationMs: Int64, silence: Bool = false,
        sampleIndex: UInt64? = nil
    ) {
        onGap(receivedAtMs: receivedAtMs, approxDurationMs: approxDurationMs, silence: silence,
              sampleIndex: sampleIndex, head: nil)
    }

    func onGap(
        receivedAtMs: Int64, approxDurationMs: Int64, silence: Bool, sampleIndex: UInt64?,
        head: CaptureHead?
    ) {
        let duration = max(approxDurationMs, barMs)
        var trailingEdgeMs = receivedAtMs
        // Date the END before clipping: the end of a long gap may be in this minute even
        // when its first minute was hours ago.
        let offset = head.map { $0.receivedAtMs - sampleMs($0.sampleIndex) } ?? clockAnchor?.offsetMs
        if let sampleIndex, let offset {
            trailingEdgeMs = min(receivedAtMs, sampleMs(sampleIndex) + offset + duration)
        }
        pending.append(
            Entry(
                timeMs: trailingEdgeMs,
                segmentId: nil,
                payload: nil,
                gapDurationMs: min(duration, windowMs),
                silenceFill: silence
            )
        )
        trimPending()
        wakeups?.yield(())
    }

    /// The Today screen activates the monitor while the waveform is visible.
    public func setActive(_ active: Bool) {
        if active {
            guard activeTask == nil else { return }
            var continuation: AsyncStream<Void>.Continuation!
            let stream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation = $0 }
            wakeups = continuation
            trimActivationBacklog()
            // One bounded pass on foreground entry. Audio can be older than the bars
            // already visible on the right. Keep its exact position until each decode
            // finishes, even if the watch has already emptied its queue.
            if !pending.isEmpty {
                for entry in pending where entry.payload != nil {
                    bucket(timeMs: entry.timeMs, segmentId: nil).preparing = true
                }
                settleAndPublish()
            }
            activeTask = Task { [weak self] in
                guard let self else { return }
                await self.processPending()
                for await _ in stream {
                    if Task.isCancelled { return }
                    await self.processPending()
                }
            }
            continuation.yield(())
            // Ageing is time-driven, not data-driven: without a tick the last pass before the
            // audio stopped would be the last frame ever published, and the frozen window would
            // keep drawing as if it were the present. Only runs while the waveform is on screen.
            idleTickTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: LiveAudioMonitor.idleTickMs * 1_000_000)
                    if Task.isCancelled { return }
                    await self?.wake()
                }
            }
        } else {
            wakeups?.finish()
            wakeups = nil
            activeTask?.cancel()
            activeTask = nil
            idleTickTask?.cancel()
            idleTickTask = nil
        }
    }

    /// Asks the active pass to run again. No-op when the waveform is not on screen.
    public func wake() {
        wakeups?.yield(())
    }

    /// Tells the monitor whether the stream is believed live (caller passes the same verdict the
    /// status card draws, so the row and the headline can never disagree).
    ///
    /// THIS IS WHAT MAKES THE ROW ADVANCE IN A QUIET ROOM. The watch stops sending entirely while
    /// it suppresses voice-activity silence and only reports the skipped span when speech resumes
    /// — minutes or hours later. Until then the receive path delivers nothing, so without this the
    /// waveform simply stopped growing and the person watching saw a frozen picture. While the
    /// stream is live, every bar-width with no audio in it is laid down as `inferredSilence`:
    /// drawn as a faint tick, and upgraded to a gap if the watch later reports that
    /// the span was actually lost.
    public func setStreamLive(_ live: Bool) {
        guard live != streamLive else { return }
        streamLive = live
        // Restart the cursor at NOW on both edges: going live must not backfill the stretch
        // before we believed anything, and going dark must not resume where it left off.
        silenceFillCursorMs = nil
        wakeups?.yield(())
    }

    public func processPending() async {
        let batch = drainPendingBatch()
        if batch.isEmpty {
            // Extend, trim and publish even with nothing new: this is the pass that runs on the
            // idle tick, and moving the window's two edges is the whole reason that tick exists.
            settleAndPublish()
            return
        }

        let framePayloads = batch.compactMap(\.payload)
        let pcm: [Int16]
        if framePayloads.isEmpty {
            pcm = []
        } else {
            pcm = await decoder?.decode(framePayloads) ?? []
        }

        var sampleOffset = 0
        for entry in batch {
            if let payload = entry.payload {
                _ = payload
                let available = min(frameSamples, max(pcm.count - sampleOffset, 0))
                var sumSquares = 0.0
                for i in sampleOffset..<(sampleOffset + available) {
                    let sample = Double(pcm[i])
                    sumSquares += sample * sample
                }
                sampleOffset += available
                let bucket = bucket(timeMs: entry.timeMs, segmentId: entry.segmentId)
                bucket.sumSquares += sumSquares
                // When no decoder exists, count the frame anyway so presence still renders.
                bucket.sampleCount += available > 0 ? available : frameSamples
                if let sample = entry.sampleIndex {
                    bucket.maxSampleIndex = max(bucket.maxSampleIndex ?? sample, sample)
                }
            } else {
                // Gaps and skipped-silence spans are reported at their trailing edge (the
                // moment audio resumes), so fill backward across the span that just ended.
                // Filling forward would place the bars past "now", where the view — which
                // skips any bar with age < 0 — never draws them, leaving the span blank.
                var t = entry.timeMs - entry.gapDurationMs
                while t < entry.timeMs {
                    let bucket = bucket(timeMs: t, segmentId: nil)
                    // Skipped silence reads as a quiet tick; only genuine gaps get amber.
                    if entry.silenceFill { bucket.reportedQuiet = true } else { bucket.hasGap = true }
                    t += barMs
                }
            }
        }
        settleAndPublish()
        if !pending.isEmpty { wakeups?.yield(()) }
    }

    /// One pass over the window's edges: fill the live trailing silence, drop what has aged out,
    /// publish. Every path that changes the buckets ends here so the row always spans the same
    /// `windowMs` ending at NOW.
    private func settleAndPublish() {
        extendLiveSilence()
        trimBuckets()
        publishBars()
    }

    /// Lays `inferredSilence` over every bar-width from the fill cursor up to NOW that no audio
    /// has landed in. Buckets, not display-time synthesis: a span we believed was quiet stays
    /// drawn as quiet after the link drops, and a gap record arriving later for the same span
    /// still overrides it (`hasGap` outranks quiet in `publishBars`).
    private func extendLiveSilence() {
        guard streamLive else { return }
        let now = nowMs()
        // Clamped to the window: a long stretch off-screen backfills one window at most, never a
        // whole afternoon of ticks nobody could have seen.
        var t = max(silenceFillCursorMs ?? now, now - windowMs)
        while t <= now {
            _ = bucket(timeMs: t, segmentId: nil)
            t += barMs
        }
        silenceFillCursorMs = now
    }

    private func drainPendingBatch() -> [Entry] {
        var snapshot: [Entry] = []
        var decodeFrames = 0
        while let entry = pending.first {
            if !snapshot.isEmpty {
                if snapshot.count >= maxDecodeFramesPerPass * 2 { break }
                if entry.payload != nil && decodeFrames >= maxDecodeFramesPerPass { break }
            }
            let removed = pending.removeFirst()
            snapshot.append(removed)
            if removed.payload != nil { decodeFrames += 1 }
        }
        return snapshot
    }

    private func bucket(timeMs: Int64, segmentId: String?) -> BarAccum {
        let key = timeMs / barMs
        let accum: BarAccum
        if let existing = buckets[key] {
            accum = existing
        } else {
            accum = BarAccum(timeMs: key * barMs, segmentId: segmentId)
            buckets[key] = accum
        }
        if segmentId != nil { accum.segmentId = segmentId }
        return accum
    }

    /// Drops pending entries more than one window behind the newest. By time, not position:
    /// held audio is appended after newer live audio and dated before it.
    ///
    /// Only once twice what is ever drawn is waiting, and then down to that, so a batch costs the
    /// same however much came before it. Going through everything at every batch made a watch's
    /// held audio, which arrives in a minute and is all inside the window by then, cost the square
    /// of its length: seventeen minutes of it had iOS stop the app for its CPU use.
    private func trimPending() {
        guard pending.count > maxActivationCatchUpFrames * 2 else { return }
        trimActivationBacklog()
    }

    private func trimActivationBacklog() {
        if let newest = pending.lazy.map(\.timeMs).max() {
            pending.removeAll { $0.timeMs < newest - windowMs }
        }
        pending.removeFirst(max(pending.count - maxActivationCatchUpFrames, 0))
    }

    /// Drops everything older than one window before NOW.
    ///
    /// This used to trim relative to the newest bucket, which meant the window moved only when
    /// audio arrived: the moment the watch stopped sending, the last minute of bars froze in place
    /// and kept drawing — a still, green, minute-old waveform sitting under the word "Recording"
    /// for as long as the screen was open. Wall-clock now is the honest edge, so a stream that
    /// stops drains instead of freezing.
    ///
    /// `max` with the newest bucket, not `nowMs()` alone, because received-at timestamps and the
    /// injected clock are allowed to run slightly apart (and in tests deliberately do); audio we
    /// have actually been given must never be trimmed for arriving "in the future".
    private func trimBuckets() {
        let newest = buckets.values.map(\.timeMs).max()
        guard let edge = [nowMs(), newest].compactMap({ $0 }).max() else { return }
        buckets = buckets.filter { $0.value.timeMs >= edge - windowMs }
    }

    private func publishBars() {
        let snapshot = buckets.values.sorted { $0.timeMs < $1.timeMs }
        bars = snapshot.map { accum in
            let rms = accum.sampleCount > 0 ? (accum.sumSquares / Double(accum.sampleCount)).squareRoot() : 0.0
            let state: WaveformBarState
            if accum.hasGap {
                state = .gap
            } else if accum.sampleCount == 0 && accum.preparing && !accum.reportedQuiet {
                state = .preparing
            } else if accum.sampleCount == 0 {
                // Skipped silence, but only if no real audio also landed in this bucket.
                state = accum.reportedQuiet ? .suppressedSilence : .inferredSilence
            } else if rms < Self.silenceRMS {
                state = .silence
            } else {
                state = .recorded
            }
            return WaveformBar(
                timeMs: accum.timeMs,
                amplitude: Self.displayAmplitude(rms),
                state: state,
                segmentId: accum.segmentId,
                maxSampleIndex: accum.maxSampleIndex
            )
        }
        for continuation in barsContinuations.values {
            continuation.yield(bars)
        }
    }

    // MARK: - Display mapping (Kotlin companion object)

    /// How often the active monitor re-publishes with nothing new, so the window ages against
    /// wall-clock now. One bar's worth: the drain is smooth and costs one trim + one publish.
    static let idleTickMs: UInt64 = 250

    /// Below this RMS (16-bit full scale 32767) a bar renders as detected silence.
    ///
    /// Both anchors here were guesses, and on this hardware they were wrong by more than an
    /// order of magnitude — the reported symptom was "the waveform is very quiet even during
    /// normal conversations". Measured over 25.7 h of this watch's own recordings (145 segments,
    /// decoded, frames labelled speech/non-speech by the app's own word timings), the RMS of a
    /// frame in which somebody is talking is:
    ///
    ///     speech      p05 11.6   p25 22.2   p50 42.2   p75 81.0   p95 198.4   p99 393.4
    ///     non-speech  p05  9.2   p25 13.2   p50 23.6   p75 52.9   p95 170.9   p99 454.1
    ///
    /// So the old floor of 90 sat ABOVE the median speech frame: 78.5% of all speech landed
    /// under it and was classified `.silence`, and a `.silence` bar is drawn at a FIXED height
    /// with its amplitude discarded (`WaveformView.height(for:)`). Most of a conversation was
    /// therefore drawn as a flat row of quiet stubs. What survived the floor was then mapped
    /// against a 8,000 ceiling — 20x the loudest speech this microphone produces — so a median
    /// speech frame reached 8% of the available height and a p95 one 15%.
    ///
    /// The floor is now below the speech distribution rather than through the middle of it, and
    /// deliberately biased LOW: drawing room tone as a small real bar costs nothing, while
    /// drawing speech as silence hides the conversation. The ceiling is set near the p99 of real
    /// speech, so the full height is reachable by a raised voice and ordinary talk lands in the
    /// middle of the scale.
    ///
    /// This is a DISPLAY calibration, not a claim about the audio: the recordings really are
    /// this quiet (-60 dBFS median speech, post the x3 in voice_speex.c) because the microphone
    /// is on the back of the watch. See the firmware's silence-suppression note for the same
    /// measurement in the detector's units.
    public static let silenceRMS = 12.0

    private static let displayLoudRMS = 500.0
    private static let displayMinRecordedAmplitude = 0.08

    /// Watch speech can decode to low PCM levels after Speex. Map RMS on a dB-like curve so
    /// speech just above quiet is visible without flattening quiet, normal, and loud speech
    /// into nearly the same bar height.
    public static func displayAmplitude(_ rms: Double) -> Float {
        if rms <= 0.0 { return 0 }
        var normalized = log(max(rms, silenceRMS) / silenceRMS) / log(displayLoudRMS / silenceRMS)
        normalized = min(max(normalized, 0.0), 1.0)
        return Float(displayMinRecordedAmplitude + (1.0 - displayMinRecordedAmplitude) * pow(normalized, 1.5))
    }
}
