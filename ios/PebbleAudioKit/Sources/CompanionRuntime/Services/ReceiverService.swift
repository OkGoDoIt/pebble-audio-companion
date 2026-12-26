import AppDB
import Foundation
import LiveAudio
import Receiver
import SegmentStore
import WireProtocol

// The receive half of the runtime (plan Part 4.6, "Keep"). Owns the GATT link, the session, the
// durable sink chain, and the capture-intent tri-state — and nothing about transcription or AI.
//
// Sink chain (outermost first):
//   LossObservingSink  → Q9 evaluation + coverage-snapshot triggers + pipeline wakeups
//     TeeSegmentSink   → live waveform / live-cloud fan-out (only ACCEPTED frames)
//       SegmentStore   → durable .spxlog + meta.json

/// Decorator that observes the durable sink so the runtime learns about gaps and segment
/// boundaries without the session or the store knowing anything about notifications.
///
/// Every hook runs AFTER the downstream call returns, so nothing is observed before it is
/// durable — the ordering the receiver's whole durability story rests on.
final class LossObservingSink: SegmentSink, @unchecked Sendable {
    private let downstream: any SegmentSink
    private let openSegmentId: @Sendable () async -> String?
    private let onGapPersisted: @Sendable (String, GapRecord) async -> Void
    private let onSegmentOpened: @Sendable (String) async -> Void
    private let onSegmentClosed: @Sendable (String) async -> Void

    init(
        downstream: any SegmentSink,
        openSegmentId: @escaping @Sendable () async -> String?,
        onGapPersisted: @escaping @Sendable (String, GapRecord) async -> Void = { _, _ in },
        onSegmentOpened: @escaping @Sendable (String) async -> Void = { _ in },
        onSegmentClosed: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
        self.downstream = downstream
        self.openSegmentId = openSegmentId
        self.onGapPersisted = onGapPersisted
        self.onSegmentOpened = onSegmentOpened
        self.onSegmentClosed = onSegmentClosed
    }

    @discardableResult
    func openSegment(
        start: StreamStart, receivedAtMs: Int64, provenance: DurableSegmentProvenance?
    ) async throws -> StreamContinuation? {
        // LOAD-BEARING return, like `flush` below: answering nil here would tell the session a
        // resumed stream has nothing stored, and reopen the unrecorded hole at every reconnect.
        let continuation = try await downstream.openSegment(
            start: start, receivedAtMs: receivedAtMs, provenance: provenance
        )
        if let id = await openSegmentId() { await onSegmentOpened(id) }
        return continuation
    }

    func appendFrames(streamId: UInt32, frames: [SegmentFrame]) async throws -> [SegmentFrame] {
        try await downstream.appendFrames(streamId: streamId, frames: frames)
    }

    func noteStreamTime(streamId: UInt32, sampleIndex: UInt64, wallMs: Int64) async throws {
        try await downstream.noteStreamTime(
            streamId: streamId, sampleIndex: sampleIndex, wallMs: wallMs)
    }

    func recordGap(streamId: UInt32, gap: GapRecord) async throws {
        // Durability first, always: the gap is evaluated only once it is on disk.
        try await downstream.recordGap(streamId: streamId, gap: gap)
        if let id = await openSegmentId() { await onGapPersisted(id, gap) }
    }

    /// LOAD-BEARING forward. Without it this decorator would silently inherit the protocol's
    /// no-op default, the store would never be flushed before a CHECKPOINT, and we would be
    /// telling the watch to free audio that is only in the page cache.
    func flush() async throws {
        try await downstream.flush()
    }

    func closeSegment(reason: SegmentCloseReason) async throws {
        // Capture the id BEFORE the close: afterwards there is no open segment to ask about.
        let closing = await openSegmentId()
        try await downstream.closeSegment(reason: reason)
        if let closing { await onSegmentClosed(closing) }
    }
}

/// What keeps a backgrounded app able to receive from the watch.
public enum BackgroundWake: Sendable, Equatable {
    /// Bluetooth alone. Every notification from the watch wakes the app and buys it runtime, so
    /// while audio arrives the app is awake, and while the watch has nothing to send the app —
    /// and the phone — may sleep. The default since 2026-12-10.
    ///
    /// What that day's measurements showed: with the silent audio session held the phone never
    /// slept at all (a battery sample every 20 s for three days, about half a watt with the
    /// screen off), the audio codec alone cost 250–750 mWh a day, and `audiomxd` was the
    /// largest CPU consumer on the phone — none of it visible to the app's own CPU meter. And
    /// on 2026-12-06 another app held the audio session for 74 minutes while the watch
    /// streamed: every minute arrived, nothing was lost.
    case bluetooth
    /// Also hold the silent audio session for as long as the watch streams, and ping the watch
    /// on the timer in every state. What the app did before; kept so that going back is one
    /// argument at the composition root if a field report ever calls for it.
    case audioSession
}

/// Owns the receiver session and the user's capture intent.
public actor ReceiverService {
    private let link: any AudioGattLink
    private let store: SegmentStore
    private let resumeStore: any ReceiverResumeStore
    private let pauseJournal: PauseJournal?
    private let clock: RuntimeClock
    private let log: RuntimeLog

    private let session: AudioReceiverSession
    private let intentBox: IntentBox
    private let enableRequestArmed: ArmedFlag
    private let deliveryHoldPolicy: DeliveryHoldPolicy
    private let onCoverageTrigger: @Sendable (CoverageSnapshotTrigger) async -> Void
    /// The silent audio session that keeps the process out of iOS's suspended state — see
    /// `BackgroundResidency`. Held through startup always, and for the stream only under
    /// `BackgroundWake.audioSession`. Optional so the host tests and command-line tools build
    /// without an audio stack.
    private let residency: BackgroundResidency?
    private let backgroundWake: BackgroundWake

    private var sessionTask: Task<Void, Never>?
    /// `start()` was asked for a session; it begins the moment the store is recovered.
    private var sessionWanted = false
    /// Whether `SegmentStore.recover()` has run. The session must not open a segment before it:
    /// `recover()` closes any segment it finds open as interrupted, so a session that raced ahead
    /// of recovery would have its first live segment cut from under it. The gate lets every
    /// caller `start()` the receiver as early as it likes (foreground entry, restoration) and
    /// leaves the ordering to the runtime, which flips this once, after recovery.
    private var storeRecovered: Bool
    /// Watches the session state so residency tracks the watch's stream.
    private var residencyFollower: Task<Void, Never>?
    /// Fires the "watch turned background audio off" notice once per entry into that state.
    private var watchOffFollower: Task<Void, Never>?
    private var watchOffNoticed = false
    private let lossEvaluator: LossEventEvaluator?
    /// Invalidates a pending residency release when the stream comes back first.
    private var residencyGeneration: UInt64 = 0

    /// How long residency is kept after the stream stops. Tearing the audio session down and
    /// rebuilding it is not free, and a stream that pauses for two seconds — a reconnect, a
    /// segment rotation — would otherwise thrash it. Short enough that an idle night spends
    /// nothing.
    private static let residencyGraceMs: Int64 = 20_000

    public init(
        link: any AudioGattLink,
        store: SegmentStore,
        retention: RetentionManager,
        resumeStore: any ReceiverResumeStore,
        config: ReceiverConfig,
        clock: RuntimeClock,
        initialIntent: CaptureIntent = .off,
        liveMonitor: LiveAudioMonitor? = nil,
        liveAudioTap: LiveAudioTap? = nil,
        pauseJournal: PauseJournal? = nil,
        lossEvaluator: LossEventEvaluator? = nil,
        residency: BackgroundResidency? = nil,
        backgroundWake: BackgroundWake = .bluetooth,
        stayAwake: @escaping @Sendable () -> Bool = { false },
        onStoreEvent: @escaping @Sendable () -> Void = {},
        onCoverageTrigger: @escaping @Sendable (CoverageSnapshotTrigger) async -> Void = { _ in },
        log: RuntimeLog = .silent,
        sessionLog: ReceiverLog = .silent,
        sessionWaitsForStoreRecovery: Bool = false
    ) {
        let intent = IntentBox()
        intent.set(initialIntent)
        let armed = ArmedFlag()
        let holdPolicy = DeliveryHoldPolicy()
        self.deliveryHoldPolicy = holdPolicy
        self.storeRecovered = !sessionWaitsForStoreRecovery
        self.lossEvaluator = lossEvaluator

        self.link = link
        self.store = store
        self.resumeStore = resumeStore
        self.pauseJournal = pauseJournal
        self.clock = clock
        self.log = log
        self.intentBox = intent
        self.enableRequestArmed = armed
        self.onCoverageTrigger = onCoverageTrigger
        self.residency = residency
        self.backgroundWake = backgroundWake

        // Sink chain, innermost first.
        let watch = config.watch
        let durable: any SegmentSink
        if let liveMonitor {
            durable = TeeSegmentSink(
                store: store,
                watch: watch,
                monitor: liveMonitor,
                nowMs: { clock.nowMs },
                tap: liveAudioTap,
                onSegmentClosed: onStoreEvent
            )
        } else {
            durable = store.sink(for: watch)
        }

        let observed = LossObservingSink(
            downstream: durable,
            openSegmentId: { await store.openSegmentId(of: watch) },
            onGapPersisted: { segmentId, gap in
                guard let lossEvaluator, let meta = await store.readMeta(segmentId) else { return }
                _ = await lossEvaluator.gapPersisted(
                    meta: meta,
                    gap: GapMeta.from(gap),
                    isSegmentOpen: true,
                    nowMs: clock.nowMs
                )
            },
            onSegmentOpened: { _ in await onCoverageTrigger(.manual) },
            onSegmentClosed: { segmentId in
                // Release the B21-deferred loss candidate now that the segment is terminal.
                if let lossEvaluator {
                    _ = await lossEvaluator.segmentClosed(
                        segmentId: segmentId, nowMs: clock.nowMs
                    )
                }
                onStoreEvent()
                await onCoverageTrigger(.segmentClosed)
            }
        )

        self.session = AudioReceiverSession(
            link: link,
            sink: observed,
            policy: retention,
            resumeStore: resumeStore,
            config: config,
            clock: clock,
            captureIntent: { intent.value },
            stayAwake: { backgroundWake == .audioSession || stayAwake() },
            deliveryHold: { holdPolicy.choose() },
            consumeEnableRequestPermission: { armed.consume() },
            phoneMediaProbe: { PhoneMediaProbe.read() },
            log: sessionLog
        )
    }

    // --- published state ---------------------------------------------------------------------

    public nonisolated var state: StateSubject<ReceiverSessionState> { session.state }
    public nonisolated var watchServiceState: StateSubject<Int?> { session.watchServiceState }
    /// What still backs the `.streaming` latch. Read by the status layer so "Recording" is a
    /// weighed claim rather than a flag nobody rechecks — see `Receiver.StreamEvidence`.
    public nonisolated var streamEvidence: StateSubject<StreamEvidence> { session.streamEvidence }
    public nonisolated var watchInfo: StateSubject<InfoSnapshot?> { session.watchInfo }
    /// Frames the watch sent that this app had no stream to put them in. Non-zero means the two
    /// sides disagreed about whether a stream existed, and that audio was lost on this side.
    public nonisolated var orphanedFrameCount: StateSubject<Int> { session.orphanedFrameCount }
    /// The last `ERROR` the watch sent. Read by the status/diagnostics layer through
    /// `WatchLinkFault`: without it a de-authorized receiver loops connect → authorize → resync
    /// forever behind the word "Connecting…", with nothing anywhere to say why.
    public nonisolated var lastProtocolError: StateSubject<ErrorMessage?> {
        session.lastProtocolError
    }
    /// The version the watch granted at authorization (nil until one is). Diagnostics only.
    public nonisolated var grantedProtoVersion: StateSubject<Int?> { session.grantedProtoVersion }
    /// The bound watch's advertised name, straight from the link. Nil until one has been seen.
    public nonisolated var deviceName: StateSubject<String?> { link.deviceName }
    /// The watch's own battery level, from its Battery Service. Nil until one has been read.
    public nonisolated var watchBatteryPercent: StateSubject<Int?> { link.watchBatteryPercent }
    /// The watch's exact firmware build, from its Device Information Service. Nil until read.
    public nonisolated var watchFirmwareRevision: StateSubject<String?> {
        link.watchFirmwareRevision
    }
    /// Which watch it is, from what it has said about itself. Nothing known until it has.
    public nonisolated var watchHardware: StateSubject<WatchHardware> { link.watchHardware }
    /// Control messages the session has written to the watch. Telemetry for the heartbeat.
    public nonisolated var outboundControlCount: StateSubject<Int> { session.outboundControlCount }
    public nonisolated var captureIntent: CaptureIntent { intentBox.value }
    public nonisolated var isRunning: Bool { intentBox.running }
    /// Restoration relaunch flag — see `applyLaunchedInBackground()`.
    public nonisolated var launchedInBackground: Bool { intentBox.launchedInBackground }

    // --- Muse gadget setup relay (see `MuseGadgetService`) --------------------------------------

    public func sendMuseSetup(
        _ build: @escaping @Sendable (Int) -> [UInt8]
    ) async -> AudioReceiverSession.MuseSetupReply {
        await session.sendMuseSetup(build)
    }

    public func sendControlRequest(
        _ build: @escaping @Sendable (Int) -> [UInt8]
    ) async -> AudioReceiverSession.MuseSetupReply {
        await session.sendControlRequest(build)
    }

    public func setAssistantHandler(
        _ handler: (@Sendable (AudioReceiverSession.AssistantInbound) -> Void)?
    ) async {
        await session.setAssistantHandler(handler)
    }

    public func setMomentHandler(
        _ handler: (@Sendable (AudioReceiverSession.MarkedMoment) async -> Bool)?
    ) async {
        await session.setMomentHandler(handler)
    }

    public func setMuseSetupHandler(
        _ handler: (@Sendable (AudioReceiverSession.MuseSetupInbound) -> Void)?
    ) async {
        await session.setMuseSetupHandler(handler)
    }

    // --- lifecycle ---------------------------------------------------------------------------

    /// Starts the session. Idempotent: repeated calls (foreground entry, restoration relaunch,
    /// a Start tap) never stack sessions.
    ///
    /// Dials the link too. The session only OBSERVES `link.connectionState`; it never dials. So
    /// before this, the ONLY things that ever brought the radio up were explicit user gestures
    /// (Start, Reconnect, onboarding) — meaning an app relaunched by iOS with capture intent
    /// already `.active` sat there observing a link nobody had asked to connect, indefinitely,
    /// while the status card said recording. `connect()` is idempotent, returns immediately when a
    /// link is up or in progress, and cannot prompt the watch: only `armWatchEnableRequest()` can
    /// do that (plan 4.2).
    public func start() {
        // BEFORE dialling. Residency is what stops iOS suspending us between Core Bluetooth
        // wakes, and a suspended app cannot answer the watch's 15 s liveness watchdog — the watch
        // then stops its microphone. Taking it first means the very first reconnect of a launch is
        // already protected.
        syncResidency()
        startResidencyFollower()
        startWatchOffFollower()
        link.connect()
        sessionWanted = true
        startSessionIfReady()
    }

    /// The watch saying "disabled" while the person wants recording is the one link state the
    /// app cannot fix by itself: the watch stood down after a fault loop, or someone turned it
    /// off on the wrist. Re-authorizing (which the session keeps doing) can never succeed, so
    /// the person has to be told, once, the moment it happens — not discover it hours later.
    private func startWatchOffFollower() {
        guard watchOffFollower == nil else { return }
        let states = session.state.stream()
        watchOffFollower = Task { [weak self] in
            for await state in states {
                guard let self else { return }
                await self.noteWatchOff(state)
            }
        }
    }

    private func noteWatchOff(_ state: ReceiverSessionState) async {
        guard state.deniedStatus == .deniedDisabled else {
            if state.isStreaming || state == .authorized { watchOffNoticed = false }
            return
        }
        guard !watchOffNoticed, intentBox.value == .active else { return }
        watchOffNoticed = true
        log.write(
            "watch reports background audio OFF while recording is wanted — it stood down or was "
                + "turned off on the wrist; only a Start tap (or the watch) turns it back on")
        await lossEvaluator?.watchTurnedCaptureOff()
    }

    /// The runtime's statement that `SegmentStore.recover()` has run. A `start()` that arrived
    /// earlier begins its session now; later ones begin immediately.
    public func markStoreRecovered() {
        storeRecovered = true
        startSessionIfReady()
        // Hands the startup hold (`holdResidencyThroughStartup`) back to the stream rule: kept if
        // the session is already streaming, otherwise released after the usual grace — long
        // enough for the STREAM_START that follows authorization within a second or two.
        syncResidency()
    }

    /// Holds residency from process start until the stream rule can take over.
    ///
    /// The one exception to "residency follows the stream" (`syncResidency`), and a bounded one.
    /// Recovery runs BEFORE the receiver, and on a headless launch nothing else keeps the process
    /// awake while it does: there is no stream until the receiver starts, and the ~10 s Core
    /// Bluetooth wake budget is refreshed only by notifications — which stop the moment the watch
    /// has nothing to send. On 2026-09-15 iOS suspended a restoration relaunch mid-recovery for
    /// fifteen minutes (the watch was rebooting, so no notification came to wake us) and the
    /// flight recorder read it as a 1,047 s recovery; the 63 s and 51 s launches in the same week
    /// were the same shape. Capture being active is the evidence the relaunch itself rests on —
    /// we died streaming, or iOS woke us for the watch — so that is what the hold is taken on.
    /// `markStoreRecovered` then re-syncs against the real session state, which keeps the hold
    /// while streaming and otherwise schedules the ordinary grace release.
    ///
    /// `nonisolated`, and synchronous: activating the audio session took 1.6 s on the phone on
    /// 2026-09-16, and on the actor that would have queued `markStoreRecovered` — the session
    /// start — behind it. `BackgroundResidency` is thread-safe, and the only actor state the
    /// stream rule touches (`residencyGeneration`) has no pending release to invalidate this
    /// early in a launch. The runtime calls this from a detached task.
    public nonisolated func holdResidencyThroughStartup() {
        guard intentBox.value == .active, let residency else { return }
        residency.setWanted(true)
    }

    private func startSessionIfReady() {
        guard sessionWanted, storeRecovered, sessionTask == nil else { return }
        intentBox.running = true
        sessionTask = session.start()
    }

    /// Brings the radio up without starting the session.
    ///
    /// Split out of `start()` for launch ordering: the GATT dance (connect, discover services and
    /// characteristics, subscribe, authorize) is seconds of round trips that depend on nothing on
    /// disk, while the session cannot start until `SegmentStore.recover()` has run. Dialling first
    /// overlaps the two. `connect()` is idempotent and never prompts the watch, so the later
    /// `start()` finds the link already up or in progress and leaves it alone.
    public nonisolated func dialLink() {
        // Deliberately does NOT take residency: dialling is radio work, and nothing is streaming
        // yet. `syncResidency` takes it when the watch actually starts sending.
        link.connect()
    }

    /// Under `BackgroundWake.audioSession`, residency follows THE WATCH'S STREAM, not the user's
    /// intent. (Under `.bluetooth`, the default, the stream holds no residency at all — see
    /// `BackgroundWake` — and what follows is the history of the rule that mode keeps.)
    ///
    /// The first version keyed this off `intent == .active`, and a night of real logs showed what
    /// that costs: 152 consecutive minutes holding an audio session, keeping the process awake and
    /// the audio hardware powered, while `audio=never` — the watch was paused (its own power-save
    /// mute, a low battery, a policy pause) and had nothing to send. The phone stayed up all night
    /// for a watch that was asleep. That is most of the battery complaint.
    ///
    /// Streaming is the right trigger because it is exactly the condition the residency exists to
    /// serve. The watch's 15 s receiver-liveness watchdog runs ONLY in its Streaming state
    /// (`prv_check_receiver_liveness_locked` returns early otherwise), so when the watch is not
    /// streaming there is no deadline to meet and being suspended costs nothing. And getting back
    /// is free: every way the watch resumes — STREAM_START, a STATE_CHANGED push, a silence probe —
    /// is a BLE notification, and a notification is precisely what wakes a suspended
    /// `bluetooth-central` app. We take residency inside that wake, before the watch's watchdog
    /// window has meaningfully elapsed.
    private func syncResidency() {
        if streamWantsResidency {
            residencyGeneration &+= 1
            residency?.setWanted(true)
        } else {
            scheduleResidencyRelease()
        }
    }

    /// Only under `BackgroundWake.audioSession`; with Bluetooth alone the stream never asks for
    /// the audio session, and the startup hold is let go by the release below.
    private var streamWantsResidency: Bool {
        backgroundWake == .audioSession && intentBox.value == .active
            && session.state.value.isStreaming
    }

    /// Lets go a little after the stream stops, not the instant it does.
    ///
    /// Tearing the audio session down and rebuilding it is not free, and a stream that stops for
    /// two seconds — a reconnect, a segment rotation, a brief drop — would otherwise thrash it.
    /// The grace window is short enough that an idle night still spends nothing.
    private func scheduleResidencyRelease() {
        guard residency != nil else { return }
        residencyGeneration &+= 1
        let generation = residencyGeneration
        // On the INJECTED clock, like every other delay in the receiver: tests drive it on
        // virtual time instead of waiting twenty real seconds.
        let clock = self.clock
        Task { [weak self] in
            try? await clock.sleep(ms: Self.residencyGraceMs)
            guard let self else { return }
            await self.releaseResidencyIfStillIdle(generation)
        }
    }

    private func releaseResidencyIfStillIdle(_ generation: UInt64) {
        guard generation == residencyGeneration else { return }
        guard !streamWantsResidency else { return }
        residency?.setWanted(false)
    }

    /// Follows the session's own state so residency tracks the stream without every caller having
    /// to remember to ask.
    private func startResidencyFollower() {
        guard residencyFollower == nil, residency != nil else { return }
        let states = session.state.stream()
        residencyFollower = Task { [weak self] in
            for await _ in states {
                guard let self else { return }
                await self.syncResidencyFromFollower()
            }
        }
    }

    private func syncResidencyFromFollower() {
        syncResidency()
    }

    /// What residency the process actually holds, for Diagnostics. `.failed` here is the difference
    /// between "recording in the background" and "recording only while you are looking at it".
    public nonisolated var residencyState: StateSubject<BackgroundResidency.State>? {
        residency?.state
    }

    /// Re-asserts the audio session after segment playback reconfigured it. Called on foreground
    /// entry, where any playback has ended.
    /// Returns false when the re-assert was skipped because playback holds the session.
    @discardableResult
    public nonisolated func reassertResidencyAfterPlayback() -> Bool {
        // While a recording is actually playing the shared session belongs to playback; flipping
        // it to the mixable residency category under the running engine would end the playback
        // the user is listening to (and its Lock Screen controls). The app clears the hold and
        // re-asserts itself when the listening session ends — see `AppComposition+NowPlaying`.
        guard !playbackHold.isActive else { return false }
        residency?.reassertAfterForeignSessionUse()
        return true
    }

    /// Set by the app while a conversation is playing. `nonisolated` on purpose: it is read
    /// from `reassertResidencyAfterPlayback()` on the lifecycle path, which is nonisolated too.
    public nonisolated let playbackHold = PlaybackHold()

    /// Tears the session down without touching the user's intent or the watch's pause state.
    public func stop() {
        residencyFollower?.cancel()
        residencyFollower = nil
        residency?.setWanted(false)
        watchOffFollower?.cancel()
        watchOffFollower = nil
        sessionWanted = false
        sessionTask?.cancel()
        sessionTask = nil
        intentBox.running = false
        enableRequestArmed.disarm()
    }

    /// Arms EXACTLY ONE phone-initiated watch enable prompt.
    ///
    /// Automatic lifecycle reconnects may resume an already-enabled watch, but only an explicit
    /// Start/Settings tap may ask the watch to turn Background Audio on. When the watch already
    /// refused because the feature is disabled there, a resync is required for a fresh
    /// authorization (and therefore the new enable request) to happen at all.
    public func armWatchEnableRequest() {
        enableRequestArmed.arm()
        if session.state.value.deniedStatus == .deniedDisabled {
            link.resync()
        }
    }

    /// True while a one-shot enable request is armed (diagnostics/tests).
    public nonisolated var isWatchEnableRequestArmed: Bool { enableRequestArmed.isArmed }

    /// User-facing "Reconnect": a fresh GATT session now, without changing the intent.
    public nonisolated func reconnect() {
        link.resync()
    }

    /// Decides how long the watch may hold audio before sending it in a burst (`DeliveryHold`).
    /// Set by the runtime, which owns the foreground and charger state the choice is made from;
    /// until it is, audio comes as it is captured.
    public nonisolated func chooseDeliveryHold(with choose: @escaping @Sendable () -> DeliveryHold) {
        deliveryHoldPolicy.set(choose)
    }

    /// Asks the choice again now and tells the watch if it changed — on moving between the
    /// foreground and the background. The session also asks on its own keepalive tick.
    public func refreshDeliveryHold() async {
        await session.refreshDeliveryHold()
    }

    /// Asks the watch what it is doing, now, and refreshes the stream evidence with the answer.
    ///
    /// The session re-verifies on its own cadence during data silence; this is the prompt for the
    /// one moment that cadence cannot cover — the app returning from a long suspension, where the
    /// screen is about to be looked at and everything the phone knows is hours old.
    @discardableResult
    public func verifyWatchState() async -> Bool {
        await session.verifyWatchState()
    }

    /// "Someone is about to look at this": if the watch says it is recording while this app holds
    /// no stream, rebuild the link NOW instead of waiting for the session's own watchdog.
    ///
    /// The session already catches this on its own within about a minute, and that is the part
    /// that has to work while nobody is watching. This is the other half: the user's instinctive
    /// gesture for the failure is to leave the app and come back, and until now that only helped
    /// by coincidence — foreground entry re-read the watch's state and then did nothing with the
    /// answer. Now the gesture is the fix.
    ///
    /// Costs nothing in the healthy cases: an open stream is `.streaming`, and a watch that is
    /// idle, paused or off does not report `streaming`.
    @discardableResult
    public nonisolated func recoverIfWatchIsRecordingWithoutUs() -> Bool {
        guard case .authorized = state.value, streamEvidence.value.watchReportedStreaming else {
            return false
        }
        log.write("watch reports recording while we hold no stream; forcing a fresh session")
        link.resync()
        return true
    }

    /// User-initiated Stop: pause the watch first (so its own Settings show Paused and it does
    /// not stream into a void), then tear down and drop the connection.
    ///
    /// Race: a fast Stop → Start flips the intent back to `.active` while the pause request is
    /// still in flight. Tearing down then would strand the restart (a dead session with the
    /// intent on), so instead we keep the live session and just undo the pause.
    /// Muse can be asked from the watch: with recording off, the link to the watch stays up
    /// with the watch paused, so a held button still reaches the phone. Nothing is recorded; the
    /// watch's mic runs only for the question. Recording on or paused needs no help: the link is
    /// up anyway.
    private var museQuietLinkWanted = false
    private var focusQuietLinkWanted = false
    private var quietLinkWanted: Bool { museQuietLinkWanted || focusQuietLinkWanted }

    public func setQuietLink(_ wanted: Bool) async {
        let previouslyWanted = quietLinkWanted
        museQuietLinkWanted = wanted
        await updateQuietLink(previouslyWanted: previouslyWanted)
    }

    public func setFocusQuietLink(_ wanted: Bool) async {
        let previouslyWanted = quietLinkWanted
        focusQuietLinkWanted = wanted
        await updateQuietLink(previouslyWanted: previouslyWanted)
    }

    private func updateQuietLink(previouslyWanted: Bool) async {
        let wanted = quietLinkWanted
        guard wanted != previouslyWanted else { return }
        guard intentBox.value == .off else { return }
        log.write("quiet link \(wanted ? "kept" : "dropped") with recording off")
        if wanted {
            start()
        } else {
            await stopReceiving()
        }
    }

    public func stopReceiving() async {
        _ = await session.requestPause()
        if intentBox.value == .active {
            _ = await session.requestResume()
            return
        }
        guard !quietLinkWanted else { return }
        stop()
        link.disconnect()
    }

    // --- capture intent (plan 6.1) -------------------------------------------------------------

    /// Applies the tri-state. `active`↔`paused` is Pause/Resume; anything↔`off` is the Background
    /// Audio master switch.
    ///
    /// Pause journal (plan 6.1: the watch cannot report pause intervals and coverage needs them):
    /// a row BEGINS when the watch acks the pause and ENDS when it acks the resume. An
    /// unacknowledged pause writes nothing — coverage must never claim a pause the watch never
    /// took.
    public func applyCaptureIntent(
        _ intent: CaptureIntent, source: PauseSource = .statusCard
    ) async {
        let previous = intentBox.value
        intentBox.set(intent)
        // Unconditional, and before the early return: the one way this can be wrong is silently —
        // the app looks fine in the foreground and stops recording the moment it is backgrounded.
        syncResidency()
        guard previous != intent else { return }
        // Every transition names its surface. On 2026-09-19 a recording stopped at 12:17:27 with
        // nothing in the recorder but the receiver's own teardown; which control asked for it was
        // unanswerable, and "the app stopped on its own" and "a switch was flipped" need opposite
        // fixes.
        log.write("capture intent \(previous) -> \(intent), asked by \(source.label)")

        switch intent {
        case .active:
            start()
            if previous == .paused, await session.requestResume() {
                await endPauseInterval()
            }
        case .paused:
            // Pause only means something against a live session; otherwise record intent only.
            if sessionTask != nil, await session.requestPause() {
                await beginPauseInterval(source: source)
            }
        case .off:
            // Leaving a pause behind: the interval ends here — "off" is its own coverage state.
            if previous == .paused { await endPauseInterval() }
            if quietLinkWanted {
                // Recording stops but the link stays, so a question asked on the watch still
                // reaches the phone. The watch holds a user pause: its mic is off.
                _ = await session.requestPause()
            } else {
                await stopReceiving()
            }
        }
        await onCoverageTrigger(.pauseChanged)
    }

    /// Restoration relaunch (plan Part 4.6): the app woke in the background, so receive-only is
    /// applied BEFORE the receiver starts. Never changes the user's intent.
    public func applyLaunchedInBackground() {
        intentBox.launchedInBackground = true
    }

    /// The same flag, settable synchronously from `didFinishLaunchingWithOptions`.
    ///
    /// "BEFORE the receiver starts" is an ordering claim, and hopping onto this actor cannot make
    /// it. `.didFinishLaunching` is enqueued from the composition root (the SwiftUI `App.init`,
    /// which runs first) and `.restorationRelaunch` from the app delegate, so the async events
    /// arrive in exactly the wrong order — the receiver would start in foreground mode, loading a
    /// transcription model for a UI nobody is looking at, on the tightest memory budget iOS ever
    /// gives us. The flag is a plain lock-protected box, so setting it synchronously in the
    /// delegate lands before `CompanionRuntime.start()` reads it, whatever the task ordering.
    public nonisolated func markLaunchedInBackground() {
        intentBox.launchedInBackground = true
    }

    /// Undoes the latch, and `nonisolated` for exactly the same ordering reason `mark` is.
    ///
    /// The latch is an INFERENCE about why the process exists, and it is wrong often: iOS hands
    /// `UIApplicationLaunchOptionsBluetoothCentralsKey` to any launch that has Core Bluetooth
    /// state to restore, INCLUDING a launch the user started by tapping the icon. `start()` reads
    /// the latch seconds later (after `recoverBeforeReceiving()`, which is tens of seconds on a
    /// migrated container), so a clear that had to hop onto this actor could land on the wrong
    /// side of that read and let a visible app be demoted to receive-only. Clearing through the
    /// same lock-protected box as `mark` makes "the scene came up, so we are not headless" land
    /// before the read, whatever the task ordering.
    public nonisolated func clearLaunchedInBackground() {
        intentBox.launchedInBackground = false
    }

    // --- teardown helpers used by destructive flows --------------------------------------------

    /// Local revoke: forget the binding so the next connection re-consents on the watch, and
    /// forget which watch it was, so the next setup may be for a different one.
    public func revokeReceiverLocally() async {
        stop()
        link.disconnect()
        link.forgetWatch()
        await resumeStore.clear()
    }

    /// Closes the open segment (interrupted) — used by "delete all data", so the cascade has
    /// nothing left to refuse.
    ///
    /// Routed through the SESSION, never straight at the store. The store's open segment and the
    /// session's stream context are one object split across two owners: closing only the store's
    /// half left the session appending into nothing (`appendFrames` answers an absent segment
    /// with an empty array, which reads exactly like an ordinary dedupe) and CHECKPOINTING the
    /// result, which tells the watch to free the only remaining copy of audio this app threw
    /// away — no gap, no error, and the UI still saying "recording".
    ///
    /// Pair it with `resumeAfterBulkDelete()`: until the stream is re-established the session has
    /// no context and drops STREAM_DATA on the floor (uncheckpointed, so the watch keeps it).
    public func closeOpenSegment() async {
        await session.endOpenSegment()
        // Belt and braces. A session owns every open segment, so this is a no-op in practice;
        // if the two ever disagreed, "delete all" leaving a live recording behind is the failure
        // this whole path exists to prevent.
        try? await store.closeAllSegments(reason: .interrupted)
    }

    /// Re-establishes the stream after a destructive bulk delete tore the segment down under it.
    ///
    /// A fresh GATT session makes the watch re-announce STREAM_START, which opens a new segment
    /// and redelivers everything past our last checkpoint. Without it the receiver would sit
    /// contextless — still connected, still "recording" — until the watch's next rotation, up to
    /// 15 minutes away. Called AFTER the cascade, so the re-announced stream cannot reattach to a
    /// segment that is about to be deleted.
    public func resumeAfterBulkDelete() {
        guard sessionTask != nil else { return }
        link.resync()
    }

    private func beginPauseInterval(source: PauseSource) async {
        guard let pauseJournal else { return }
        do {
            _ = try await pauseJournal.begin(source: source, atMs: clock.nowMs)
        } catch {
            log.failure("pause journal begin", error)
        }
    }

    private func endPauseInterval() async {
        guard let pauseJournal else { return }
        do {
            try await pauseJournal.end(atMs: clock.nowMs)
        } catch {
            log.failure("pause journal end", error)
        }
    }
}

// --- tiny shared boxes ---------------------------------------------------------------------

/// Capture intent + run flags shared with the session's synchronous closures.
final class IntentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var intent: CaptureIntent = .off
    private var _running = false
    private var _launchedInBackground = false

    var value: CaptureIntent { lock.withLock { intent } }
    func set(_ newValue: CaptureIntent) { lock.withLock { intent = newValue } }

    var running: Bool {
        get { lock.withLock { _running } }
        set { lock.withLock { _running = newValue } }
    }

    var launchedInBackground: Bool {
        get { lock.withLock { _launchedInBackground } }
        set { lock.withLock { _launchedInBackground = newValue } }
    }
}

/// One-shot permission flag for the watch enable prompt.
final class ArmedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false

    var isArmed: Bool { lock.withLock { armed } }
    func arm() { lock.withLock { armed = true } }
    func disarm() { lock.withLock { armed = false } }

    func consume() -> Bool {
        lock.withLock {
            let was = armed
            armed = false
            return was
        }
    }
}

/// The held-delivery choice, settable after the session that reads it is built.
final class DeliveryHoldPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var chooser: (@Sendable () -> DeliveryHold)?

    func set(_ choose: @escaping @Sendable () -> DeliveryHold) { lock.withLock { chooser = choose } }

    func choose() -> DeliveryHold {
        let chooser = lock.withLock { self.chooser }
        return chooser?() ?? .live
    }
}

/// A lock-guarded flag: whether playback currently owns the shared audio session.
public final class PlaybackHold: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false

    public init() {}

    public var isActive: Bool { lock.withLock { active } }

    public func set(_ value: Bool) { lock.withLock { active = value } }
}
