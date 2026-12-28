import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

// A phone with its real receivers, registry and store, for the tests about more than one watch.
// The links are fakes, and at the other end of each is a watch that answers as the firmware does.

/// Links made by hand, and what looking for watches would have found.
final class FakeWatchLinks: WatchLinks, @unchecked Sendable {
    let watchesToAdd = StateSubject(WatchesToAdd())
    let radioFault = StateSubject<ConnectFailureKind?>(nil)
    private let scheduler: TestScheduler
    private let links = Locked<[WatchID: FakeAudioGattLink]>([:])
    private let removed = Locked<[WatchID]>([])
    private let looking = Locked(false)

    init(scheduler: TestScheduler) { self.scheduler = scheduler }

    var isLooking: Bool { looking.value }
    var removedLinks: [WatchID] { removed.value }

    func link(_ watch: WatchID) -> FakeAudioGattLink {
        links.withLock { links in
            if let link = links[watch] { return link }
            let link = FakeAudioGattLink(scheduler: scheduler)
            links[watch] = link
            return link
        }
    }

    func gattLink(for watch: WatchID) -> any AudioGattLink { link(watch) }

    func removeLink(for watch: WatchID) {
        links.withLock { $0[watch] = nil }
        removed.withLock { $0.append(watch) }
    }

    func startLooking() { looking.value = true }
    func stopLooking() { looking.value = false }
}

/// The watch at the other end of a fake link.
final class FakeWatch: @unchecked Sendable {
    let id: WatchID
    let link: FakeAudioGattLink
    /// What it says when it is asked to accept this phone, or nil while nobody answers it.
    var verdict: AuthStatus? = .ok
    /// Everything the phone asked of it, oldest first.
    private(set) var requests: [any AudioCompanionMessage] = []
    private(set) var isRecording = false
    /// Its microphone cannot be on for this reason, whatever is asked of it. What it still holds
    /// it sends all the same.
    var keptFromRecording: ServiceState?
    /// The firmware answers RECEIVER_OPTIONS with its clock.
    var tellsTheTimeWhenAsked = false {
        didSet {
            link.infoBytes = FakeAudioGattLink.defaultInfo(
                watchCapabilities: tellsTheTimeWhenAsked ? ProtocolConstants.capabilityReceiverOptions : 0
            ).encode()
        }
    }
    /// What it sends as soon as its microphone comes on with the next connection, when nobody can
    /// have told it to stop yet.
    var beforeItIsPaused: (() -> Void)?
    /// How many of the next pauses it never hears.
    var missedPauses = 0
    private var isPaused = false
    private var hasStream = false
    /// Whether this connection has been told of the stream. A pause this app asks for as its own
    /// policy leaves the stream as it is, and recording goes on in it with a gap.
    private var isAnnounced = false
    private var stoppedAtMs: Int64?
    /// What it sent and was not told that it may forget, with where each ends. It sends that again
    /// on the next connection.
    private var unacknowledged: [(end: UInt32, bytes: [UInt8])] = []
    private let nowMs: @Sendable () -> Int64
    private var taken = 0
    private var nextSequence: UInt32 = 0
    private var streamId: UInt32
    private var pendingAuth: Int?

    init(
        _ id: WatchID, link: FakeAudioGattLink, stream: UInt32, nowMs: @escaping @Sendable () -> Int64
    ) {
        self.nowMs = nowMs
        self.id = id
        self.link = link
        streamId = stream
    }

    /// It has a stream already, and this is the next frame of it.
    func isMidStream(at sequence: UInt32, stream: UInt32? = nil) {
        streamId = stream ?? streamId
        hasStream = true
        nextSequence = sequence
        unacknowledged = []
    }

    /// It is this watch, met again after the app was started again.
    func isMidStream(at sequence: UInt32, of same: FakeWatch) {
        tellsTheTimeWhenAsked = same.tellsTheTimeWhenAsked
        isMidStream(at: sequence, stream: same.streamId)
    }

    func comesIntoReach() {
        taken = link.controlWrites.count
        // The watch forgets a pause with the connection it was asked on.
        isPaused = false
        isRecording = false
        isAnnounced = false
        speaksUp = false
        link.linkState.value = .ready
    }

    // --- being used ------------------------------------------------------------------------------

    /// It was asked to say when something changes.
    private(set) var speaksUp = false
    private var isMoving = false
    private var isOnCharger = false
    private var movedAtMs: Int64?
    private var pressedAtMs: Int64?
    private var chargerAtMs: Int64?

    /// It is on a wrist from now on. The firmware takes two looks a minute apart to be sure, so
    /// this is what it says after the second.
    func isPutOn() {
        isMoving = true
        change(.startedMoving)
    }

    /// It was put down three minutes ago, which is when it says so.
    func hasLainStill() {
        movedAtMs = nowMs() - 180_000
        isMoving = false
        change(.cameToRest)
    }

    func isPressed() {
        pressedAtMs = nowMs()
        change(.button)
    }

    func goesOnCharger(_ isOn: Bool) {
        isOnCharger = isOn
        chargerAtMs = nowMs()
        change(.power)
    }

    private func change(_ reason: WatchPresence.Reason) { if speaksUp { tells(reason) } }

    private func tells(_ reason: WatchPresence.Reason) {
        // A look every minute, so while it moves the last one that found it moved is never old.
        if isMoving { movedAtMs = nowMs() - nowMs() % 60_000 }
        func age(_ at: Int64?) -> UInt32 { at.map { UInt32((nowMs() - $0) / 1_000) } ?? WatchPresence.never }
        link.pushControl(WatchPresence(
            reasonRaw: reason.rawValue,
            flags: (isOnCharger ? WatchPresence.flagExternalPower : 0) | WatchPresence.flagMotionKnown
                | (isMoving ? WatchPresence.flagInMotion : 0),
            hwPlatform: 0, batteryPercent: 80, motionAge: age(movedAtMs), buttonAge: age(pressedAtMs),
            powerChangeAge: age(chargerAtMs)))
    }

    func goesOutOfReach() {
        isRecording = false
        link.linkState.value = .disconnected
    }

    /// Answers what the phone has written since the last time.
    func answer() {
        let writes = link.controlWrites
        guard link.linkState.value == .ready, taken < writes.count else { return }
        let new = writes[taken...]
        taken = writes.count
        for write in new {
            guard case .decoded(let message) = AudioCompanionProtocol.decodeControlIn(write) else { continue }
            requests.append(message)
            switch message {
            case let auth as AuthRequest:
                pendingAuth = auth.requestToken
                if let verdict { decide(verdict) }
            case is PauseRequest where missedPauses > 0:
                missedPauses -= 1
            case let pause as PauseRequest:
                isPaused = true
                if isRecording { stoppedAtMs = nowMs() }
                isRecording = false
                acknowledge(pause.requestToken)
                if pause.reason == .user { endsStream() }
                link.pushControl(StateChanged(serviceStateRaw: ServiceState.pausedPolicy.rawValue))
            case let resume as ResumeRequest:
                isPaused = false
                acknowledge(resume.requestToken)
                record()
            case let request as Checkpoint:
                acknowledge(request.requestToken)
                unacknowledged.removeAll { $0.end <= request.highestContiguousSequencePersisted &+ 1 }
            case let request as ReceiverHealth: acknowledge(request.requestToken)
            case let request as ReceiverOptions:
                acknowledge(request.requestToken)
                if hasStream, tellsTheTimeWhenAsked { tellsTheTime() }
            case let request as EnableRequest: acknowledge(request.requestToken)
            case let request as PresenceRequest:
                acknowledge(request.requestToken)
                if request.modeRaw != PresenceRequest.Mode.once.rawValue {
                    speaksUp = request.modeRaw == PresenceRequest.Mode.changes.rawValue
                }
                tells(.requested)
            default: break
            }
        }
    }

    /// What kept it from recording is over.
    func canRecordAgain() {
        keptFromRecording = nil
        isRecording = false
        record()
    }

    /// Someone answers the question on it.
    func decide(_ verdict: AuthStatus) {
        guard let token = pendingAuth else { return }
        if verdict != .pendingUserConsent { pendingAuth = nil }
        link.pushControl(AuthResult(
            requestToken: token, statusRaw: verdict.rawValue, grantedProtoVersion: 1))
        guard verdict == .ok else { return }
        record()
        if isRecording, let work = beforeItIsPaused {
            beforeItIsPaused = nil
            work()
        }
    }

    private func acknowledge(_ token: Int) {
        link.pushControl(Ack(requestToken: token, statusRaw: AckStatus.ok.rawValue))
    }

    private func record() {
        guard !isPaused, !isRecording else { return }
        isRecording = keptFromRecording == nil
        link.pushControl(StateChanged(
            serviceStateRaw: (keptFromRecording ?? ServiceState.streaming).rawValue))
        guard !isAnnounced else { return }
        link.pushData(StreamStart(
            protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
            sampleRateHz: 16000, bitRateBps: 9800, frameDurationMs: 20,
            startTimeMs: UInt64(max(nowMs(), 1_781_000_000_000)), startMonotonicMs: 1,
            flags: hasStream ? ProtocolConstants.streamStartFlagResume : 0))
        hasStream = true
        isAnnounced = true
        for sent in unacknowledged { link.pushDataBytes(sent.bytes) }
    }

    private func send(_ bytes: [UInt8]) {
        unacknowledged.append((nextSequence, bytes))
        link.pushDataBytes(bytes)
    }

    /// Sends this many frames, whether or not its microphone is on.
    /// - Parameter afterPause: whether the first of them ends the last pause.
    func sends(_ count: Int, afterPause: Bool = true) {
        if isRecording, afterPause, let stopped = stoppedAtMs {
            // The first frame after a pause says how long it was.
            let missing = UInt32((nowMs() - stopped) / 20)
            let pause = StreamGap(
                streamId: streamId, firstMissingSequence: nextSequence, missingFrameCount: missing,
                firstMissingSampleIndex: UInt64(nextSequence) * 320,
                reasonRaw: GapReason.userDisabled.rawValue, watchDropCounter: 0)
            nextSequence += missing
            send(pause.encode())
            stoppedAtMs = nil
        }
        for offset in stride(from: 0, to: count, by: 32) {
            let batch = min(32, count - offset)
            let data = StreamData(
                streamId: streamId, firstSequence: nextSequence,
                firstSampleIndex: UInt64(nextSequence) * 320, flags: 0,
                frames: (0..<batch).map { _ in [UInt8](repeating: 0x21, count: 12) })
            nextSequence += UInt32(batch)
            send(data.encode())
        }
    }

    /// Says how long it was paused after this much audio, which it has not sent yet: the firmware
    /// sends its gaps ahead of older audio.
    func tellsOfAPause(after held: UInt32, frames: UInt32) {
        let first = nextSequence + held
        link.pushData(StreamGap(
            streamId: streamId, firstMissingSequence: first, missingFrameCount: frames,
            firstMissingSampleIndex: UInt64(first) * 320, reasonRaw: GapReason.userDisabled.rawValue,
            watchDropCounter: 0))
    }

    /// Up to where the phone has said that the watch may forget.
    var forgetsBelow: UInt32? {
        requests.compactMap { ($0 as? Checkpoint)?.highestContiguousSequencePersisted }.max()
    }

    /// Says how its capture clock stands on its own clock, which agrees with the phone's.
    /// - Parameter ahead: how many frames it holds that it has not sent yet.
    func tellsTheTime(ahead: UInt32 = 0) {
        let next = nextSequence + ahead
        link.pushData(StreamTime(
            streamId: streamId, sequence: next, sampleIndex: UInt64(next) * 320,
            wallMs: UInt64(nowMs()), flags: 0))
    }

    /// Ends its stream, as the firmware does when a person pauses. What it records next is another.
    private func endsStream() {
        guard hasStream else { return }
        link.pushData(StreamStop(
            streamId: streamId, reasonRaw: StopReason.userDisabled.rawValue,
            finalSequence: nextSequence, finalSampleIndex: UInt64(nextSequence) * 320,
            countersCrcOrZero: 0))
        streamId += 0x100
        nextSequence = 0
        hasStream = false
        isAnnounced = false
        stoppedAtMs = nil
        unacknowledged = []
    }

    func count<Message>(of _: Message.Type) -> Int { requests.filter { $0 is Message }.count }
}

/// Only the test that made it uses it; `async let` is what needs it to be sendable.
final class TwoWatchPhone: @unchecked Sendable {
    static let w2 = WatchID(rawValue: "w2")

    let scheduler = TestScheduler()
    let clock: TestClock
    let links: FakeWatchLinks
    let registry: WatchRegistry
    let store: SegmentStore
    let watches: WatchReceivers
    let lines = LineBox()
    let intent = Locked(CaptureIntent.active)
    let hold = Locked(DeliveryHold.live)
    let resumeStores = Locked<[WatchID: FakeResumeStore]>([:])
    /// What was put on record each time another watch was in use, and whether the first watch's
    /// recording was still open then.
    let onRecord = Locked<[(active: ActiveWatch, firstIsOpen: Bool)]>([])
    private(set) var fakes: [WatchID: FakeWatch] = [:]
    let defaults: UserDefaults
    let root: URL
    private let suite: String?

    /// A phone with this many watches that accepted it, `w1` in use. Built from `defaults`, it is
    /// the same phone after the app was started again.
    init(
        watches count: Int = 2, relaunching defaults: UserDefaults? = nil, root: URL? = nil,
        resumeStore: (@Sendable (URL, WatchID) -> any ReceiverResumeStore)? = nil,
        startingAtMs: Int64 = 0
    ) throws {
        clock = TestClock(scheduler: scheduler, startingAtMs: startingAtMs)
        links = FakeWatchLinks(scheduler: scheduler)
        suite = defaults == nil ? "two-watch-phone-\(UUID().uuidString)" : nil
        self.defaults = try defaults ?? #require(UserDefaults(suiteName: suite!))
        registry = WatchRegistry(defaults: self.defaults, nowMs: { [clock] in clock.nowMs })
        if defaults == nil {
            for number in 0..<count {
                registry.accept(registry.add(peripheralId: UUID(), name: "Watch \(number + 1)"))
            }
        }
        self.root = root ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("two-watch-phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        store = SegmentStore(
            root: self.root, nowMs: { [clock] in clock.nowMs },
            watchUse: { [onRecord] in
                WatchUseTimeline(onRecord.value.map {
                    WatchUseInterval(
                        watchId: $0.active.id.rawValue, startMs: $0.active.sinceMs ?? 0, reason: "test")
                })
            })
        watches = WatchReceivers(
            registry: registry, links: links, policy: FakeReceiverPolicy(),
            config: ReceiverConfig(receiverId: Array(repeating: 7, count: 32), receiverName: "phone"),
            clock: clock,
            sink: { [store, scheduler] in LedgerSink(store: store.sink(for: $0), scheduler: scheduler) },
            resumeStore: { [resumeStores, scheduler, root = self.root] id in
                if let resumeStore { return resumeStore(root, id) }
                return resumeStores.withLock { stores in
                    let made = stores[id] ?? FakeResumeStore(scheduler: scheduler)
                    stores[id] = made
                    return made
                }
            },
            captureIntent: { [intent] in intent.value },
            stayAwake: { false },
            deliveryHold: { [hold] _ in hold.value },
            noteInUse: { [onRecord, store] active in
                let isOpen = await store.openSegmentId(of: .first) != nil
                onRecord.withLock { $0.append((active, isOpen)) }
            },
            log: ReceiverLog { [lines] in lines.append($0) })
    }

    deinit {
        let watches = watches
        Task { await watches.stop() }
        if let suite { defaults.removePersistentDomain(forName: suite) }
        try? FileManager.default.removeItem(at: root)
    }

    /// The watch at the other end of this link, made when first asked for.
    func watch(_ id: WatchID) -> FakeWatch {
        let link = links.link(id)
        if let fake = fakes[id], fake.link === link { return fake }
        let fake = FakeWatch(
            id, link: link, stream: 0x5EED_0000 + UInt32(fakes.count + 1),
            nowMs: { [clock] in clock.nowMs })
        fakes[id] = fake
        return fake
    }

    /// Lets time pass, with every watch answering what it is asked.
    func pass(_ ms: Int64 = 1_000, step: Int64 = 100) async {
        var left = ms
        while left > 0 {
            let now = min(step, left)
            for _ in 0..<3 {
                for fake in fakes.values { fake.answer() }
                await clock.settle()
            }
            await clock.advance(by: now)
            left -= now
        }
    }

    /// Both in reach, `w1` recording, `w2` parked.
    func wearsTheFirst() async {
        let first = watch(.first)
        let second = watch(Self.w2)
        await watches.start()
        first.comesIntoReach()
        second.comesIntoReach()
        await pass(3_000)
        first.sends(8)
        await pass(500)
    }

    func row(_ id: WatchID) -> WatchSummary? { watches.list.value.first { $0.id == id } }

    func recordings(_ id: WatchID) async -> [SegmentMeta] {
        await store.listSegments().filter { WatchID(stored: $0.watchId) == id }
            .sorted { $0.receivedAtMs < $1.receivedAtMs }
    }

    /// How each recording of this watch ended, oldest first; nil for one that is still open.
    func endings(_ id: WatchID) async -> [String?] {
        await recordings(id).map { $0.closeReason?.kind }
    }

    func stored(in recording: SegmentMeta?) async -> Int {
        guard let recording else { return 0 }
        return await store.readFrames(recording.segmentId).count
    }

    func stored(_ id: WatchID) async -> Int {
        var frames = 0
        for meta in await store.listSegments() where WatchID(stored: meta.watchId) == id {
            frames += await store.readFrames(meta.segmentId).count
        }
        return frames
    }
}
