import Foundation
import Receiver
import WireProtocol

/// The audio companion link as the two-microphone test needs it. `ReceiverService` is the real one.
public protocol DualMicLink: Sendable {
    func sendControlRequest(
        _ build: @escaping @Sendable (Int) -> [UInt8]
    ) async -> AudioReceiverSession.MuseSetupReply
    func setDualMicHandler(
        _ handler: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    ) async
}

extension ReceiverService: DualMicLink {}

/// Records both of the watch's microphones at once and copies the clip to this phone
/// (protocol Section 4.9).
///
/// The watch keeps the clip in its memory and hands out the pieces it is asked for. Every message
/// about it can be lost and any piece can be lost or repeated, so this keeps the ranges it has,
/// asks for the first one missing, and asks again when nothing new has come for a while. A dropped
/// link only pauses that: what has arrived is kept, and the rest is asked for once the watch
/// answers again.
///
/// Nothing runs between tests: the session's handler, the timers and the hold on the phone's
/// sleep all last exactly as long as one call to `record`.
public actor DualMicTestRecorder {
    public struct Request: Equatable, Sendable {
        public var condition: DualMicCondition
        public var passage: DualMicPassage?
        /// Record and copy again until `finish`.
        public var keepRecording: Bool

        public init(
            condition: DualMicCondition, passage: DualMicPassage? = nil, keepRecording: Bool = false
        ) {
            self.condition = condition
            self.passage = passage
            self.keepRecording = keepRecording
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        /// No authorized watch, or it never answered.
        case notConnected
        /// The watch said no: background audio off, low battery, or the microphone in use.
        case refused
        case microphoneFailed
        case noMemory
        /// The watch no longer has the clip.
        case clipGone
        /// Ten minutes without anything new.
        case gaveUp
        case couldNotSave
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case starting
        /// `endsAtMs` is on the injected clock (wall time in the app).
        case recording(endsAtMs: Int64)
        /// `waiting`: the watch is not answering; the copy goes on when it does.
        case copying(percent: Int, waiting: Bool)
        case saved(DualMicClip)
        case failed(Failure)

        public var isActive: Bool {
            switch self {
            case .starting, .recording, .copying: true
            case .idle, .saved, .failed: false
            }
        }
    }

    public nonisolated let phase = StateSubject<Phase>(.idle)

    /// How much one `Read` asks for.
    static let windowBytes = 128 * 1024
    /// With nothing new for this long, whatever is still missing was lost: ask again. Longer than
    /// the second the watch rests when its radio is full.
    static let quietMs: Int64 = 4_000
    static let queryIntervalMs: Int64 = 2_000
    /// While the watch is known to be recording it is asked only this often, in case it ended
    /// early and saying so was lost. More would put needless radio next to the microphones.
    static let recordingQueryIntervalMs: Int64 = 10_000
    static let startWaitMs: Int64 = 10_000
    /// The watch erases a clip this long after it was last read.
    static let giveUpMs: Int64 = 10 * 60_000
    static let retryMs: Int64 = 500
    /// Far above the 48 s the watch can record (3 MB), so a garbled length is never allocated.
    static let maxClipBytes = 16 * 1024 * 1024
    /// `DUAL_MIC_STATE.detail` of a clip that failed for want of memory.
    static let detailNoMemory: UInt8 = 5

    private let link: any DualMicLink
    public nonisolated let store: DualMicClipStore
    private let clock: any ReceiverClock
    private let newClipId: @Sendable () -> UInt32
    private let watchFirmware: @Sendable () -> String?
    private let watchHardware: @Sendable () -> String?
    private let appBuild: String
    private let keepAwake: @Sendable () -> Void
    private let log: @Sendable (String) -> Void

    public init(
        link: any DualMicLink,
        store: DualMicClipStore,
        clock: any ReceiverClock = SystemClock(),
        newClipId: @escaping @Sendable () -> UInt32 = { .random(in: 1...UInt32.max) },
        watchFirmware: @escaping @Sendable () -> String? = { nil },
        watchHardware: @escaping @Sendable () -> String? = { nil },
        appBuild: String = "",
        keepAwake: @escaping @Sendable () -> Void = {},
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.link = link
        self.store = store
        self.clock = clock
        self.newClipId = newClipId
        self.watchFirmware = watchFirmware
        self.watchHardware = watchHardware
        self.appBuild = appBuild
        self.keepAwake = keepAwake
        self.log = log
    }

    // --- one test ------------------------------------------------------------------------------

    private var running = false
    private var finishRequested = false
    private var cancelled = false

    /// The clip being made: its name, and what the watch last said about it.
    private var clipId: UInt32 = 0
    private var latest: DualMicState?
    /// The watch naming a different clip, or none, since it last named this one: the last such
    /// answer, how many there were, and when the first came. One can be left over from before a
    /// Start; another `queryIntervalMs` later means there is no such clip (`isGone`).
    private var stranger: DualMicState?
    private var strangers = 0
    private var firstStrangerAtMs: Int64 = 0
    private var isGone = false
    private var statesHeard = 0
    private var seconds = 0
    private var endsAtMs: Int64 = 0
    /// When the watch last said where the clip stands, or was last asked.
    private var contactAtMs: Int64 = 0

    private var buffer: [UInt8] = []
    private var received = RangeSet<Int>()
    private var receivedBytes = 0
    /// What the last `Read` asked for; filling it wakes `copy`.
    private var window: Range<Int>?
    private var lastNewAtMs: Int64 = 0
    private var lastProgressAtMs: Int64 = 0
    /// The last request found no watch to ask, or a window came back empty.
    private var waitingForWatch = false

    private var signal = OneShot<Bool>()

    /// Records and copies one clip, or one after another with `keepRecording`. Returns when it is
    /// over; `phase` says how it is going and how it ended.
    public func record(_ request: Request) async {
        guard !running else { return }
        running = true
        finishRequested = false
        cancelled = false
        // One consumer, so pieces are taken in the order they arrive.
        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioReceiverSession.DualMicInbound.self)
        await link.setDualMicHandler { continuation.yield($0) }
        let consumer = Task { for await inbound in stream { self.handle(inbound) } }

        let outcome: Phase
        do {
            var clip = try await recordOne(request, after: nil)
            while request.keepRecording && !finishRequested {
                clip = try await recordOne(request, after: clip)
            }
            // Cancelled while the watch was being told: the clip may be deleted by now.
            try checkCancelled()
            outcome = .saved(clip)
        } catch let failure as Failure {
            log("failed: \(failure)")
            outcome = .failed(failure)
        } catch {
            log("cancelled")
            await abandon()
            outcome = .idle
        }

        await link.setDualMicHandler(nil)
        continuation.finish()
        consumer.cancel()
        buffer = []
        received = RangeSet()
        latest = nil
        running = false
        phase.value = outcome
    }

    /// Ends the recording now, keeps what there is, and with `keepRecording` starts no other.
    public func finish() {
        guard running else { return }
        finishRequested = true
        signal.complete(true)
    }

    /// Stops the test and drops the clip.
    public func cancel() {
        guard running else { return }
        cancelled = true
        signal.complete(true)
    }

    /// "Delete All Recordings": every clip, and first the test under way, which saves nothing from
    /// here on. It does not wait for the watch to hear of it.
    public func deleteAllClips() {
        cancel()
        store.deleteAll()
        if !running { phase.value = .idle }
    }

    /// `previous` is the clip before this one when recording on and on.
    private func recordOne(
        _ request: Request, after previous: DualMicClip?
    ) async throws -> DualMicClip {
        clipId = newClipId()
        latest = nil
        forgetStrangers()
        buffer = []
        received = RangeSet()
        window = nil
        waitingForWatch = false
        seconds = request.condition.seconds
        endsAtMs = 0
        lastProgressAtMs = clock.nowMs
        phase.value = .starting
        keepAwake()

        try await start()
        if let previous, finishRequested {
            // Asked to stop between two clips: the one just begun is not wanted.
            await abandon()
            return previous
        }
        let startedAtMs = clock.nowMs
        let (firmware, hardware) = (watchFirmware(), watchHardware())
        log("\(request.condition.rawValue) \(request.passage?.id ?? "-"): recording \(seconds) s")
        let ready = try await awaitReady()
        log("ready: \(ready.totalBytes) bytes, detail \(ready.detail), dropped \(ready.droppedMs) ms, "
            + "overruns \(ready.overruns)")

        let copyStartedAtMs = clock.nowMs
        var pcm = try await copy(ready)
        if Self.crc32(pcm) != ready.crc32 {
            log("CRC mismatch; reading the clip again")
            pcm = try await copy(ready)
        }
        let crcOk = Self.crc32(pcm) == ready.crc32
        log("copied in \((clock.nowMs - copyStartedAtMs) / 1_000) s, CRC \(crcOk ? "ok" : "WRONG")")

        // Nothing suspends between here and the save, so a cancelled test never leaves a file.
        try checkCancelled()
        let info = DualMicClipInfo(
            clipId: clipId, condition: request.condition, passage: request.passage,
            channels: ready.channels, sampleRateHz: Int(ready.sampleRateHz),
            frames: pcm.count / (ready.channels * 2), gainMdb: Int(ready.gainMdb),
            droppedMs: Int(ready.droppedMs), overruns: Int(ready.overruns),
            endDetail: Int(ready.detail), crc32: ready.crc32, crcOk: crcOk,
            startWallMs: ready.startWallMs, watchFirmware: firmware,
            watchHardware: hardware, appBuild: appBuild)
        let clip: DualMicClip
        do {
            clip = try store.save(
                pcm: pcm, info: info,
                recordedAt: Date(timeIntervalSince1970: Double(startedAtMs) / 1_000))
        } catch {
            log("could not save: \(error)")
            throw Failure.couldNotSave
        }
        await discard()
        return clip
    }

    /// CRC-32 as the watch takes it (ISO-HDLC, zlib's).
    public static func crc32(_ pcm: Data) -> UInt32 { ArchiveGzip.crc32(pcm) }

    // --- starting and waiting for the recording to end --------------------------------------------

    private func start() async throws {
        let deadline = clock.nowMs + Self.startWaitMs
        while true {
            try checkCancelled()
            // A lost ACK does not matter once the watch has named this clip.
            if latest != nil { break }
            let reply = await send(.start, seconds: seconds)
            if reply == .ok || latest != nil { break }
            switch reply {
            case .rejected, .other:
                throw Failure.refused
            case .badState:
                // A clip is being recorded: this one, if only the ACK was lost, or one a test
                // that never finished left behind. Ending that one lets this one replace it.
                if await askWhereItStands() == nil, let stranger, stranger.phase == .recording {
                    _ = await send(.stop, clip: stranger.clipId)
                }
            case .ok, .busy, .notSent, .noAnswer:
                break
            }
            if latest != nil { break }
            guard clock.nowMs < deadline else {
                throw reply == .busy || reply == .badState ? Failure.refused : Failure.notConnected
            }
            try await pause(Self.retryMs)
        }
        forgetStrangers()
        contactAtMs = clock.nowMs
        if endsAtMs == 0 { endsAtMs = clock.nowMs + Int64(seconds) * 1_000 }
    }

    /// Waits for the clip to be ready, ending it early when `finish` asks.
    private func awaitReady() async throws -> DualMicState {
        var stopped = false
        while true {
            try checkCancelled()
            if let state = latest {
                if state.phase == .ready {
                    guard state.channels > 0, state.sampleRateHz > 0,
                        (1...Self.maxClipBytes).contains(Int(state.totalBytes))
                    else { throw Failure.microphoneFailed }
                    return state
                }
                if state.phase == .failed {
                    throw state.detail == Self.detailNoMemory
                        ? Failure.noMemory : Failure.microphoneFailed
                }
            }
            // A Start can be acknowledged and still come to nothing.
            if isGone { throw latest == nil ? Failure.microphoneFailed : Failure.clipGone }
            try checkProgress()

            let now = clock.nowMs
            let endedAtMs = endsAtMs + Self.retryMs
            let over = finishRequested || now >= endedAtMs
            if over {
                phase.value = .copying(percent: 0, waiting: waitingForWatch)
            } else if latest != nil {
                // Only once the watch says so: someone starts reading when this does, and words
                // said before the microphones were on would be missing from the clip.
                phase.value = .recording(endsAtMs: endsAtMs)
            }

            if finishRequested && !stopped {
                switch await send(.stop) {
                case .ok:
                    stopped = true
                    contactAtMs = clock.nowMs
                case .badState:
                    // It ended by itself just before: ask at once.
                    stopped = true
                    contactAtMs = 0
                case let reply:
                    waitingForWatch = reply == .notSent
                    try await pause(waitingForWatch ? Self.queryIntervalMs : Self.retryMs)
                }
                continue
            }

            // While it is recording on schedule nothing more is due until it ends.
            let onSchedule = latest?.phase == .recording && strangers == 0 && !over
            var askAtMs = contactAtMs
            if over && !finishRequested { askAtMs = max(askAtMs, endedAtMs) }
            askAtMs += onSchedule ? Self.recordingQueryIntervalMs : Self.queryIntervalMs
            if now >= askAtMs {
                waitingForWatch = await send(.query) == .notSent
                contactAtMs = clock.nowMs
                continue
            }
            try await pause((over ? askAtMs : min(askAtMs, endedAtMs)) - now)
        }
    }

    // --- copying ---------------------------------------------------------------------------------

    private func copy(_ state: DualMicState) async throws -> Data {
        let whole = 0..<Int(state.totalBytes)
        buffer = [UInt8](repeating: 0, count: whole.count)
        received = RangeSet()
        receivedBytes = 0
        lastNewAtMs = clock.nowMs
        lastProgressAtMs = clock.nowMs
        waitingForWatch = false
        publishCopying()

        var refusals = 0
        var confirmed = true
        while let missing = firstMissing(in: whole) {
            try checkCancelled()
            try checkProgress()
            if isGone { throw Failure.clipGone }
            if !confirmed {
                // The link dropped or the watch refused: is the clip still there?
                confirmed = await askWhereItStands()?.phase == .ready
                publishCopying()
                if !confirmed {
                    try await pause(Self.queryIntervalMs)
                    continue
                }
            }
            let next = missing.lowerBound..<min(missing.upperBound, missing.lowerBound + Self.windowBytes)
            window = next
            let askedAtMs = clock.nowMs
            switch await send(.read, offset: UInt32(next.lowerBound), length: UInt32(next.count)) {
            case .ok, .noAnswer:
                try await fill(next, askedAtMs: askedAtMs)
            case .busy:
                try await pause(Self.retryMs)
            case .notSent:
                waitingForWatch = true
                confirmed = false
                publishCopying()
                try await pause(Self.queryIntervalMs)
            case .badState, .rejected, .other:
                refusals += 1
                if refusals >= 5 { throw Failure.clipGone }
                confirmed = false
            }
        }
        window = nil
        return Data(buffer)
    }

    /// Returns once `wanted` is complete, or nothing new has come for `quietMs`.
    private func fill(_ wanted: Range<Int>, askedAtMs: Int64) async throws {
        while firstMissing(in: wanted) != nil {
            let quietUntilMs = max(askedAtMs, lastNewAtMs) + Self.quietMs
            let leftMs = quietUntilMs - clock.nowMs
            if leftMs <= 0 {
                if lastNewAtMs < askedAtMs { waitingForWatch = true }
                publishCopying()
                return
            }
            try await pause(leftMs)
        }
    }

    private func firstMissing(in range: Range<Int>) -> Range<Int>? {
        var gaps = RangeSet(range)
        gaps.subtract(received)
        return gaps.ranges.first
    }

    private func publishCopying() {
        let percent = buffer.isEmpty ? 0 : receivedBytes * 100 / buffer.count
        phase.value = .copying(percent: percent, waiting: waitingForWatch)
    }

    // --- from the watch ----------------------------------------------------------------------------

    private func handle(_ inbound: AudioReceiverSession.DualMicInbound) {
        keepAwake()
        switch inbound {
        case .state(let state):
            guard state.clipId == clipId, state.phaseRaw != DualMicState.Phase.none.rawValue else {
                let now = clock.nowMs
                if strangers == 0 { firstStrangerAtMs = now }
                strangers += 1
                stranger = state
                isGone = strangers > 1 && now - firstStrangerAtMs >= Self.queryIntervalMs
                contactAtMs = now
                signal.complete(true)
                return
            }
            forgetStrangers()
            statesHeard += 1
            waitingForWatch = false
            contactAtMs = clock.nowMs
            if state.phase != latest?.phase || state.totalBytes != latest?.totalBytes {
                lastProgressAtMs = clock.nowMs
            }
            if state.phase == .recording { noteElapsed(state) }
            latest = state
            signal.complete(true)
        case .audio(let piece):
            take(piece)
        }
    }

    private func forgetStrangers() {
        stranger = nil
        strangers = 0
        isGone = false
    }

    /// Lines the countdown up with how much the watch says it has recorded.
    private func noteElapsed(_ state: DualMicState) {
        let bytesPerSecond = Int64(state.sampleRateHz) * Int64(state.channels) * 2
        guard bytesPerSecond > 0 else { return }
        let elapsedMs = Int64(state.totalBytes) * 1_000 / bytesPerSecond
        let ends = clock.nowMs + Int64(seconds) * 1_000 - elapsedMs
        if latest == nil || abs(ends - endsAtMs) > 1_000 { endsAtMs = ends }
    }

    private func take(_ piece: DualMicAudio) {
        let lower = Int(piece.offset)
        let upper = lower + piece.data.count
        guard piece.clipId == clipId, !piece.data.isEmpty, upper <= buffer.count else { return }
        var new = RangeSet(lower..<upper)
        new.subtract(received)
        guard !new.isEmpty else { return }
        buffer.withUnsafeMutableBytes {
            UnsafeMutableRawBufferPointer(rebasing: $0[lower..<upper]).copyBytes(from: piece.data)
        }
        received.insert(contentsOf: lower..<upper)
        receivedBytes += new.ranges.reduce(0) { $0 + $1.count }
        lastNewAtMs = clock.nowMs
        lastProgressAtMs = clock.nowMs
        waitingForWatch = false
        publishCopying()
        if let window, firstMissing(in: window) == nil { signal.complete(true) }
    }

    // --- to the watch ------------------------------------------------------------------------------

    private func send(
        _ operation: DualMicOperation, seconds: Int = 0, clip: UInt32? = nil, offset: UInt32 = 0,
        length: UInt32 = 0
    ) async -> AudioReceiverSession.MuseSetupReply {
        keepAwake()
        let clip = operation == .query ? 0 : clip ?? clipId
        return await link.sendControlRequest { token in
            DualMicTest(
                requestToken: token, operation: operation, seconds: seconds, clipId: clip,
                offset: offset, length: length
            ).encode()
        }
    }

    /// Asks, and waits a moment for the answer. Nil when none came about this clip.
    private func askWhereItStands() async -> DualMicState? {
        let heardBefore = statesHeard
        let strangersBefore = strangers
        let reply = await send(.query)
        waitingForWatch = reply == .notSent
        guard reply == .ok || reply == .noAnswer else { return nil }
        let deadline = clock.nowMs + Self.queryIntervalMs
        while statesHeard == heardBefore && strangers == strangersBefore && !cancelled {
            let leftMs = deadline - clock.nowMs
            if leftMs <= 0 { return nil }
            guard (try? await pause(leftMs)) != nil else { return nil }
        }
        return statesHeard == heardBefore ? nil : latest
    }

    /// The clip is on the phone; the watch can have its memory back. It erases the clip by
    /// itself in ten minutes if this is lost.
    private func discard() async {
        for _ in 0..<3 {
            guard await send(.discard) == .busy else { return }
            try? await clock.sleep(ms: Self.retryMs)
        }
    }

    private func abandon() async {
        if latest?.phase != .ready { _ = await send(.stop) }
        _ = await send(.discard)
    }

    // --- waiting -----------------------------------------------------------------------------------

    /// Sleeps for `ms`, or until something arrives that a loop is waiting for.
    private func pause(_ ms: Int64) async throws {
        try checkCancelled()
        let signal = OneShot<Bool>()
        self.signal = signal
        let clock = self.clock
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await signal.value() }
            group.addTask { try? await clock.sleep(ms: ms) }
            await group.next()
            group.cancelAll()
        }
        try checkCancelled()
    }

    private func checkCancelled() throws {
        if cancelled || Task.isCancelled { throw CancellationError() }
    }

    private func checkProgress() throws {
        if clock.nowMs - lastProgressAtMs >= Self.giveUpMs { throw Failure.gaveUp }
    }
}
