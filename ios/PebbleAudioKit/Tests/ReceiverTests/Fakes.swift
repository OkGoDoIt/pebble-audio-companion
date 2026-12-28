import Foundation
import Receiver
import SegmentStore
import WireProtocol

// Port of `core/transport/src/commonTest/.../Fakes.kt`.

enum FakeLinkError: Error {
    case linkDead
    /// The real link's refusal of a second concurrent Info read.
    case operationInFlight
}

/// Scripted `AudioGattLink`: tests push bytes in and capture control writes.
final class FakeAudioGattLink: AudioGattLink, @unchecked Sendable {
    let linkState = StateSubject<LinkState>(.disconnected)
    var connectionState: StateSubject<LinkState> { linkState }

    let failureState = StateSubject<ConnectFailure?>(nil)
    var lastFailure: StateSubject<ConnectFailure?> { failureState }

    private let lock = NSLock()
    private var _controlWrites: [[UInt8]] = []
    private var _failControlWrites = false
    private var _resyncCount = 0
    private var _infoBytes: [UInt8]
    private var _infoReads = 0
    private var _failInfoReads = false
    private var _isIdle = false

    /// Notification channels report parks and wakes so `TestClock.settle()` knows when the
    /// session's consumer loops have finished with a message and asked for the next one.
    private let scheduler: TestScheduler
    private let controlChannel: TrackedByteChannel
    private let dataChannel: TrackedByteChannel

    init(scheduler: TestScheduler, infoBytes: [UInt8] = FakeAudioGattLink.defaultInfo().encode()) {
        self.scheduler = scheduler
        controlChannel = TrackedByteChannel(scheduler: scheduler)
        dataChannel = TrackedByteChannel(scheduler: scheduler)
        _infoBytes = infoBytes
    }

    /// Raw control writes seen by the watch.
    var controlWrites: [[UInt8]] { lock.withLock { _controlWrites } }

    /// When set, control writes throw to simulate a dead link (no ACK ever returns).
    var failControlWrites: Bool {
        get { lock.withLock { _failControlWrites } }
        set { lock.withLock { _failControlWrites = newValue } }
    }

    /// Number of times the session forced a stale-link resync.
    var resyncCount: Int { lock.withLock { _resyncCount } }

    var infoBytes: [UInt8] {
        get { lock.withLock { _infoBytes } }
        set { lock.withLock { _infoBytes = newValue } }
    }

    /// How many times the session has asked the watch what it is doing.
    var infoReads: Int { lock.withLock { _infoReads } }

    /// When set, Info reads throw — a link the platform still calls connected but which the watch
    /// is no longer answering on.
    var failInfoReads: Bool {
        get { lock.withLock { _failInfoReads } }
        set { lock.withLock { _failInfoReads = newValue } }
    }

    /// How long an Info read takes, on `readClock`. Zero (the default) answers at once, which is
    /// what every older test assumes; anything else opens the window in which the real link's
    /// one-read-in-flight rule can refuse a second read.
    private var _infoReadLatencyMs: Int64 = 0
    private var _readClock: TestClock?
    private var _infoReadInFlight = false

    func setInfoReadLatency(_ ms: Int64, on clock: TestClock) {
        lock.withLock {
            _infoReadLatencyMs = ms
            _readClock = clock
        }
    }

    func readInfo() async throws -> [UInt8] {
        scheduler.noteEvent()
        let (latency, clock): (Int64, TestClock?) = try lock.withLock {
            _infoReads += 1
            if _failInfoReads { throw FakeLinkError.linkDead }
            // `CoreBluetoothAudioGattLink.readInfo`: ONE Info read in flight; a second is refused.
            if _infoReadInFlight { throw FakeLinkError.operationInFlight }
            _infoReadInFlight = _infoReadLatencyMs > 0
            return (_infoReadLatencyMs, _readClock)
        }
        if latency > 0, let clock {
            defer { lock.withLock { _infoReadInFlight = false } }
            try await clock.sleep(ms: latency)
        }
        return lock.withLock { _infoBytes }
    }

    func writeControl(_ message: [UInt8]) async throws {
        scheduler.noteEvent()
        try lock.withLock {
            if _failControlWrites { throw FakeLinkError.linkDead }
            _controlWrites.append(message)
        }
    }

    func resync() {
        scheduler.noteEvent()
        lock.withLock { _resyncCount += 1 }
    }

    /// Times the session has told the link its watch authorized this phone.
    var acceptedCount: Int { lock.withLock { _acceptedCount } }
    private var _acceptedCount = 0

    func watchAcceptedPhone() { lock.withLock { _acceptedCount += 1 } }

    let deviceName = StateSubject<String?>(nil)
    let watchBatteryPercent = StateSubject<Int?>(nil)
    let watchFirmwareRevision = StateSubject<String?>(nil)
    let watchHardware = StateSubject<WatchHardware>(WatchHardware())

    private var _connects = 0
    private var _forgets = 0
    /// Times the link was asked to dial, and to forget its watch.
    var connects: Int { lock.withLock { _connects } }
    var forgets: Int { lock.withLock { _forgets } }

    func connect() { lock.withLock { _connects += 1 } }
    func disconnect() { linkState.value = .disconnected }
    func setIdle(_ isIdle: Bool) { lock.withLock { _isIdle = isIdle } }
    var isIdle: Bool { lock.withLock { _isIdle } }
    func forgetWatch() { lock.withLock { _forgets += 1 } }

    var controlNotifications: AsyncStream<[UInt8]> { controlChannel.stream() }
    var dataNotifications: AsyncStream<[UInt8]> { dataChannel.stream() }

    func pushControl(_ message: AudioCompanionMessage) {
        controlChannel.send(message.encode())
    }

    func pushControlBytes(_ bytes: [UInt8]) {
        controlChannel.send(bytes)
    }

    func pushData(_ message: AudioCompanionMessage) {
        dataChannel.send(message.encode())
    }

    func pushDataBytes(_ bytes: [UInt8]) {
        dataChannel.send(bytes)
    }

    static func defaultInfo(
        serviceStateRaw: UInt8 = 2,
        flags: Int = ProtocolConstants.infoFlagReceiverAuthorized | ProtocolConstants.infoFlagEnabled,
        watchCapabilities: UInt32 = 0
    ) -> InfoSnapshot {
        InfoSnapshot(
            infoVersion: 1,
            protocolMin: 1,
            protocolMax: 1,
            serviceStateRaw: serviceStateRaw,
            codecBitmap: ProtocolConstants.codecBitmapSpeexWideband,
            flags: flags,
            watchCapabilities: watchCapabilities,
            fwVersionPacked: (4 << 24) | (9 << 16) | 2
        )
    }
}

enum SinkEvent: Equatable {
    case open(StreamStart)
    case append(streamId: UInt32, frames: [SegmentFrame])
    case gap(streamId: UInt32, gap: GapRecord)
    case close(SegmentCloseReason)
    case streamTime(streamId: UInt32, sampleIndex: UInt64, wallMs: Int64)
}

final class FakeSegmentSink: SegmentSink, @unchecked Sendable {
    private let lock = NSLock()
    private let scheduler: TestScheduler
    private var _events: [SinkEvent] = []
    private var _open = false

    init(scheduler: TestScheduler) {
        self.scheduler = scheduler
    }

    var events: [SinkEvent] { lock.withLock { _events } }
    var isOpen: Bool { lock.withLock { _open } }

    /// Makes the sink fail, so the "a disk write threw" path is reachable from a test.
    ///
    /// `SegmentStore` throws from every durable write — the file append, the fsync, the atomic
    /// sidecar write, opening the log — as well as deliberately for `noOpenSegment` and
    /// `streamMismatch`. Without a fake that can throw, none of the recovery below it had a test.
    struct InducedFailure: Error {}
    private var _failAppends = false
    var failAppends: Bool {
        get { lock.withLock { _failAppends } }
        set { lock.withLock { _failAppends = newValue } }
    }

    /// Appends are no longer fsynced one by one; the flush happens immediately before a CHECKPOINT,
    /// because that is what authorizes the watch to free its spool. A flush that fails must
    /// therefore stop the checkpoint.
    private var _failFlush = false
    var failFlush: Bool {
        get { lock.withLock { _failFlush } }
        set { lock.withLock { _failFlush = newValue } }
    }
    private var _flushes = 0
    var flushes: Int { lock.withLock { _flushes } }

    func flush() async throws {
        scheduler.noteEvent()
        if failFlush { throw InducedFailure() }
        lock.withLock { _flushes += 1 }
    }

    /// What `openSegment` answers: nil ("nothing stored for this stream") unless a test sets
    /// what a real store would say for a resumed one.
    private var _continuation: StreamContinuation?
    var continuation: StreamContinuation? {
        get { lock.withLock { _continuation } }
        set { lock.withLock { _continuation = newValue } }
    }

    @discardableResult
    func openSegment(
        start: StreamStart, receivedAtMs: Int64, provenance: SegmentProvenance?
    ) async throws -> StreamContinuation? {
        scheduler.noteEvent()
        return lock.withLock {
            _events.append(.open(start))
            _open = true
            return _continuation
        }
    }

    func appendFrames(streamId: UInt32, frames: [SegmentFrame]) async throws -> [SegmentFrame] {
        scheduler.noteEvent()
        if failAppends { throw InducedFailure() }
        lock.withLock { _events.append(.append(streamId: streamId, frames: frames)) }
        return frames
    }

    func recordGap(streamId: UInt32, gap: GapRecord) async throws {
        scheduler.noteEvent()
        lock.withLock { _events.append(.gap(streamId: streamId, gap: gap)) }
    }

    func noteCapturedBy(_ source: CapturedByMeta) async {}

    func noteStreamTime(streamId: UInt32, sampleIndex: UInt64, wallMs: Int64) async throws {
        scheduler.noteEvent()
        lock.withLock {
            _events.append(.streamTime(streamId: streamId, sampleIndex: sampleIndex, wallMs: wallMs))
        }
    }

    func closeSegment(reason: SegmentCloseReason) async throws {
        scheduler.noteEvent()
        lock.withLock {
            guard _open else { return }
            _events.append(.close(reason))
            _open = false
        }
    }

    var opens: [StreamStart] {
        events.compactMap { if case .open(let start) = $0 { return start } else { return nil } }
    }

    var appends: [[SegmentFrame]] {
        events.compactMap { if case .append(_, let frames) = $0 { return frames } else { return nil } }
    }

    var gaps: [GapRecord] {
        events.compactMap { if case .gap(_, let gap) = $0 { return gap } else { return nil } }
    }

    var closes: [SegmentCloseReason] {
        events.compactMap { if case .close(let reason) = $0 { return reason } else { return nil } }
    }
}

final class FakeReceiverPolicy: ReceiverPolicy, @unchecked Sendable {
    private let lock = NSLock()
    private var _flags: UInt32
    private var _freeKb: UInt32

    init(flags: UInt32 = 0, freeKb: UInt32 = 870_400) {
        _flags = flags
        _freeKb = freeKb
    }

    var flags: UInt32 {
        get { lock.withLock { _flags } }
        set { lock.withLock { _flags = newValue } }
    }

    var freeKb: UInt32 {
        get { lock.withLock { _freeKb } }
        set { lock.withLock { _freeKb = newValue } }
    }

    func receiverFlags() -> UInt32 { flags }
    func freeStorageHintKb() -> UInt32 { freeKb }
}

final class FakeResumeStore: ReceiverResumeStore, @unchecked Sendable {
    private let lock = NSLock()
    private let scheduler: TestScheduler
    private var _saved: ReceiverResumeState?
    private var _history: [ReceiverResumeState] = []

    init(scheduler: TestScheduler) {
        self.scheduler = scheduler
    }

    var saved: ReceiverResumeState? { lock.withLock { _saved } }
    var history: [ReceiverResumeState] { lock.withLock { _history } }

    func save(_ state: ReceiverResumeState) async {
        scheduler.noteEvent()
        lock.withLock {
            _saved = state
            _history.append(state)
        }
    }

    func load() async -> ReceiverResumeState? {
        scheduler.noteEvent()
        return saved
    }

    func clear() async {
        scheduler.noteEvent()
        lock.withLock { _saved = nil }
    }
}
