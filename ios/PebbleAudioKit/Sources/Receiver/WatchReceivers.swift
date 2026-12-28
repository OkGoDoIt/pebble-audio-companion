import Foundation
import SegmentStore
import WireProtocol

/// A receiver for every watch, and the hand-over from one to another.
///
/// Every watch stays connected, so that a phone asleep in a pocket is woken by the one that is
/// picked up. One records; the others have their microphones off. A change of watch is always an
/// overlap and never a hole: the new watch is told to record first, and the old one is only told
/// to stop once audio of the new one is stored here.
///
/// Which one that is follows the wrist (`WatchReceivers+Wrist`), or the person says so in the app.
///
/// The registry says which watch is in use, and why, and is the one place to watch for that.
/// Links, clock, store and resume stores are all handed in, so a test drives a whole change of
/// watch without a radio. Everything is published only when it changes, and nothing here runs on
/// a timer except while a watch is taking over, being asked, or compared with another.
public actor WatchReceivers {
    public nonisolated let registry: WatchRegistry
    /// What the app reads about the watch in use, whichever that is.
    public nonisolated let face = WatchFace()
    /// Every watch, for the screens that list them.
    public nonisolated var list: StateSubject<[WatchSummary]> { rows.rows }
    /// Where adding a watch stands.
    public nonisolated let adding = StateSubject<AddingWatch>(.notAdding)
    /// Control messages written to any watch. Telemetry: what they cost the phone does not depend
    /// on which one they went to.
    public nonisolated let outboundControlCount = StateSubject<Int>(0)

    private nonisolated let links: any WatchLinks
    nonisolated let clock: any ReceiverClock
    nonisolated let log: ReceiverLog
    nonisolated let captureIntent: @Sendable () -> CaptureIntent
    private nonisolated let noteInUse: @Sendable (ActiveWatch) async -> Void
    private nonisolated let make: @Sendable (WatchID, WatchReceivers) -> WatchReceiver
    private nonisolated let receivers = Locked<[WatchID: WatchReceiver]>([:])
    private nonisolated let handlers = Locked(Handlers())
    nonisolated let rows = WatchList()
    private let observations = Locked<[Observation]>([])
    private nonisolated let controlTotal = Locked(0)

    private struct Handlers: Sendable {
        var moment: (@Sendable (AudioReceiverSession.MarkedMoment) async -> Bool)?
        var assistant: (@Sendable (AudioReceiverSession.AssistantInbound) -> Void)?
        var museSetup: (@Sendable (AudioReceiverSession.MuseSetupInbound) -> Void)?
        var dualMic: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    }

    /// Sessions were asked for. They begin once the store is ready for them.
    private(set) var isStarted = false
    private var storeIsReady: Bool

    // --- a watch taking over
    private var takeover: Task<Void, Never>?
    /// How long the watch taking over may say that it records before a quiet room is taken for
    /// the reason why no audio has come.
    private static let quietTakeoverMs: Int64 = 10_000

    /// From when the watch taking over counts, when that was before now. See `takeOver`.
    private var takeoverSinceMs: Int64?

    // --- following the wrist: see `WatchReceivers+Wrist`
    var wrist = Wrist()
    /// The watch that records along with the one in use, if any.
    nonisolated let alongsideId = Locked<WatchID?>(nil)

    // --- a watch being asked
    private struct Asking {
        let id: WatchID
        let candidate: WatchesToAdd.Candidate
        var tasks: [Task<Void, Never>] = []
        var lost: Task<Void, Never>?
        var isEnding = false
    }
    private var asking: Asking? { didSet { askingId.value = asking?.id } }
    private nonisolated let askingId = Locked<WatchID?>(nil)
    private var looking: Task<Void, Never>?
    /// How long the watch being asked may be out of reach, before it was reached or again after.
    /// Bluetooth's own pairing happens in this time, and the person may have to agree to it.
    static let askingUnreachableMs: Int64 = 45_000
    /// Longer than the two questions the watch may ask take to lapse there (35 s to switch
    /// background audio on, 60 s to accept this phone), and time to connect.
    static let askingMaxMs: Int64 = 180_000

    /// - Parameters:
    ///   - sink: where a watch's audio goes. Called once for each watch.
    ///   - captureIntent: what the person wants of the watch in use.
    ///   - deliveryHold: how long the watch in use, which is this one, may hold audio before
    ///     sending it.
    ///   - noteInUse: told each time another watch is in use, before the last one is told to stop,
    ///     so that whoever keeps a record of it has it by the time that one's recording ends.
    ///   - waitsForStore: no session begins before `storeRecovered()`.
    public init(
        registry: WatchRegistry,
        links: any WatchLinks,
        policy: any ReceiverPolicy,
        config: ReceiverConfig,
        clock: any ReceiverClock,
        sink: @escaping @Sendable (WatchID) -> any SegmentSink,
        resumeStore: @escaping @Sendable (WatchID) -> any ReceiverResumeStore,
        captureIntent: @escaping @Sendable () -> CaptureIntent = { .active },
        stayAwake: @escaping @Sendable () -> Bool = { true },
        deliveryHold: @escaping @Sendable (WatchHardware?) -> DeliveryHold = { _ in .live },
        phoneMediaProbe: (@Sendable () -> UInt8)? = nil,
        noteInUse: @escaping @Sendable (ActiveWatch) async -> Void = { _ in },
        waitsForStore: Bool = false,
        log: ReceiverLog = .silent
    ) {
        self.registry = registry
        self.links = links
        self.clock = clock
        self.log = log
        self.captureIntent = captureIntent
        self.noteInUse = noteInUse
        self.storeIsReady = !waitsForStore
        self.make = { id, owner in
            let role = Locked(WatchReceiver.Role.parked)
            let enablePrompt = OneTimePermission()
            let link = links.gattLink(for: id)
            let resume = resumeStore(id)
            let handlers = owner.handlers
            let session = AudioReceiverSession(
                link: link,
                sink: StoredAudioSink(
                    downstream: sink(id),
                    tells: { role.value == .takingOver || role.value == .alongside },
                    onStored: { [weak owner] in await owner?.noteStored(id) }),
                policy: policy,
                resumeStore: resume,
                config: config.for(id),
                clock: clock,
                captureIntent: {
                    switch role.value {
                    case .inUse, .takingOver, .alongside: captureIntent()
                    case .parked: captureIntent() == .active ? .paused : captureIntent()
                    case .asking: .paused
                    }
                },
                stayAwake: { role.value != .parked && stayAwake() },
                // Live until it is the one in use, so that a change of watch is short.
                deliveryHold: {
                    role.value == .inUse ? deliveryHold(registry.watch(id)?.hardware) : .live
                },
                // One that is being asked is not in use either, until it has said yes and is.
                isParked: { role.value == .parked || role.value == .asking },
                consumeEnableRequestPermission: { enablePrompt.consume() },
                phoneMediaProbe: phoneMediaProbe,
                momentHandler: { await handlers.value.moment?($0) ?? false },
                assistantHandler: {
                    if role.value == .inUse { handlers.value.assistant?($0) }
                },
                museSetupHandler: {
                    if role.value == .inUse { handlers.value.museSetup?($0) }
                },
                dualMicHandler: {
                    if role.value == .inUse { handlers.value.dualMic?($0) }
                },
                presenceHandler: { [weak owner] inbound in
                    Task { await owner?.note(inbound, of: id) }
                },
                log: id == .first ? log : ReceiverLog { line in log("\(id) \(line)") })
            return WatchReceiver(
                id: id, link: link, session: session, resumeStore: resume, role: role,
                enablePrompt: enablePrompt)
        }
        sync()
        observations.value = [
            registry.watches.observe { [rows] in rows.set(known: $0) },
            registry.active.observe { [rows] in rows.set(active: $0) },
        ]
    }

    // --- the receivers and the registry ----------------------------------------------------------

    /// Makes the receivers match the registry: one for each watch it knows, each in the role the
    /// registry gives it, and the face on the one in use. Called after every change to it.
    ///
    /// A phone that has not met a watch yet has one receiver, for whichever watch it meets first.
    nonisolated func sync() {
        let known = registry.watches.value
        let active = registry.active.value
        let asked = askingId.value
        let alongside = alongsideId.value
        let met = known.filter { $0.peripheralId != nil }.map(\.id)
        let ids = met.isEmpty ? [WatchID.first] : met
        rows.set(asking: asked)
        let inUse = receivers.withLock { receivers -> WatchReceiver? in
            for id in receivers.keys where !ids.contains(id) {
                receivers[id] = nil
                rows.remove(id)
            }
            for id in ids {
                let receiver = receivers[id] ?? makeReceiver(id)
                receivers[id] = receiver
                receiver.setGivenName(known.first { $0.id == id }?.givenName)
                receiver.role.value =
                    id == asked ? .asking
                    : id == active.id ? .inUse
                    : id == active.next ? .takingOver
                    : id == alongside ? .alongside
                    : .parked
                receiver.link.setIdle(receiver.role.value == .parked)
            }
            return receivers[active.id] ?? receivers[ids[0]]
        }
        if let inUse { face.follow(inUse) }
    }

    private nonisolated func makeReceiver(_ id: WatchID) -> WatchReceiver {
        let receiver = make(id, self)
        receiver.report(to: rows)
        let counted = Locked(0)
        let total = outboundControlCount
        let observation = receiver.session.outboundControlCount.observe { [controlTotal] count in
            let new = counted.withLock { counted in
                defer { counted = count }
                return count - counted
            }
            controlTotal.withLock { all in
                all += new
                total.value = all
            }
        }
        receiver.keep(observation)
        receiver.keep(
            receiver.session.state.observe { [weak self] _ in
                Task { await self?.noteReach(of: id) }
            })
        return receiver
    }

    nonisolated func receiver(_ id: WatchID) -> WatchReceiver? { receivers.value[id] }

    /// Every watch that is on the list. The one being asked is not.
    nonisolated var listed: [WatchReceiver] {
        receivers.value.values.filter { $0.role.value != .asking }
    }

    /// The watch in use. There always is one, though the phone may not have met it yet.
    private nonisolated var inUse: WatchReceiver {
        let all = receivers.value
        return all[registry.active.value.id] ?? all.values.first!
    }

    /// The session of the watch in use. Ask for it each time: another watch may have taken over.
    package nonisolated var session: AudioReceiverSession { inUse.session }
    package nonisolated var link: any AudioGattLink { inUse.link }
    package nonisolated var sessions: [AudioReceiverSession] { listed.map(\.session) }

    // --- running ---------------------------------------------------------------------------------

    /// Brings the radio up for every watch, without starting sessions. Never prompts a watch.
    public nonisolated func dial() {
        for receiver in listed { receiver.link.connect() }
    }

    /// Dials every watch and begins its session, or sees to it that they begin once the store is
    /// ready. Safe to call again.
    public func start() {
        dial()
        isStarted = true
        startSessions()
        // What the watches say from here on decides that again.
        if registry.active.value.nextReason == .worn { callOffTakeover() }
        if registry.active.value.next != nil { watchTakeover() }
    }

    /// The store has recovered from the last run, so sessions may open recordings in it.
    public func storeRecovered() {
        storeIsReady = true
        startSessions()
    }

    private func startSessions() {
        guard isStarted, storeIsReady else { return }
        for receiver in listed { receiver.start() }
    }

    /// Ends every session. The links stay up unless they are to go too: both in one step, so that
    /// a `start()` that comes right behind it is not left with links that were let go.
    public func stop(disconnecting: Bool = false) {
        isStarted = false
        takeover?.cancel()
        takeover = nil
        stopFollowingTheWrist()
        for receiver in listed {
            receiver.stop()
            if disconnecting { receiver.link.disconnect() }
        }
    }

    public nonisolated var isRunning: Bool { inUse.isRunning }

    /// Drops every connection and makes it again, each keeping its place in its stream.
    public nonisolated func resyncAll() {
        for receiver in listed { receiver.link.resync() }
    }

    // --- what the person wants of the watch in use -------------------------------------------------

    /// Pauses the watch in use, after the intent changed. True when it said it did.
    package func pause() async -> Bool {
        settleWithoutRecording()
        async let alone: Void = recordAlone()
        let paused = await inUse.session.requestPause()
        await alone
        return paused
    }

    /// Resumes the watch in use, after the intent changed. True when it said it did.
    package func resume() async -> Bool {
        defer { lookAtWrists() }
        return await inUse.session.requestResume()
    }

    /// Allows one prompt on the watch in use to switch its background audio on.
    package func armEnablePrompt() {
        inUse.enablePrompt.arm()
        if inUse.session.state.value.deniedStatus == .deniedDisabled { inUse.link.resync() }
    }

    package nonisolated var isEnablePromptArmed: Bool { inUse.enablePrompt.isArmed }

    // --- what the watches send -------------------------------------------------------------------

    /// Marked moments of every watch.
    package nonisolated func setMomentHandler(
        _ handler: (@Sendable (AudioReceiverSession.MarkedMoment) async -> Bool)?
    ) { handlers.withLock { $0.moment = handler } }

    /// Questions asked on the watch in use.
    package nonisolated func setAssistantHandler(
        _ handler: (@Sendable (AudioReceiverSession.AssistantInbound) -> Void)?
    ) { handlers.withLock { $0.assistant = handler } }

    package nonisolated func setMuseSetupHandler(
        _ handler: (@Sendable (AudioReceiverSession.MuseSetupInbound) -> Void)?
    ) { handlers.withLock { $0.museSetup = handler } }

    package nonisolated func setDualMicHandler(
        _ handler: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    ) { handlers.withLock { $0.dualMic = handler } }

    // --- changing watch ---------------------------------------------------------------------------

    /// Makes another watch the one that records.
    ///
    /// It starts recording now, or as soon as it is in reach, and the one in use stops once audio
    /// of the new one is stored. `registry.active` names it in `next` until then. With recording
    /// paused or off there is nothing to hand over, and it is in use at once. Asking for the one
    /// already in use calls off a change that was under way.
    public func record(from id: WatchID, because reason: ActiveWatch.Reason = .chosen) {
        takeOver(id, because: reason, sinceMs: nil)
    }

    /// `sinceMs`: from when it counts as the one in use, when it has been recording along with the
    /// other since then. For those minutes its recording is the one that is shown.
    func takeOver(_ id: WatchID, because reason: ActiveWatch.Reason, sinceMs: Int64?) {
        guard let target = receiver(id), target.role.value != .asking else { return }
        let before = registry.active.value
        if before.id == id {
            registry.activate(id, because: reason)
        } else {
            registry.setNext(id, because: reason)
        }
        guard registry.active.value != before else { return }
        log("record from \(id) (\(reason.rawValue)), now \(before.id)"
            + (before.next.map { ", \($0) was to take over" } ?? ""))
        // It was taking over already, and only the reason is new.
        guard before.next != id else { return }
        takeoverSinceMs = sinceMs
        if alongsideId.value == id {
            // It goes on recording, and now it is to take over.
            wrist.both = nil
            alongsideId.value = nil
        } else {
            Task { await recordAlone() }
        }
        sync()
        takeover?.cancel()
        takeover = nil
        // One that was taking over and no longer is.
        if let dropped = before.next, let receiver = receiver(dropped) {
            Task { await receiver.session.park() }
        }
        guard before.id != id else { return }
        guard captureIntent() == .active else { return settleWithoutRecording() }
        watchTakeover()
        // The person's own tap is what allows a prompt on the watch, and only theirs.
        if reason == .chosen { target.enablePrompt.arm() }
        Task {
            if target.session.state.value.deniedStatus != .deniedDisabled {
                _ = await target.session.requestResume()
            } else if reason == .chosen {
                target.link.resync()
            }
        }
    }

    /// Follows the watch that is taking over while it is.
    ///
    /// Stored audio settles it (`noteStored`). In a quiet room none comes, because a watch does
    /// not send silence, so one that has said for a while that it records is taken at its word:
    /// nothing is being said, so nothing can be missed.
    private func watchTakeover() {
        takeover?.cancel()
        guard let id = registry.active.value.next, let target = receiver(id) else { return }
        let reports = target.session.watchServiceState.stream()
        let clock = clock
        takeover = Task { [weak self] in
            var quiet: Task<Void, Never>?
            for await report in reports {
                quiet?.cancel()
                guard report == Int(ServiceState.streaming.rawValue) else { continue }
                quiet = Task { [weak self] in
                    do { try await clock.sleep(ms: Self.quietTakeoverMs) } catch { return }
                    await self?.noteStored(id)
                }
            }
            quiet?.cancel()
        }
    }

    /// Forgets that a watch was to take over. The one in use goes on as if nothing had been.
    func callOffTakeover() {
        guard let id = registry.active.value.next else { return }
        takeover?.cancel()
        takeover = nil
        takeoverSinceMs = nil
        registry.setNext(nil)
        sync()
        log("\(id) is not to take over any more")
        if let receiver = receiver(id) { Task { await receiver.session.park() } }
    }

    /// Audio of the watch taking over is stored: it is the one in use now, and the other may stop.
    private func noteStored(_ id: WatchID) {
        noteStoredAlongside(id)
        guard registry.active.value.next == id, let target = receiver(id),
            // What it still held from before can arrive first. It counts once the microphone is on.
            target.session.watchServiceState.value == Int(ServiceState.streaming.rawValue),
            target.link.connectionState.value == .ready
        else { return }
        settle()
    }

    /// With nothing recording there is no audio to wait for.
    private func settleWithoutRecording() {
        guard registry.active.value.next != nil, captureIntent() != .active else { return }
        settle()
    }

    private func settle() {
        let before = registry.active.value
        guard let next = before.next else { return }
        takeover?.cancel()
        takeover = nil
        registry.activate(next, because: before.nextReason ?? .chosen, sinceMs: takeoverSinceMs)
        takeoverSinceMs = nil
        sync()
        log("\(next) is in use instead of \(before.id) (\((before.nextReason ?? .chosen).rawValue))")
        let old = receiver(before.id)
        let new = receiver(next)
        let active = registry.active.value
        Task {
            await noteInUse(active)
            await old?.session.park()
            await new?.session.refreshDeliveryHold()
        }
        showCharging()
        lookAtWrists()
    }

    // --- the list ------------------------------------------------------------------------------

    public nonisolated func rename(_ id: WatchID, to name: String?) {
        registry.rename(id, to: name)
        receiver(id)?.setGivenName(registry.watch(id)?.givenName)
    }

    /// Makes a fresh connection to one watch. True when it was up again within half a minute.
    public nonisolated func reconnect(_ id: WatchID) async -> Bool {
        guard let receiver = receiver(id) else { return false }
        let states = receiver.session.state.stream()
        receiver.link.resync()
        return await withReceiverTimeout(clock: clock, ms: Self.reconnectWaitMs) {
            // The connection there was before counts for nothing: it has to come down first.
            var cameDown = false
            for await state in states {
                if !Self.isUp(state) { cameDown = true } else if cameDown { return true }
            }
            return nil
        } ?? false
    }

    static let reconnectWaitMs: Int64 = 30_000

    static func isUp(_ state: ReceiverSessionState) -> Bool {
        state == .authorized || state.isStreaming
    }

    /// Forgets a watch. Its recordings stay. When it was the one in use, one that is left is now.
    public func remove(_ id: WatchID) async {
        await cancelAsking()
        guard let gone = receiver(id) else { return }
        let before = registry.active.value
        let isOnly = listed.count == 1
        if isOnly { isStarted = false }
        await forgetWrist(of: id)
        if before.next == id {
            takeover?.cancel()
            takeover = nil
        }
        await drop(gone)
        if registry.active.value.id != before.id { await noteInUse(registry.active.value) }
        log("\(id) removed" + (isOnly ? "" : "; \(registry.active.value.id) is in use"))
        guard !isOnly, before.id == id else { return }
        takeover?.cancel()
        takeover = nil
        if captureIntent() == .active { _ = await inUse.session.requestResume() }
        await inUse.session.refreshDeliveryHold()
        lookAtWrists()
    }

    /// Ends everything there is of a watch here, except what it recorded.
    private func drop(_ gone: WatchReceiver) async {
        await gone.close()
        await gone.resumeStore.clear()
        if receivers.value.count == 1 {
            // The first place stays, empty, for the next watch, and so does its link.
            gone.link.forgetWatch()
            registry.forget(gone.id)
            if gone.id == .first { return sync() }
        } else {
            registry.forget(gone.id)
        }
        links.removeLink(for: gone.id)
        receivers.withLock { $0[gone.id] = nil }
        rows.remove(gone.id)
        sync()
    }

    // --- adding ----------------------------------------------------------------------------------

    /// Why the radio cannot be used, or nil when it can.
    public nonisolated var radioFault: StateSubject<ConnectFailureKind?> { links.radioFault }

    /// Looks for watches that can be added, until `stopLooking()`. Only while the screen that
    /// shows them is open: it scans, and connects to what it finds.
    public func startLooking() {
        guard asking == nil, looking == nil else { return }
        links.startLooking()
        let found = links.watchesToAdd.stream()
        looking = Task { [weak self] in
            for await found in found { await self?.note(found) }
        }
    }

    private func note(_ found: WatchesToAdd) {
        guard looking != nil, asking == nil else { return }
        adding.value = .looking(found)
    }

    /// Ends the looking, and puts away how the last attempt ended. A watch that is being asked
    /// goes on being asked.
    public func stopLooking() {
        endLooking()
        if asking == nil { adding.value = .notAdding }
    }

    private func endLooking() {
        guard let looking else { return }
        looking.cancel()
        self.looking = nil
        links.stopLooking()
    }

    /// Asks one of the watches that were found whether it accepts this phone. `adding` says how
    /// it goes. Nothing about the other watches changes, whatever it answers.
    public func ask(_ candidate: WatchesToAdd.Candidate) async {
        guard asking == nil else { return }
        endLooking()
        let id = registry.add(peripheralId: candidate.id, name: candidate.name)
        // On a phone with no watch, the first place may already be trying to find itself one.
        if let waiting = receiver(id) {
            asking = Asking(id: id, candidate: candidate)
            await waiting.close()
            guard asking?.id == id else { return } // called off meanwhile
        }
        asking = Asking(id: id, candidate: candidate)
        sync()
        adding.value = .asking(candidate)
        guard let receiver = receiver(id) else { return }
        log("asking \(id) to accept this phone")
        receiver.enablePrompt.arm()
        let states = receiver.session.state.stream()
        let clock = clock
        asking?.tasks = [
            Task { [weak self] in
                for await state in states { await self?.note(state, of: id) }
            },
            Task { [weak self] in
                do { try await clock.sleep(ms: Self.askingMaxMs) } catch { return }
                await self?.endAsking(id, .noAnswer)
            },
        ]
        receiver.link.connect()
        receiver.start()
    }

    /// Takes the question back, and leaves nothing of the attempt.
    public func cancelAsking() async {
        guard let asking else { return }
        await endAsking(asking.id, nil)
    }

    private func note(_ state: ReceiverSessionState, of id: WatchID) async {
        guard asking?.id == id, asking?.isEnding == false else { return }
        switch state {
        case .authorized, .streaming:
            accepted(id)
        case .denied(let raw):
            await endAsking(
                id, raw == Int(AuthStatus.deniedMismatch.rawValue) ? .boundToAnotherPhone : .declined)
        case .revoked:
            await endAsking(id, .declined)
        case .connectionFailed(let kind, _):
            switch kind {
            case .watchUnreachable, .linkRejected, .unknown: waitForReach(id)
            case .bluetoothOff, .bluetoothUnauthorized, .bluetoothUnavailable, .audioServiceMissing:
                await endAsking(id, .lost)
            }
        case .disconnected, .connecting:
            waitForReach(id)
        case .authorizing, .pendingConsent, .pendingEnable:
            asking?.lost?.cancel()
            asking?.lost = nil
        }
    }

    private func waitForReach(_ id: WatchID) {
        guard asking?.lost == nil else { return }
        let clock = clock
        asking?.lost = Task { [weak self] in
            do { try await clock.sleep(ms: Self.askingUnreachableMs) } catch { return }
            await self?.endAsking(id, .lost)
        }
    }

    private func accepted(_ id: WatchID) {
        guard let asked = asking, let receiver = receiver(id) else { return }
        for task in asked.tasks { task.cancel() }
        asked.lost?.cancel()
        asking = nil
        registry.accept(id)
        sync()
        log("\(id) accepted this phone")
        if isStarted {
            Task {
                if receiver.role.value == .inUse, self.captureIntent() == .active {
                    _ = await receiver.session.requestResume()
                } else {
                    await receiver.session.park()
                }
            }
        } else {
            // Nothing is being received at all, so this one is let go like the rest.
            receiver.stop()
            receiver.link.disconnect()
        }
        lookAtWrists()
        adding.value = .added(id)
    }

    /// `failure` is nil when the person called it off.
    private func endAsking(_ id: WatchID, _ failure: AddingWatch.Failure?) async {
        guard let asked = asking, asked.id == id, !asked.isEnding, let receiver = receiver(id)
        else { return }
        asking?.isEnding = true
        for task in asked.tasks { task.cancel() }
        asked.lost?.cancel()
        log("\(id) was not added: \(failure.map { "\($0)" } ?? "called off")")
        await drop(receiver)
        asking = nil
        // Nobody is left to receive from, and dialling on would ask the same watch again.
        if registry.watches.value.allSatisfy({ $0.peripheralId == nil }) { isStarted = false }
        sync()
        adding.value = failure.map { .failed(asked.candidate, $0) } ?? .notAdding
    }
}
