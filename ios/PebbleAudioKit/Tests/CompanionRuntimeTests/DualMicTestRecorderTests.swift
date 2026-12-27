import CompanionRuntime
import Foundation
import Receiver
import Testing
import WireProtocol
import zlib

// The two-microphone test, end to end against a watch that behaves the way the radio does:
// pieces go missing, come twice and out of order, messages about the clip are lost, and the link
// drops. Whatever happens on the way, the WAV has to be the clip, sample for sample.
@Suite struct DualMicTestRecorderTests {
    /// Two and a half windows of stereo, every frame different and the two channels never equal.
    private static let source: [UInt8] = (0..<82_501).flatMap { frame -> [UInt8] in
        let first = Int16(truncatingIfNeeded: frame), second = Int16(truncatingIfNeeded: ~frame &* 3)
        return [first, second].flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
    }

    private final class Fixture {
        let clock = TestClock()
        let watch: FakeDualMicWatch
        let store: DualMicClipStore
        let recorder: DualMicTestRecorder
        let phases = PhaseLog()
        private let follower: Task<Void, Never>

        init(clipIds: [UInt32] = [0x0BAD_CAFE, 0x0BAD_CAFF, 0x0BAD_CB00, 0x0BAD_CB01]) {
            watch = FakeDualMicWatch(clock: clock, source: DualMicTestRecorderTests.source)
            store = DualMicClipStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("mic-tests-\(UUID().uuidString)", isDirectory: true))
            let ids = IdSequence(clipIds)
            recorder = DualMicTestRecorder(
                link: watch, store: store, clock: clock, newClipId: { ids.next() },
                watchFirmware: { "v4.48.0-test" }, watchHardware: { "getafix_dvt2" },
                appBuild: "test-build")
            let stream = recorder.phase.stream()
            follower = Task { [phases] in for await phase in stream { phases.append(phase) } }
        }

        deinit {
            follower.cancel()
            try? FileManager.default.removeItem(at: store.directory)
        }

        /// Runs one test to its end in virtual time and returns how it ended.
        func run(
            _ request: DualMicTestRecorder.Request, limitMs: Int64 = 20 * 60_000,
            step: Int64 = 500, each: (() async -> Void)? = nil
        ) async -> DualMicTestRecorder.Phase {
            let recorder = self.recorder
            let done = OneShot<Bool>()
            Task {
                await recorder.record(request)
                done.complete(true)
            }
            let deadline = clock.nowMs + limitMs
            while !done.isCompleted && clock.nowMs < deadline {
                await clock.advance(by: step)
                // The clock settles by yielding, which a busy machine can outrun.
                try? await Task.sleep(for: .milliseconds(1))
                await each?()
            }
            #expect(done.isCompleted, "the test never ended")
            return recorder.phase.value
        }
    }

    private static let reading = DualMicTestRecorder.Request(
        condition: .quietRoom, passage: DualMicPassage.all[0])

    @Test func aClipArrivesWholeThroughLostRepeatedAndReorderedPieces() async throws {
        let fx = Fixture()
        fx.watch.faults = .init(
            loseStates: [0, 1], losePieces: true, repeatPieces: true, reorderPieces: true,
            busyReads: 2)
        let outcome = await fx.run(Self.reading)
        guard case .saved(let clip) = outcome else {
            Issue.record("ended as \(outcome)")
            return
        }

        let wav = try Data(contentsOf: clip.wav)
        #expect(Array(wav.dropFirst(44)) == Self.source)
        #expect(Array(wav[20..<24]) == [1, 0, 2, 0], "PCM, two channels")
        #expect(Array(wav[24..<28]) == [0x80, 0x3E, 0, 0], "16 kHz")
        #expect(Array(wav[28..<36]) == [0x00, 0xFA, 0, 0, 4, 0, 16, 0], "64,000 bytes a second")

        #expect(clip.name.hasSuffix("-quiet_room-0badcafe"))
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: clip.json)) as? [String: Any])
        #expect(Set(json.keys) == [
            "schema", "clip_id", "condition", "passage_id", "reference_text", "channels",
            "sample_rate_hz", "frames", "gain_mdb", "dropped_ms", "overruns", "end_detail", "crc32",
            "crc_ok", "start_wall_ms", "watch_firmware", "watch_hardware",
            "app_build",
        ])
        #expect(json["clip_id"] as? Int == 0x0BAD_CAFE)
        #expect(json["reference_text"] as? String == DualMicPassage.all[0].text)
        #expect(json["frames"] as? Int == 82_501)
        #expect(json["gain_mdb"] as? Int == -1_500)
        #expect(json["crc_ok"] as? Bool == true)
        #expect(json["watch_firmware"] as? String == "v4.48.0-test")
        #expect(json["watch_hardware"] as? String == "getafix_dvt2")
        for url in [clip.wav, clip.json, fx.store.directory] {
            #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }

        // A fresh look at the folder finds the same clip.
        let reopened = DualMicClipStore(directory: fx.store.directory)
        reopened.reload()
        #expect(reopened.clips.value.map(\.info) == [clip.info])

        // The watch has its memory back, and nothing is left running or listening.
        #expect(fx.watch.operations.last == .discard)
        #expect(!fx.watch.hasHandler)
        let sent = fx.watch.operations.count
        await fx.clock.advance(by: 60 * 60_000)
        #expect(fx.watch.operations.count == sent)
    }

    @Test func aDroppedLinkPausesTheCopyAndKeepsWhatArrived() async throws {
        let fx = Fixture()
        fx.watch.faults = .init(dropLinkAtByte: 200_000, linkDownMs: 3 * 60_000)
        let outcome = await fx.run(Self.reading)
        guard case .saved(let clip) = outcome else {
            Issue.record("ended as \(outcome)")
            return
        }
        #expect(try Data(contentsOf: clip.wav).dropFirst(44).elementsEqual(Self.source))
        #expect(fx.phases.all.contains { if case .copying(let done, true) = $0 { done > 50 } else { false } })
        // Asked where the clip stood, then only for what was missing.
        let after = fx.watch.requests.drop { !$0.afterReconnect }
        #expect(after.first?.operation == .query)
        #expect(after.first { $0.operation == .read }?.offset == 199_072, "the last whole piece before the drop")
    }

    @Test func aLinkThatStaysDownOrAClipThatIsGoneEndsPlainly() async {
        let down = Fixture()
        down.watch.faults = .init(dropLinkAtByte: 200_000, linkDownMs: .max)
        let started = down.clock.nowMs
        #expect(await down.run(Self.reading) == .failed(.gaveUp))
        #expect(down.clock.nowMs - started >= 10 * 60_000)
        #expect(down.store.clips.value.isEmpty)

        let gone = Fixture()
        gone.watch.faults = .init(dropLinkAtByte: 200_000, linkDownMs: 60_000, forgetWhileDown: true)
        #expect(await gone.run(Self.reading) == .failed(.clipGone))
        #expect(!gone.watch.hasHandler)
    }

    /// One bad pass is read again and comes out right; two are saved and say so.
    @Test(arguments: [1, 2]) func aChecksumMismatchIsReadOnceMore(badPasses: Int) async throws {
        let fx = Fixture()
        fx.watch.faults = .init(corruptPasses: badPasses)
        let outcome = await fx.run(Self.reading)
        guard case .saved(let clip) = outcome else {
            Issue.record("ended as \(outcome)")
            return
        }
        #expect(clip.info.crcOk == (badPasses == 1))
        #expect(try Data(contentsOf: clip.wav).dropFirst(44).elementsEqual(Self.source) == (badPasses == 1))
        #expect(fx.watch.requests.filter { $0.operation == .read && $0.offset == 0 }.count == 2)
    }

    @Test func aRefusedOrUnansweredStartSaysWhy() async {
        let refused = Fixture()
        refused.watch.faults = .init(startReplies: [.busy, .rejected])
        #expect(await refused.run(Self.reading) == .failed(.refused))
        #expect(refused.watch.operations == [.start, .start])

        let away = Fixture()
        away.watch.linkDown = true
        #expect(await away.run(Self.reading, limitMs: 30_000) == .failed(.notConnected))

        let silent = Fixture()
        silent.watch.faults = .init(failRecording: true)
        #expect(await silent.run(Self.reading) == .failed(.microphoneFailed))

        // Acknowledged, and then the watch has never heard of it.
        let nothing = Fixture()
        nothing.watch.faults = .init(ignoreStart: true)
        #expect(await nothing.run(Self.reading, limitMs: 30_000) == .failed(.microphoneFailed))
        #expect(nothing.watch.operations == [.start, .query, .query])

        // A clip a test that never finished left recording is ended, and this one replaces it.
        let leftover = Fixture()
        leftover.watch.startLeftoverRecording(clipId: 77)
        guard case .saved = await leftover.run(Self.reading) else {
            Issue.record("the leftover recording blocked this one")
            return
        }
        #expect(leftover.watch.requests.first { $0.operation == .stop }?.clipId == 77)
    }

    @Test func doneEndsEarlyAndKeepRecordingRunsUntilStopped() async throws {
        let done = Fixture()
        let early = await done.run(Self.reading) { [recorder = done.recorder, clock = done.clock] in
            if clock.nowMs == 20_000 { await recorder.finish() }
        }
        guard case .saved(let clip) = early else {
            Issue.record("ended as \(early)")
            return
        }
        #expect(clip.info.endDetail == 1)
        #expect(clip.recordedAt.timeIntervalSince1970 < 10)
        #expect(done.watch.operations.filter { $0 == .query }.count <= 3, "quiet while recording")

        // Stopped during its third recording: that one is kept, and there is no fourth.
        #expect(DualMicCondition.allCases.map(\.rawValue) == [
            "quiet_room", "noisy_room", "walking", "across_the_room", "conversation",
            "speaker_playback", "find_the_microphones",
        ])
        #expect(DualMicCondition.allCases.filter(\.canRepeat) == [.conversation, .speakerPlayback])
        let endless = Fixture()
        let outcome = await endless.run(
            .init(condition: .conversation, keepRecording: true)
        ) { [watch = endless.watch, recorder = endless.recorder] in
            if watch.operations.filter({ $0 == .start }).count == 3 { await recorder.finish() }
        }
        guard case .saved = outcome else {
            Issue.record("ended as \(outcome)")
            return
        }
        #expect(endless.store.clips.value.count == 3)
        #expect(endless.store.clips.value.allSatisfy { $0.info.referenceText == nil && $0.seconds > 0 })
        #expect(endless.watch.operations.filter { $0 == .start }.count == 3)

        // Cancelled: nothing is kept, on either side.
        let cancelled = Fixture()
        let nothing = await cancelled.run(Self.reading) { [recorder = cancelled.recorder, clock = cancelled.clock] in
            if clock.nowMs == 5_000 { await recorder.cancel() }
        }
        #expect(nothing == .idle)
        #expect(cancelled.watch.operations.suffix(2) == [.stop, .discard])
        #expect(cancelled.store.clips.value.isEmpty)
    }

    /// Each passage is read once before any is read again, separately for each condition, and
    /// deleting a clip brings its passage back.
    @Test func theNextPassageIsTheFirstUnreadOne() throws {
        let passages = DualMicPassage.all
        #expect(passages.map(\.id) == (1...16).map { String(format: "p%02d", $0) })
        for passage in passages {
            let words = passage.text.split(separator: " ")
            #expect((85...100).contains(words.count), "\(passage.id) has \(words.count) words")
            #expect(!passage.text.contains { $0.isNumber || $0.isNewline }, "\(passage.id)")
        }

        let store = DualMicClipStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("mic-tests-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        for (index, passage) in passages.enumerated() {
            #expect(DualMicCondition.quietRoom.nextPassage(after: store.clips.value) == passage)
            try store.save(
                pcm: Data(count: 8),
                info: .sample(clipId: UInt32(index + 1), passage: passage),
                recordedAt: Date(timeIntervalSince1970: Double(1_750_000_000 + index * 60)))
        }
        #expect(DualMicCondition.quietRoom.nextPassage(after: store.clips.value) == passages[0])
        #expect(DualMicCondition.walking.nextPassage(after: store.clips.value) == passages[0])
        #expect(DualMicCondition.findMicrophones.nextPassage(after: store.clips.value) == nil)
        #expect(store.clips.value.first?.info.passageId == "p16", "newest first")

        store.delete(try #require(store.clips.value.first { $0.info.passageId == "p07" }))
        #expect(DualMicCondition.quietRoom.nextPassage(after: store.clips.value)?.id == "p07")
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).count == 30)
        store.deleteAll()
        #expect(store.clips.value.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    }
}

extension DualMicClipInfo {
    static func sample(clipId: UInt32, passage: DualMicPassage? = nil) -> DualMicClipInfo {
        DualMicClipInfo(
            clipId: clipId, condition: .quietRoom, passage: passage, channels: 2,
            sampleRateHz: 16_000, frames: 2, gainMdb: 0, droppedMs: 0, overruns: 0, endDetail: 0,
            crc32: 0, crcOk: true, startWallMs: 0, watchFirmware: nil, appBuild: "test")
    }
}

private final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [DualMicTestRecorder.Phase] = []
    func append(_ phase: DualMicTestRecorder.Phase) { lock.withLock { phases.append(phase) } }
    var all: [DualMicTestRecorder.Phase] { lock.withLock { phases } }
}

private final class IdSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [UInt32]
    init(_ ids: [UInt32]) { self.ids = ids }
    func next() -> UInt32 { lock.withLock { ids.removeFirst() } }
}

/// The watch's side of Section 4.9, with the faults a radio has.
final class FakeDualMicWatch: DualMicLink, @unchecked Sendable {
    struct Faults {
        /// Which DUAL_MIC_STATE messages never arrive, by order of sending.
        var loseStates: Set<Int> = []
        /// Some pieces are lost the first time they are sent.
        var losePieces = false
        var repeatPieces = false
        var reorderPieces = false
        var busyReads = 0
        var startReplies: [AudioReceiverSession.MuseSetupReply] = []
        var failRecording = false
        /// Start is acknowledged and nothing comes of it.
        var ignoreStart = false
        /// Full reads whose first piece arrives with a wrong bit.
        var corruptPasses = 0
        /// The link drops once this much of the clip has been sent.
        var dropLinkAtByte: Int?
        var linkDownMs: Int64 = 0
        var forgetWhileDown = false
    }

    struct Request {
        let operation: DualMicOperation
        let clipId: UInt32
        let offset: Int
        let afterReconnect: Bool
    }

    private static let pieceBytes = 2_000

    private let clock: TestClock
    private let source: [UInt8]
    private let lock = NSRecursiveLock()
    private var handler: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    private var _requests: [Request] = []
    private var _faults = Faults()
    private var _linkDown = false
    private var reconnected = false
    private var statesSent = 0
    private var piecesSent: Set<Int> = []
    private var token = 0

    private var clipId: UInt32 = 0
    private var phase = DualMicState.Phase.none
    private var detail: UInt8 = 0
    private var clip: [UInt8] = []
    private var recordingEnds: Task<Void, Never>?

    init(clock: TestClock, source: [UInt8]) {
        self.clock = clock
        self.source = source
    }

    var faults: Faults {
        get { lock.withLock { _faults } }
        set { lock.withLock { _faults = newValue } }
    }
    var linkDown: Bool {
        get { lock.withLock { _linkDown } }
        set { lock.withLock { _linkDown = newValue } }
    }
    var requests: [Request] { lock.withLock { _requests } }
    var operations: [DualMicOperation] { requests.map(\.operation) }
    var hasHandler: Bool { lock.withLock { handler != nil } }

    func startLeftoverRecording(clipId: UInt32) {
        lock.withLock {
            self.clipId = clipId
            phase = .recording
        }
    }

    func setDualMicHandler(
        _ handler: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    ) async {
        lock.withLock { self.handler = handler }
    }

    func sendControlRequest(
        _ build: @escaping @Sendable (Int) -> [UInt8]
    ) async -> AudioReceiverSession.MuseSetupReply {
        lock.withLock {
            token = token % 255 + 1
            guard case .decoded(let decoded) = AudioCompanionProtocol.decodeControlIn(build(token)),
                let message = decoded as? DualMicTest,
                let operation = DualMicOperation(rawValue: message.operationRaw)
            else { return .rejected }
            if _linkDown { return .notSent }
            _requests.append(
                Request(
                    operation: operation, clipId: message.clipId, offset: Int(message.offset),
                    afterReconnect: reconnected))
            switch operation {
            case .start:
                if !_faults.startReplies.isEmpty {
                    let reply = _faults.startReplies.removeFirst()
                    if reply != .ok { return reply }
                }
                if phase == .recording { return .badState }
                if _faults.ignoreStart { return .ok }
                begin(message.clipId, seconds: message.seconds)
                return .ok
            case .stop:
                guard phase == .recording, message.clipId == clipId else { return .badState }
                recordingEnds?.cancel()
                end(detail: 1, clip: Array(source.prefix(source.count / 8 * 4)))
                return .ok
            case .query:
                sendState()
                return .ok
            case .read:
                guard phase == .ready, message.clipId == clipId else { return .badState }
                if _faults.busyReads > 0 {
                    _faults.busyReads -= 1
                    return .busy
                }
                serve(from: Int(message.offset), count: Int(message.length))
                return .ok
            case .discard:
                guard phase != .recording else { return .badState }
                forget()
                return .ok
            }
        }
    }

    private func begin(_ id: UInt32, seconds: Int) {
        clipId = id
        phase = .recording
        piecesSent = []
        clip = []
        sendState()
        let fails = _faults.failRecording
        recordingEnds = Task { [weak self, clock] in
            guard (try? await clock.sleep(ms: fails ? 1_000 : Int64(seconds) * 1_000)) != nil,
                let self
            else { return }
            self.lock.withLock {
                if fails {
                    self.phase = .failed
                    self.detail = 4
                    self.sendState()
                } else {
                    self.end(detail: 0, clip: self.source)
                }
            }
        }
    }

    private func end(detail: UInt8, clip: [UInt8]) {
        phase = .ready
        self.detail = detail
        self.clip = clip
        sendState()
    }

    private func forget() {
        phase = .none
        clipId = 0
        clip = []
    }

    private func sendState() {
        defer { statesSent += 1 }
        guard !_linkDown, !_faults.loseStates.contains(statesSent) else { return }
        let crc = clip.withUnsafeBufferPointer {
            zlib.crc32(0, $0.baseAddress, UInt32($0.count))
        }
        handler?(.state(
            DualMicState(
                phaseRaw: phase.rawValue, detail: detail, channels: 2, clipId: clipId,
                sampleRateHz: 16_000, totalBytes: UInt32(clip.count), crc32: UInt32(crc),
                droppedMs: 0, overruns: 0, gainMdb: -1_500, startWallMs: 1_790_000_000_000)))
    }

    /// Sends the window's pieces with whatever is wrong with the radio today.
    private func serve(from offset: Int, count: Int) {
        let end = min(offset + count, clip.count)
        var pieces: [Range<Int>] = stride(from: offset, to: end, by: Self.pieceBytes).map {
            $0..<min($0 + Self.pieceBytes, end)
        }
        if _faults.reorderPieces {
            for i in stride(from: 0, to: pieces.count - 1, by: 2) { pieces.swapAt(i, i + 1) }
        }
        for piece in pieces {
            if let limit = _faults.dropLinkAtByte, piece.upperBound > limit {
                _faults.dropLinkAtByte = nil
                dropLink()
                return
            }
            let index = piece.lowerBound / Self.pieceBytes
            let firstTime = piecesSent.insert(piece.lowerBound).inserted
            if _faults.losePieces && firstTime && index % 7 == 3 { continue }
            var data = Array(clip[piece])
            if piece.lowerBound == 0 && _faults.corruptPasses > 0 {
                _faults.corruptPasses -= 1
                data[5] ^= 0x10
            }
            let message = AudioReceiverSession.DualMicInbound.audio(
                DualMicAudio(clipId: clipId, offset: UInt32(piece.lowerBound), data: data))
            handler?(message)
            if _faults.repeatPieces && index % 5 == 1 { handler?(message) }
        }
    }

    private func dropLink() {
        _linkDown = true
        if _faults.forgetWhileDown { forget() }
        guard _faults.linkDownMs < .max else { return }
        Task { [weak self, clock, downMs = _faults.linkDownMs] in
            try? await clock.sleep(ms: downMs)
            guard let self else { return }
            self.lock.withLock {
                self._linkDown = false
                self.reconnected = true
            }
        }
    }
}
