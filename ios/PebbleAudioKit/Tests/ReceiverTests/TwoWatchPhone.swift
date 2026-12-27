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
    /// How many of the next pauses it never hears.
    var missedPauses = 0
    private var isPaused = false
    private var hasStream = false
    private var taken = 0
    private var nextSequence: UInt32 = 0
    private let streamId: UInt32
    private var pendingAuth: Int?

    init(_ id: WatchID, link: FakeAudioGattLink, stream: UInt32) {
        self.id = id
        self.link = link
        streamId = stream
    }

    func comesIntoReach() {
        taken = link.controlWrites.count
        // The watch forgets a pause with the connection it was asked on.
        isPaused = false
        isRecording = false
        link.linkState.value = .ready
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
                isRecording = false
                acknowledge(pause.requestToken)
                link.pushControl(StateChanged(serviceStateRaw: ServiceState.pausedPolicy.rawValue))
            case let resume as ResumeRequest:
                isPaused = false
                acknowledge(resume.requestToken)
                record()
            case let request as Checkpoint: acknowledge(request.requestToken)
            case let request as ReceiverHealth: acknowledge(request.requestToken)
            case let request as ReceiverOptions: acknowledge(request.requestToken)
            case let request as EnableRequest: acknowledge(request.requestToken)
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
        if verdict == .ok { record() }
    }

    private func acknowledge(_ token: Int) {
        link.pushControl(Ack(requestToken: token, statusRaw: AckStatus.ok.rawValue))
    }

    private func record() {
        guard !isPaused, !isRecording else { return }
        isRecording = keptFromRecording == nil
        link.pushControl(StateChanged(
            serviceStateRaw: (keptFromRecording ?? ServiceState.streaming).rawValue))
        link.pushData(StreamStart(
            protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
            sampleRateHz: 16000, bitRateBps: 9800, frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000, startMonotonicMs: 1,
            flags: hasStream ? ProtocolConstants.streamStartFlagResume : 0))
        hasStream = true
    }

    /// Sends this many frames, whether or not its microphone is on.
    func sends(_ count: Int) {
        for offset in stride(from: 0, to: count, by: 32) {
            let batch = min(32, count - offset)
            link.pushData(StreamData(
                streamId: streamId, firstSequence: nextSequence,
                firstSampleIndex: UInt64(nextSequence) * 320, flags: 0,
                frames: (0..<batch).map { _ in [UInt8](repeating: 0x21, count: 12) }))
            nextSequence += UInt32(batch)
        }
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
    private(set) var fakes: [WatchID: FakeWatch] = [:]
    let defaults: UserDefaults
    private let root: URL
    private let suite: String?

    /// A phone with this many watches that accepted it, `w1` in use. Built from `defaults`, it is
    /// the same phone after the app was started again.
    init(watches count: Int = 2, relaunching defaults: UserDefaults? = nil) throws {
        clock = TestClock(scheduler: scheduler)
        links = FakeWatchLinks(scheduler: scheduler)
        suite = defaults == nil ? "two-watch-phone-\(UUID().uuidString)" : nil
        self.defaults = try defaults ?? #require(UserDefaults(suiteName: suite!))
        registry = WatchRegistry(defaults: self.defaults, nowMs: { [clock] in clock.nowMs })
        if defaults == nil {
            for number in 0..<count {
                registry.accept(registry.add(peripheralId: UUID(), name: "Watch \(number + 1)"))
            }
        }
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("two-watch-phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SegmentStore(root: root, nowMs: { [clock] in clock.nowMs })
        watches = WatchReceivers(
            registry: registry, links: links, policy: FakeReceiverPolicy(),
            config: ReceiverConfig(receiverId: Array(repeating: 7, count: 32), receiverName: "phone"),
            clock: clock,
            sink: { [store, scheduler] in LedgerSink(store: store.sink(for: $0), scheduler: scheduler) },
            resumeStore: { [resumeStores, scheduler] id in
                resumeStores.withLock { stores in
                    let made = stores[id] ?? FakeResumeStore(scheduler: scheduler)
                    stores[id] = made
                    return made
                }
            },
            captureIntent: { [intent] in intent.value },
            stayAwake: { false },
            deliveryHold: { [hold] in hold.value },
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
        let fake = FakeWatch(id, link: link, stream: 0x5EED_0000 + UInt32(fakes.count + 1))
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

    func stored(_ id: WatchID) async -> Int {
        var frames = 0
        for meta in await store.listSegments() where WatchID(stored: meta.watchId) == id {
            frames += await store.readFrames(meta.segmentId).count
        }
        return frames
    }
}
