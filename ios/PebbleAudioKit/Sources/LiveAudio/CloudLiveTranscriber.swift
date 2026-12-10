import AudioCodec
import Foundation
import SegmentStore
import Transcription

// Port of the `CloudLiveTranscriber` half of `app/.../CloudLiveTranscriber.kt`
// (LiveAudioEvent/LiveAudioTap live in LiveAudioTap.swift).

/// Outcome of one live-streaming attempt, reported so cloud health stays visible.
///
/// Mirror of the KMP `CloudConnectivityResult` Ok/Failed cases. Deliberately a LiveAudio-local
/// type: the full connectivity vocabulary (incl. NotConfigured) belongs to the Transcription
/// module's cloud-health port; the runtime maps this into it when wiring CloudHealthMonitor.
public enum CloudLiveOutcome: Sendable, Equatable {
    /// Reachable and the credentials were accepted.
    case ok(detail: String? = nil)

    /// Reachable but rejected, or unreachable.
    ///
    /// Carries a `TranscriptionFailureKind` and NOT a message. This case reaches a screen (the
    /// cloud row in Transcription & AI), and what used to travel here was `String(describing:)`
    /// of whatever was thrown — so a suspended app put `Error Domain=NSPOSIXErrorDomain Code=53
    /// "Software caused connection abort"` in front of the user, and a Soniox fault put the
    /// provider's own prose there. Both are anti-goal B20. The kit classifies; the app says the
    /// words (`TranscriptionFailureKind+Copy.swift`), exactly as the durable path already does.
    case failed(kind: TranscriptionFailureKind)
}

/// Real-time cloud transcription of the currently-open segment (plan: "real-time streaming of
/// live audio"). It decodes the live frame tap into PCM, streams it to a
/// `StreamingTranscriptionProvider` (e.g. Soniox realtime), and publishes a rolling
/// `LiveTranscriptPreview` — the same preview surface the local chunk-based transcriber uses, so
/// the UI need not care which produced it.
///
/// The injected `enabled` gate is consent + a configured cloud provider. Live preview is a
/// foreground feature (`setForeground`): the socket closes shortly after the app leaves the
/// screen and reopens on the next frames once it is back.
///
/// A SEGMENT IS HEARD BY MANY SESSIONS, and each one's words stay. The socket closes in the
/// background, reconnects after a drop, and reopens on whatever arrives next — often a burst of
/// audio the watch held meanwhile. Each provider stream times its words from ITS first sample,
/// and this used to replace the segment's preview with the newest stream's words, timed as if
/// that stream had started at the top of the recording: the earlier text vanished and the new
/// text was stamped with the recording's start time. Every stream now keeps a map of exactly
/// which frames it consumed (`PcmSampleMap`), its words are placed through that map on the
/// segment's own clock, and the preview is the union of all of them.
///
/// What *cannot* be survived is iOS actually suspending the process, which takes the socket with
/// it. That arrives as a `WebSocketDroppedError` and is treated as an interruption to reconnect
/// through, not as a fault — see the catch in `runSessionLoop`.
public actor CloudLiveTranscriber {
    private let tap: LiveAudioTap
    private let provider: StreamingTranscriptionProvider
    private let enabled: @Sendable () -> Bool
    private let nowMs: @Sendable () -> Int64
    /// Reports live-streaming outcomes so cloud health is visible: `.ok` once a session produces
    /// an update, `.failed` when the socket errors. Without this, a failing live socket silently
    /// falls back to the local preview (as it did before the Soniox audio_format fix).
    private let onOutcome: @Sendable (CloudLiveOutcome) -> Void
    /// How many times a live socket is reconnected after a mid-segment failure before giving up
    /// for that segment. Soniox realtime sees transient timeouts/drops; reconnecting recovers
    /// them without surfacing anything to the user (CloudHealthMonitor debounces the failures).
    private let maxReconnects: Int
    /// Backoff before reconnect attempt N (1-based). Exponential, capped, by default.
    private let reconnectBackoffMs: @Sendable (Int) -> Int64
    private let logFailure: @Sendable (String, Error) -> Void
    /// Records an expected, uneventful thing that happened — a connection the OS took away and
    /// we reopened. Separate from `logFailure` so the detailed log can distinguish "this went
    /// wrong" from "this is what backgrounding looks like".
    private let logNote: @Sendable (String) -> Void
    /// The segment's first sample — what every preview's timings are counted from. Read from the
    /// sidecar in production; nil falls back to the first frame this transcriber saw for the
    /// segment, which is the same thing whenever the socket was there from the start.
    private let segmentFirstSample: @Sendable (String) -> UInt64?
    private let decodePcm:
        @Sendable (LiveAudioEvent.SegmentOpened, AsyncStream<Data>) -> AsyncThrowingStream<Data, Error>
    /// Previews kept beside the open segment's, for recently closed segments still waiting for
    /// their final transcript.
    private let maxEntries: Int
    private let backgroundStopGraceMs: Int64

    public private(set) var previews: [String: LiveTranscriptPreview] = [:]

    private var currentOpenSegment: LiveAudioEvent.SegmentOpened?
    private var activeSegmentId: String?
    private var frameChannel: LiveFrameChannel?
    private var sessionTask: Task<Void, Never>?
    private var activeSession: Session?
    private var activeFrameSamples = 320
    /// Frames sent to the session currently open — the `streamedFrameCountForTesting` counter.
    private var streamedFrameCount = 0
    /// Everything heard of each segment, across every session that streamed it.
    private var heard: [String: SegmentHeard] = [:]
    /// The segment this transcriber is actually carrying text for right now (a session that has
    /// delivered at least one update WITH WORDS IN IT). See `deliveringSegmentId`.
    private var deliveringSegment: String?
    /// When that session last produced words. A socket can stay connected and say nothing for
    /// as long as the provider likes; `deliveringSegmentId` uses this so a mute session stops
    /// counting as delivery instead of silencing the chunk path for the rest of the recording.
    private var lastDeliveryAtMs: Int64 = 0
    /// Live preview only runs for a screen someone is looking at — see `setForeground`.
    private var isForeground = true
    private var backgroundStopTask: Task<Void, Never>?
    /// After a session gives up on a segment, the earliest time a new session may be opened for
    /// THAT segment. Without it, the next frame batch would immediately restart the whole
    /// reconnect cycle — a hot loop of failing sockets for the rest of the recording.
    private var retryGate: (segmentId: String, notBeforeMs: Int64)?

    public init(
        tap: LiveAudioTap,
        provider: StreamingTranscriptionProvider,
        enabled: @escaping @Sendable () -> Bool,
        nowMs: @escaping @Sendable () -> Int64,
        onOutcome: @escaping @Sendable (CloudLiveOutcome) -> Void = { _ in },
        maxReconnects: Int = CloudLiveTranscriber.defaultMaxReconnects,
        reconnectBackoffMs: @escaping @Sendable (Int) -> Int64 = { attempt in
            min(
                CloudLiveTranscriber.baseReconnectDelayMs << (attempt - 1),
                CloudLiveTranscriber.maxReconnectDelayMs)
        },
        logFailure: @escaping @Sendable (String, Error) -> Void = { label, error in
            print("audio-companion: \(label) failed: \(error)")
        },
        logNote: @escaping @Sendable (String) -> Void = { _ in },
        segmentFirstSample: @escaping @Sendable (String) -> UInt64? = { _ in nil },
        maxEntries: Int = 3,
        backgroundStopGraceMs: Int64 = CloudLiveTranscriber.backgroundStopGraceMs,
        decodePcm: @escaping @Sendable (LiveAudioEvent.SegmentOpened, AsyncStream<Data>)
            -> AsyncThrowingStream<Data, Error> = { event, encoded in
                SpeexFrameDecoder(
                    sampleRateHz: event.sampleRateHz,
                    bitRateBps: event.bitRateBps,
                    frameSamples: event.frameSamples
                ).decode(frames: encoded)
            }
    ) {
        self.tap = tap
        self.provider = provider
        self.enabled = enabled
        self.nowMs = nowMs
        self.onOutcome = onOutcome
        self.maxReconnects = maxReconnects
        self.reconnectBackoffMs = reconnectBackoffMs
        self.logFailure = logFailure
        self.logNote = logNote
        self.segmentFirstSample = segmentFirstSample
        self.maxEntries = maxEntries
        self.backgroundStopGraceMs = backgroundStopGraceMs
        self.decodePcm = decodePcm
    }

    /// Starts consuming the tap; cancel the returned task to stop (the Kotlin `start(scope)` Job).
    public func start() -> Task<Void, Never> {
        let events = tap.events()
        return Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    /// The segment whose live text is currently coming off the realtime socket, or nil.
    ///
    /// "Delivering" means a session is running AND it recently produced an update carrying
    /// WORDS — a socket that is merely connected must not silence the chunk-based fallback, or
    /// the preview has a hole in it for as long as the socket stays up.
    ///
    /// Both halves are load-bearing, and both were missing once:
    ///
    /// - Soniox answers a connected socket with token-less frames while nobody is speaking, and
    ///   every received frame yielded an update. So the first such frame — before a single word
    ///   existed — claimed the segment, published an empty preview, and stood the chunk path
    ///   down.
    /// - And a session that delivered once, then went quiet for minutes (a socket the provider
    ///   keeps open but is no longer transcribing on) held that claim forever. Delivery is only
    ///   evidence while it is fresh, so it expires.
    public func deliveringSegmentId() -> String? {
        guard let deliveringSegment else { return nil }
        guard nowMs() - lastDeliveryAtMs <= Self.deliveryStaleMs else { return nil }
        return deliveringSegment
    }

    /// The stored audio of `segmentId` the realtime socket has taken, which the chunk path must
    /// leave alone so the same seconds are never sent to — and billed by — both.
    ///
    /// Per session:
    ///
    /// - while it is fresh — words within `deliveryStaleMs`, or opened that recently and not yet
    ///   given the chance — everything sent to it, including what is queued for the provider and
    ///   not consumed yet;
    /// - once it has gone stale or ended, and only if it ever produced words, what it streamed up
    ///   to the last point it had answered for — the audio it heard. A tail it was sent and never
    ///   answered is handed back, and a socket that never said anything holds nothing back: the
    ///   existing staleness rule, applied to sample ranges.
    ///
    /// Audio no session streamed — stored while the app was in the background, held on the
    /// watch and sent late (`liveFrames`), before a socket opened — is never in here, so the
    /// chunk path transcribes it even while a socket is delivering on the audio that came after.
    public func claim(for segmentId: String) -> SampleRanges {
        guard let segment = heard[segmentId] else { return SampleRanges() }
        var claimed = SampleRanges()
        let now = nowMs()
        for session in segment.sessions {
            // A session that has just opened gets the same benefit of the doubt a delivering one
            // keeps (`deliveryStaleMs`), so the chunk path does not race its first words for the
            // same seconds; one that has said nothing by then has not shown it is transcribing.
            let evidenceAtMs = session.lastWordsAtMs ?? session.startedAtMs
            let fresh = session === activeSession && now - evidenceAtMs <= Self.deliveryStaleMs
            if fresh {
                claimed.formUnion(session.sent)
            } else if session.lastWordsAtMs != nil {
                let streamed = session.attempts.reduce(into: SampleRanges()) {
                    $0.formUnion($1.log.ranges())
                }
                let answered = session.attempts.compactMap { $0.heard.upperBound }.max() ?? 0
                let through = max(session.streamedThroughAtLastWords, answered)
                if let first = streamed.lowerBound, through > first {
                    claimed.formUnion(streamed.clamped(to: first..<through))
                }
            }
        }
        return claimed
    }

    /// Live preview is a FOREGROUND feature, and in the background it is the most expensive thing
    /// this app does.
    ///
    /// While the app holds an audio session to stay resident, a socket left open forwards every
    /// frame the watch sends — about seven a second, all day and all night — to the provider. That
    /// keeps the radio out of its idle state permanently and bills the provider for audio nobody
    /// asked to have transcribed live.
    ///
    /// Nothing is lost by stopping. The audio is already durable on disk; the real transcript comes
    /// from the transcription queue, and on the way back the chunk path transcribes what arrived
    /// in the meantime (none of it is in this socket's `claim`).
    ///
    /// A short grace period, because leaving the app for two seconds and coming back should not
    /// tear down and rebuild a socket that is mid-sentence.
    public func setForeground(_ value: Bool) {
        isForeground = value
        backgroundStopTask?.cancel()
        backgroundStopTask = nil
        guard !value else { return }
        let graceMs = backgroundStopGraceMs
        backgroundStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(graceMs, 0)) * 1_000_000)
            guard !Task.isCancelled else { return }
            await self?.stopForBackground()
        }
    }

    private func stopForBackground() {
        guard !isForeground, activeSegmentId != nil else { return }
        logNote("live cloud socket closed: app backgrounded")
        stopSession()
    }

    private func handle(_ event: LiveAudioEvent) {
        defer { eventsHandled += 1 }
        switch event {
        case .segmentOpened(let opened):
            currentOpenSegment = opened
            maybeStartSession(opened)
        case .framesAppended(let segmentId, let allFrames):
            // Audio the watch held and sent late is not live, and a live socket is the wrong
            // place for it (`liveFrames`): it stays with the chunk path, unclaimed.
            let frames = liveFrames(segmentId: segmentId, allFrames)
            guard !frames.isEmpty else { break }
            if segmentId == currentOpenSegment?.segmentId && activeSegmentId != segmentId {
                if let opened = currentOpenSegment { maybeStartSession(opened) }
            }
            if segmentId == activeSegmentId, let session = activeSession {
                if liveFrom?.segmentId != segmentId { liveFrom = (segmentId, frames[0].sampleIndex) }
                let segment = segmentHeard(segmentId, firstFrame: frames.first?.sampleIndex)
                streamedFrameCount += frames.count
                segment.streamedFrames += frames.count
                let samples = UInt64(activeFrameSamples)
                for frame in frames {
                    session.sent.insert(frame.sampleIndex..<(frame.sampleIndex + samples))
                    segment.lastSentSampleExclusive = max(
                        segment.lastSentSampleExclusive, frame.sampleIndex + samples)
                    frameChannel?.send(sampleIndex: frame.sampleIndex, payload: Data(frame.payload))
                }
            }
        case .segmentClosed(let segmentId):
            if segmentId == currentOpenSegment?.segmentId { currentOpenSegment = nil }
            if segmentId == activeSegmentId { stopSession() }
        }
    }

    /// The frames of a batch recorded close enough to now to be streamed live.
    ///
    /// When the app comes back to the screen the watch sends what it held — minutes of audio,
    /// at several times real time — and the socket reopens on whatever arrives first. Streamed,
    /// that burst would be heard at the provider's pace (a realtime endpoint is built for audio
    /// as it happens), all of it claimed by the socket, so nothing else could help: a five-minute
    /// hold could take five minutes to appear. Left out, it is stored audio no socket streamed,
    /// and the chunk path transcribes it oldest first in minute-long chunks.
    ///
    /// "Close to now" is measured like the waveform's clock (`LiveAudioMonitor`): each batch's
    /// lag is its arrival minus its newest frame's sample time; the smallest lag seen is the live
    /// one (allowing for the watch's clock drift), and a frame more than `lateAudioMs` behind it
    /// is late. A lag beyond `maxLatenessMs` is a different clock, not late audio, and resets
    /// it. Before anything live has been seen, everything counts as live — the old behaviour.
    private func liveFrames(segmentId: String, _ frames: [SegmentFrame]) -> [SegmentFrame] {
        guard let newest = frames.last else { return frames }
        let now = nowMs()
        let rate = Int64(max(currentOpenSegment?.sampleRateHz ?? 16_000, 1))
        func lag(_ frame: SegmentFrame) -> Int64 { now - Int64(frame.sampleIndex) * 1_000 / rate }
        let candidate = lag(newest)
        guard var anchor = liveClock, anchor.segmentId == segmentId else {
            liveClock = (segmentId, candidate, now)
            return frames
        }
        let allowed = anchor.lagMs + max(now - anchor.atMs, 0) / 30
        if candidate <= allowed || candidate - allowed > Self.maxLatenessMs {
            anchor = (segmentId, candidate, now)
            liveClock = anchor
        }
        let limit = anchor.lagMs + max(now - anchor.atMs, 0) / 30 + Self.lateAudioMs
        // Once a frame has been judged live, everything recorded after it is too: the clock moves
        // while a burst arrives, and judging each batch afresh left single frames out of the
        // middle of what the socket was streaming.
        let from = liveFrom?.segmentId == segmentId ? liveFrom?.sample : nil
        return frames.filter { frame in
            if let from, frame.sampleIndex >= from { return true }
            return lag(frame) <= limit
        }
    }

    /// The live lag of the segment being received (see `liveFrames`).
    private var liveClock: (segmentId: String, lagMs: Int64, atMs: Int64)?
    /// Where the audio the current session streams begins. Forgotten when the session ends: the
    /// next session is judged afresh, burst and all.
    private var liveFrom: (segmentId: String, sample: UInt64)?

    private func maybeStartSession(_ event: LiveAudioEvent.SegmentOpened) {
        guard enabled() else { return }
        // No live screen, no live socket. See `setForeground`.
        guard isForeground else { return }
        if activeSegmentId == event.segmentId && frameChannel != nil { return }
        if let gate = retryGate, gate.segmentId == event.segmentId, nowMs() < gate.notBeforeMs {
            return
        }
        stopSession()
        let channel = LiveFrameChannel()
        activeSegmentId = event.segmentId
        activeFrameSamples = event.frameSamples
        streamedFrameCount = 0
        frameChannel = channel
        let segment = segmentHeard(event.segmentId, firstFrame: nil)
        segment.sampleRateHz = event.sampleRateHz
        let session = Session(startedAtMs: nowMs())
        segment.sessions.append(session)
        activeSession = session
        sessionTask = Task { await self.runSessionLoop(event, channel: channel, session: session) }
    }

    private func runSessionLoop(
        _ event: LiveAudioEvent.SegmentOpened, channel: LiveFrameChannel, session: Session
    ) async {
        var attempt = 0
        while true {
            do {
                try await streamSession(event, channel: channel, session: session)
                releaseSession(event.segmentId)
                return
            } catch is CancellationError {
                return
            } catch let error as CloudLiveUnavailable {
                // No key, no consent, or the selected provider has no realtime backend. Not a
                // cloud FAILURE (nothing was reached), so cloud health is left alone — but the
                // session is released so the chunk-based path takes the segment over instead of
                // frames piling up in a channel nobody reads.
                _ = error
                gaveUp(on: event.segmentId, after: Self.unavailableRetryDelayMs)
                return
            } catch {
                if let dropped = error as? WebSocketDroppedError {
                    // The connection we had was taken away: iOS suspending the app, a
                    // Wi-Fi↔cellular handover, the watch's phone leaving the room. None of that
                    // is evidence about Soniox, so it must not reach cloud health — otherwise
                    // pocketing the phone three times raises "Cloud transcription isn't
                    // working" — and none of it is a defect, so it is a note and not an error.
                    // We simply reopen, on the same bounded budget as any other reconnect.
                    logNote(
                        "cloud live transcription: connection interrupted (\(dropped.code)), reconnecting"
                    )
                } else {
                    onOutcome(.failed(kind: Self.failureKind(error)))
                    logFailure("cloud live transcription", error)
                }
                attempt += 1
                // Reconnect only while this segment is still the active one and the user still
                // wants live cloud transcription; otherwise give up (the banner, if the failure
                // streak crossed the threshold, has already surfaced it).
                if attempt > maxReconnects || !enabled() || activeSegmentId != event.segmentId {
                    gaveUp(on: event.segmentId, after: Self.gaveUpRetryDelayMs)
                    return
                }
                do {
                    let delayMs = max(reconnectBackoffMs(attempt), 0)
                    try await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                } catch {
                    releaseSession(event.segmentId)
                    return
                }
            }
        }
    }

    /// One provider stream. A reconnect within a session is a new stream over the same frame
    /// queue, so it gets its own consumption map: its timings start again from zero.
    private func streamSession(
        _ event: LiveAudioEvent.SegmentOpened, channel: LiveFrameChannel, session: Session
    ) async throws {
        guard await provider.isAvailable() else { throw CloudLiveUnavailable() }
        let log = ConsumptionLog(frameSamples: event.frameSamples)
        let attempt = Attempt(log: log)
        session.attempts.append(attempt)
        let pcm = decodePcm(event, channel.stream(recordingInto: log))
        var reportedOk = false
        for try await update in provider.transcribeStream(pcm: pcm, sampleRateHz: event.sampleRateHz) {
            if !reportedOk {
                onOutcome(.ok())
                reportedOk = true
            }
            apply(update, segmentId: event.segmentId, session: session, attempt: attempt)
        }
    }

    /// Folds one provider update into the segment's text and coverage.
    ///
    /// Words, or nothing happened here: an update with no text is proof the socket is up (which
    /// `onOutcome` has already reported) and, at most, that the provider has finished with more
    /// of the audio. It never claims the segment and never publishes an empty preview over a
    /// real one — a session that has not transcribed a syllable must not silence the chunk path.
    private func apply(
        _ update: StreamingTranscriptUpdate, segmentId: String, session: Session, attempt: Attempt
    ) {
        guard let segment = heard[segmentId] else { return }
        let rate = max(segment.sampleRateHz, 1)
        let map = attempt.log.map()
        func pcmSample(_ ms: Int64) -> UInt64 { UInt64(max(ms, 0)) * UInt64(rate) / 1_000 }
        let hasWords = !update.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // What the provider has answered for: its own word if it gives one, else as far as its
        // finished words reach, else (no timings at all) everything it has been given.
        let answeredPcm: UInt64?
        if let processed = update.audioProcessedMs {
            answeredPcm = pcmSample(processed)
        } else if let end = update.segments.map(\.endMs).max() {
            answeredPcm = pcmSample(end)
        } else if hasWords {
            answeredPcm = map.pcmCount
        } else {
            answeredPcm = nil
        }
        if let answeredPcm {
            attempt.heard.formUnion(map.ranges(throughPcmSample: min(answeredPcm, map.pcmCount)))
        }

        if hasWords {
            let base = segment.base ?? map.firstSample ?? 0
            func wall(_ ms: Int64) -> Int64 {
                let sample = map.sampleIndex(atPcmSample: pcmSample(ms)) ?? base
                return LiveTranscriptPreview.wallMs(sample, base: base, rate: rate)
            }
            if update.segments.isEmpty {
                // No timings from this provider: the stream's text is placed over the audio it
                // has answered for, as one span, rather than left with no place at all — an
                // unplaced preview cannot sit beside the chunk path's timed text without one of
                // them disappearing.
                let first = map.firstSample ?? base
                let end = attempt.heard.upperBound ?? first
                attempt.segments = [
                    TranscriptSegment(
                        text: update.displayText,
                        startMs: LiveTranscriptPreview.wallMs(first, base: base, rate: rate),
                        endMs: LiveTranscriptPreview.wallMs(end, base: base, rate: rate))
                ]
            } else {
                attempt.segments = update.segments.map {
                    let start = wall($0.startMs)
                    return TranscriptSegment(
                        text: $0.text, startMs: start, endMs: max(wall($0.endMs), start),
                        speaker: $0.speaker, confidence: $0.confidence,
                        minConfidence: $0.minConfidence)
                }
            }
            attempt.text = update.displayText
            deliveringSegment = segmentId
            lastDeliveryAtMs = nowMs()
            session.lastWordsAtMs = lastDeliveryAtMs
            session.streamedThroughAtLastWords = max(
                session.streamedThroughAtLastWords, map.allRanges.upperBound ?? 0)
        }
        // A wordless update still moves what has been heard, but only on a segment that already
        // has words to show: a preview is never published empty.
        guard segment.hasWords else { return }
        segment.updatedAtMs = nowMs()
        previews[segmentId] = segment.preview(segmentId: segmentId, providerId: provider.id)
    }

    private func segmentHeard(_ segmentId: String, firstFrame: UInt64?) -> SegmentHeard {
        let segment = heard[segmentId] ?? {
            let created = SegmentHeard(updatedAtMs: nowMs())
            heard[segmentId] = created
            return created
        }()
        if segment.base == nil {
            segment.base = segmentFirstSample(segmentId) ?? firstFrame
        }
        return segment
    }

    private func stopSession() {
        liveFrom = nil
        frameChannel?.close()
        frameChannel = nil
        sessionTask?.cancel()
        sessionTask = nil
        activeSegmentId = nil
        activeSession = nil
        deliveringSegment = nil
        lastDeliveryAtMs = 0
    }

    /// Gives up on a segment: release the session so the chunk-based path takes over, and hold
    /// a retry gate so the next frame batch does not immediately restart the same failure.
    private func gaveUp(on segmentId: String, after delayMs: Int64) {
        retryGate = (segmentId: segmentId, notBeforeMs: nowMs() + delayMs)
        releaseSession(segmentId)
    }

    /// Ends a session from inside its own task: same teardown as `stopSession` minus cancelling
    /// the task we are running on. Load-bearing — without it a session that gave up leaves
    /// `activeSegmentId` pinned, so every later frame is appended to a channel nobody reads and
    /// the chunk-based fallback never learns it owns the segment again.
    private func releaseSession(_ segmentId: String) {
        guard activeSegmentId == segmentId else { return }
        liveFrom = nil
        frameChannel?.close()
        frameChannel = nil
        sessionTask = nil
        activeSegmentId = nil
        activeSession = nil
        deliveringSegment = nil
        lastDeliveryAtMs = 0
    }

    /// Drops a segment's live preview once a durable transcript that covers it as it now stands
    /// supersedes it. The open segment's is never dropped — nothing in the store describes more
    /// than a prefix of a recording still being made (`SegmentMeta.hasCurrentTranscript`).
    public func prune(hasDurableTranscript: @Sendable (String) -> Bool) {
        let keep: Set<String> = Set([activeSegmentId, currentOpenSegment?.segmentId].compactMap { $0 })
        var kept = heard.filter { keep.contains($0.key) || !hasDurableTranscript($0.key) }
        // Bounded like the chunk path's: the open segment plus a few just closed.
        let others = kept.filter { !keep.contains($0.key) }
            .sorted { $0.value.updatedAtMs > $1.value.updatedAtMs }
        for (segmentId, _) in others.dropFirst(maxEntries) { kept.removeValue(forKey: segmentId) }
        if kept.count != heard.count { heard = kept }
        let nextPreviews = previews.filter { kept[$0.key] != nil }
        if nextPreviews.count != previews.count { previews = nextPreviews }
    }

    /// What a live-socket failure means, in the one vocabulary every surface reports through.
    ///
    /// Routed via `storedFailureMessage` so a live failure classifies identically to the same
    /// failure on the durable path — a 401 from the socket and a 401 from the batch upload say
    /// the same sentence, because they go through the same matcher.
    static func failureKind(_ error: Error) -> TranscriptionFailureKind {
        TranscriptionFailureKind.classify(storedFailureMessage(error))
    }

    // Test-only visibility into the receive-side counters (mirrors what the KMP tests observed
    // through virtual-time scheduling).
    internal func streamedFrameCountForTesting() -> Int { streamedFrameCount }
    internal func activeSegmentIdForTesting() -> String? { activeSegmentId }
    internal func eventsHandledForTesting() -> Int { eventsHandled }
    private var eventsHandled = 0

    public static let defaultMaxReconnects = 4
    public static let baseReconnectDelayMs: Int64 = 1_000
    public static let maxReconnectDelayMs: Int64 = 15_000
    /// No key/consent: nothing to reach, so wait a while before touching the keychain again.
    static let unavailableRetryDelayMs: Int64 = 30_000
    /// The reconnect budget is spent; the chunk path owns the segment until this elapses.
    static let gaveUpRetryDelayMs: Int64 = 60_000
    /// How long a delivered update keeps the socket's claim on the open segment. Generous on
    /// purpose: a quiet room costs nothing (no audio arrives, so the chunk path has nothing to
    /// do either), and the socket reclaims the segment on its next words.
    static let deliveryStaleMs: Int64 = 30_000

    /// How far behind the live edge a frame may be recorded and still go to the socket. Generous
    /// against BLE jitter and the end of a short catch-up; far short of a held minute.
    static let lateAudioMs: Int64 = 15_000
    /// Longer than the watch ever holds audio (five minutes) plus a slow drain.
    static let maxLatenessMs: Int64 = 6 * 60_000

    /// How long a backgrounded socket is kept before closing, so a glance away and back does not
    /// thrash it.
    public static let backgroundStopGraceMs: Int64 = 10_000
}

// MARK: - What one segment has heard

/// Every session's words and coverage for one segment. Actor-confined to the transcriber.
private final class SegmentHeard {
    var base: UInt64?
    var sampleRateHz = 16_000
    var sessions: [Session] = []
    var streamedFrames = 0
    var lastSentSampleExclusive: UInt64 = 0
    var updatedAtMs: Int64

    init(updatedAtMs: Int64) { self.updatedAtMs = updatedAtMs }

    var attempts: [Attempt] { sessions.flatMap(\.attempts) }
    var hasWords: Bool { attempts.contains { !$0.text.isEmpty } }

    func preview(segmentId: String, providerId: String) -> LiveTranscriptPreview {
        let withWords = attempts.filter { !$0.text.isEmpty }
        let segments = withWords.flatMap(\.segments).sorted { $0.startMs < $1.startMs }
        // Each stream's text in the order it was said, not the order the streams opened in.
        let text = withWords
            .sorted { ($0.segments.first?.startMs ?? 0) < ($1.segments.first?.startMs ?? 0) }
            .map(\.text)
            .joined(separator: " ")
        let coverage = attempts.reduce(into: SampleRanges()) { $0.formUnion($1.heard) }
        return LiveTranscriptPreview(
            segmentId: segmentId,
            text: text,
            segments: segments,
            transcribedFrameCount: streamedFrames,
            lastSampleIndexExclusive: lastSentSampleExclusive,
            updatedAtMs: updatedAtMs,
            providerId: providerId,
            coverage: coverage,
            firstSampleIndex: base,
            sampleRateHz: sampleRateHz)
    }
}

/// One socket session: opened on a segment, closed by backgrounding, a close, or giving up.
private final class Session {
    let startedAtMs: Int64
    /// Frames handed to this session's queue, consumed or not.
    var sent = SampleRanges()

    init(startedAtMs: Int64) { self.startedAtMs = startedAtMs }
    var attempts: [Attempt] = []
    var lastWordsAtMs: Int64?
    /// How far its streams had consumed when it last produced words.
    var streamedThroughAtLastWords: UInt64 = 0
}

/// One provider stream inside a session.
private final class Attempt {
    let log: ConsumptionLog
    var segments: [TranscriptSegment] = []
    var text = ""
    var heard = SampleRanges()

    init(log: ConsumptionLog) { self.log = log }
}

/// The frames one provider stream actually consumed, recorded as the decoder pulls them — on the
/// decoder's task, hence the lock.
final class ConsumptionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleMap = PcmSampleMap()
    private let frameSamples: Int

    init(frameSamples: Int) { self.frameSamples = frameSamples }

    func record(sampleIndex: UInt64) {
        lock.withLock { sampleMap.append(sampleIndex: sampleIndex, samples: frameSamples) }
    }

    func map() -> PcmSampleMap { lock.withLock { sampleMap } }
    func ranges() -> SampleRanges { lock.withLock { sampleMap.allRanges } }
}

/// The realtime backend is not configured (no key, no consent). Distinct from a failure: nothing
/// was reached, so it must not be reported as cloud health trouble.
private struct CloudLiveUnavailable: Error {}

/// Unbounded FIFO of encoded frames feeding one live session (the Kotlin
/// `Channel<ByteArray>(UNLIMITED)`). Reconnects re-consume from the current position via a
/// fresh `stream()` over the same FIFO; frames consumed by a failed session are gone, matching
/// the KMP channel semantics.
final class LiveFrameChannel: @unchecked Sendable {
    private struct Frame {
        let sampleIndex: UInt64
        let payload: Data
    }

    private let lock = NSLock()
    private var buffer: [Frame] = []
    private var closed = false
    private var waiter: CheckedContinuation<Frame?, Never>?

    func send(sampleIndex: UInt64, payload: Data) {
        let frame = Frame(sampleIndex: sampleIndex, payload: payload)
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: frame)
            return
        }
        buffer.append(frame)
        lock.unlock()
    }

    func close() {
        lock.lock()
        closed = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }

    private func next() async -> Frame? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Frame?, Never>) in
            lock.lock()
            // A reconnect abandons the previous `stream()` mid-wait. Finish that consumer
            // instead of overwriting its continuation, which leaks it ("SWIFT TASK CONTINUATION
            // MISUSE" in the reconnect tests) and strands the task awaiting it.
            if let stale = waiter {
                waiter = nil
                lock.unlock()
                stale.resume(returning: nil)
                lock.lock()
            }
            if !buffer.isEmpty {
                let first = buffer.removeFirst()
                lock.unlock()
                continuation.resume(returning: first)
                return
            }
            if closed {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }

    /// A fresh view over the remaining FIFO contents. One consumer at a time. Every frame it
    /// hands on is recorded in `log` first, so the stream's timings can be mapped back to the
    /// samples they came from.
    func stream(recordingInto log: ConsumptionLog) -> AsyncStream<Data> {
        AsyncStream(unfolding: {
            guard let frame = await self.next() else { return nil }
            log.record(sampleIndex: frame.sampleIndex)
            return frame.payload
        })
    }
}
