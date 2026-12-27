import AppDB
import Foundation
import Intelligence
import LiveAudio
import SegmentStore
import Testing
import Transcription
import WireProtocol

@testable import CompanionRuntime

// A recording the app closed on a relaunch, transcribed within seconds, and then reattached by
// the watch's RESUME — the shape every relaunch mid-recording takes (iOS memory kills, crashes,
// deploys).
//
// On 2026-12-10 `seg-…-5` was closed as interrupted at 20:12:17, transcribed five seconds later
// (its first minute), reattached, and recorded on to 15 minutes. Three things then went wrong:
// the first minute's transcript pruned the live preview of the open recording, so the screen
// showed that minute and "quiet" after it; at the final close the queue saw a Complete task and
// a transcript file, called it bookkeeping, and announced the one-minute transcript as final;
// and everything written from it (title, recap) would have stayed written from it.

/// Counts what it is asked to transcribe, by PCM bytes, so a test can tell a prefix from the
/// whole recording.
private final class Engine: TranscriptionProvider, @unchecked Sendable {
    let id = "local-test"
    private let lock = NSLock()
    private var texts: [String]
    private var _pcmBytes: [Int] = []
    var pcmBytes: [Int] { lock.withLock { _pcmBytes } }

    init(_ texts: [String]) { self.texts = texts }

    func isAvailable() async -> Bool { true }

    func transcribe(
        pcmChunks: AsyncThrowingStream<Data, Error>, sampleRateHz: Int
    ) async throws -> TranscriptionResult {
        var bytes = 0
        for try await chunk in pcmChunks { bytes += chunk.count }
        let text: String = lock.withLock {
            _pcmBytes.append(bytes)
            return texts.isEmpty ? "words" : texts.removeFirst()
        }
        return TranscriptionResult(
            text: text, providerId: id, modelUsed: "m",
            segments: [TranscriptSegment(text: text, startMs: 0, endMs: 1_000)])
    }
}

private final class LiveEngine: TranscriptionProvider, @unchecked Sendable {
    let id = "speechanalyzer"
    func isAvailable() async -> Bool { true }
    func transcribe(
        pcmChunks: AsyncThrowingStream<Data, Error>, sampleRateHz: Int
    ) async throws -> TranscriptionResult {
        for try await _ in pcmChunks {}
        return TranscriptionResult(text: "live words", providerId: id, modelUsed: nil)
    }
}

private struct World {
    let clock = TestClock()
    let root = Fixture.temporaryDirectory("continued")
    let db: AppDatabase
    let store: SegmentStore
    let files: SegmentFileReader
    let queue: TranscriptionQueue
    let transcripts: FileTranscriptStore
    let service: TranscriptionService
    let engine: Engine

    init(texts: [String] = []) throws {
        let clock = self.clock
        db = try AppDatabase.inMemory()
        // The enrichment store adds its columns on first use, as it does at launch.
        _ = try AnnotationStore(db: db, nowMs: { clock.nowMs })
        let store = SegmentStore(root: root, nowMs: { clock.nowMs })
        self.store = store
        files = SegmentFileReader(root: root)
        queue = TranscriptionQueue(database: db, nowMs: { clock.nowMs })
        transcripts = FileTranscriptStore(root: root, nowMs: { clock.nowMs })
        engine = Engine(texts)
        let processor = TranscriptionProcessor(
            queue: queue,
            router: TranscriptionModeRouter(local: engine, remote: nil, mode: { .localOnly }),
            // Two bytes per sample of every stored frame: what the provider is given says how
            // much of the recording it heard.
            pcmSource: { id in
                let frames = await store.readFrames(id)
                return AsyncThrowingStream { continuation in
                    continuation.yield(Data(count: frames.count * 640))
                    continuation.finish()
                }
            },
            // The production mirror (`AppComposition`), detached exactly as there.
            onStateChanged: { id, state in
                Task {
                    try? await store.updateTranscriptionState(id, segmentTranscriptionState(for: state))
                }
            },
            transcriptStore: transcripts,
            isSegmentOpen: { id in await store.openSegmentIds.contains(id) },
            silenceFloorRms: nil
        )
        service = TranscriptionService(
            queue: queue, processor: processor, transcriptStore: transcripts, store: store,
            database: db,
            settings: RuntimeSettingsBox(RuntimeSettingsSnapshot(captureIntent: .active)),
            clock: clock)
    }

    static let streamId: UInt32 = 0x5EED_0005

    func start(resume: Bool = false) -> StreamStart {
        StreamStart(
            protocolVersion: 1, streamId: Self.streamId, codecIdRaw: 1, channels: 1,
            frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000, startMonotonicMs: 86_400_123,
            flags: resume ? ProtocolConstants.streamStartFlagResume : 0)
    }

    func frames(_ first: Int, _ count: Int) -> [SegmentFrame] {
        (first..<(first + count)).map {
            SegmentFrame(
                sequence: UInt32($0), sampleIndex: UInt64($0) * 320,
                payload: [UInt8](repeating: UInt8($0 & 0xFF), count: 25))
        }
    }

    func state(_ id: String) async -> TranscriptionState? {
        await store.readMeta(id)?.transcriptionState
    }

    /// The sidecar mirror is written from a detached task; give it its turn.
    func waitForState(_ id: String, _ expected: TranscriptionState) async -> Bool {
        for _ in 0..<50 {
            if await state(id) == expected { return true }
            await TestClock.settle()
        }
        return await state(id) == expected
    }
}

@Suite struct ContinuedRecordingTranscriptTests {

    @Test func aContinuedRecordingShowsItsLivePreviewAndIsTranscribedInFullAfterItCloses()
        async throws
    {
        let world = try World(texts: ["testing one two three", "the whole quarter hour"])
        let store = world.store

        // A minute of recording, then the app dies and the relaunch closes it as interrupted.
        try await store.openSegment(start: world.start(), receivedAtMs: world.clock.nowMs, provenance: nil)
        let id = try #require(await store.openSegmentId)
        _ = try await store.appendFrames(streamId: World.streamId, frames: world.frames(0, 3_000))
        await world.clock.advance(by: 60_000)
        try await store.closeSegment(reason: .interrupted)

        // The queue transcribes it within seconds: the first minute.
        await world.clock.advance(by: 5_000)
        try await world.service.enqueueClosedSegments()
        _ = try await world.service.drainQueue()
        #expect(await world.waitForState(id, .complete))
        #expect(world.engine.pcmBytes == [3_000 * 640])

        // The watch's RESUME reattaches it, and it records on.
        await world.clock.advance(by: 5_000)
        try await store.openSegment(
            start: world.start(resume: true), receivedAtMs: world.clock.nowMs, provenance: nil)
        #expect(await store.openSegmentId == id)
        _ = try await store.appendFrames(streamId: World.streamId, frames: world.frames(3_000, 12_000))
        try await store.flush()

        // The first minute's transcript is still in the store — and it is not this recording's.
        #expect(world.transcripts.load(id)?.text == "testing one two three")
        let open = try #require(world.files.readMeta(id))
        #expect(!open.hasCurrentTranscript)

        // The live preview covers the whole open recording, from its first frame.
        let files = world.files
        let openId = Box<String?>(id)
        let live = LiveTranscriber(
            openSegmentId: { openId.value }, readMeta: { files.readMeta($0) },
            readFrames: { files.readFrames($0) },
            router: TranscriptionModeRouter(local: LiveEngine(), remote: nil, mode: { .localOnly }),
            nowMs: { world.clock.nowMs },
            decodePcm: { _, chunk in
                AsyncThrowingStream {
                    $0.yield(Data(count: chunk.count * 640))
                    $0.finish()
                }
            })
        var passes = 0
        while try await live.processOnce() { passes += 1 }
        #expect(passes == 5)
        let preview = try #require(await live.previewFor(id))
        #expect(preview.coverage == SampleRanges([0..<(15_000 * 320)]))
        // The production prune predicate keeps it: the stored transcript covers a prefix.
        let hasDurable: @Sendable (String) -> Bool = { files.readMeta($0)?.hasCurrentTranscript ?? true }
        await live.prune(hasFinalTranscript: hasDurable)
        #expect(await live.previewFor(id) != nil)

        // Things were written from the first minute: the day's recap counted the recording as
        // read, and its conversation got a final title.
        let recaps = DailyRecapStore(db: world.db, nowMs: { world.clock.nowMs })
        _ = try await recaps.save(
            DailyRecap(dateKey: "2026-12-10", text: "Testing.", segmentIds: [id], updatedAtMs: 1))
        let annotations = try AnnotationStore(db: world.db, nowMs: { world.clock.nowMs })
        try await world.db.writer.write { db in
            try db.execute(
                sql: "INSERT INTO conversations (id, startMs, timezone, state) VALUES ('conv-1', 0, 'UTC', 'closed')")
            try db.execute(
                sql: "INSERT INTO conversation_segments (conversationId, segmentId, ordinal) VALUES ('conv-1', ?, 0)",
                arguments: [id])
        }
        _ = try await annotations.save(
            ConversationAnnotation(conversationId: "conv-1", title: "Testing", isFinal: true))

        // Fifteen minutes in, it closes for good.
        await world.clock.advance(by: 14 * 60_000)
        try await store.closeSegment(reason: .interrupted)
        openId.value = nil
        #expect(await world.state(id) == .pending)
        // Closed, but its transcript is still the first minute's: the preview stays.
        await live.prune(hasFinalTranscript: hasDurable)
        #expect(await live.previewFor(id) != nil)

        // The very next pass requeues it: its task settled before this close.
        _ = try await world.service.enqueueNewlyClosedSegments()
        #expect(try world.queue.load(id)?.state == .pending)
        _ = try await world.service.drainQueue()
        #expect(await world.waitForState(id, .complete))

        // Heard in full this time, and the full transcript replaces the stale one.
        #expect(world.engine.pcmBytes == [3_000 * 640, 15_000 * 640])
        #expect(world.transcripts.load(id)?.text == "the whole quarter hour")
        let closed = try #require(world.files.readMeta(id))
        #expect(closed.hasCurrentTranscript)
        // ...and what was written from the old words is owed a rewrite.
        #expect(try await recaps.load(dateKey: "2026-12-10")?.segmentIds == [])
        #expect(try await annotations.load("conv-1")?.isFinal == false)
        // Now, and only now, the final transcript supersedes the preview.
        await live.prune(hasFinalTranscript: hasDurable)
        #expect(await live.previewFor(id) == nil)

        // It terminates: another reconciliation leaves it alone.
        await world.clock.advance(by: 60_000)
        try await world.service.enqueueClosedSegments()
        #expect(try world.queue.load(id)?.state == .complete)
        #expect(world.engine.pcmBytes.count == 2)
    }

    @Test func anOrdinaryFinishedRecordingIsNeverHeardAgain() async throws {
        let world = try World(texts: ["just one take"])
        let store = world.store
        try await store.openSegment(start: world.start(), receivedAtMs: world.clock.nowMs, provenance: nil)
        let id = try #require(await store.openSegmentId)
        _ = try await store.appendFrames(streamId: World.streamId, frames: world.frames(0, 500))
        await world.clock.advance(by: 10_000)
        try await store.closeSegment(reason: .interrupted)
        await world.clock.advance(by: 1_000)
        try await world.service.enqueueClosedSegments()
        _ = try await world.service.drainQueue()
        #expect(await world.waitForState(id, .complete))

        for _ in 0..<3 {
            await world.clock.advance(by: 20 * 60_000)
            try await world.service.enqueueClosedSegments()
            _ = try await world.service.enqueueNewlyClosedSegments()
            _ = try await world.service.drainQueue()
        }
        #expect(world.engine.pcmBytes.count == 1)
        #expect(try world.queue.load(id)?.state == .complete)
    }

    /// The repair: recordings that grew after their transcript before this rule existed were
    /// re-announced as Complete with a short transcript. The next reconciliation finds them by the
    /// same rule — and only them.
    @Test func theRepairPassRequeuesOnlyRecordingsThatGrewAfterTheirTranscript() async throws {
        let world = try World()
        let store = world.store
        // Rows are settled at chosen times through a second view of the same queue table.
        let settleAt = Box<Int64>(0)
        let rows = TranscriptionQueue(database: world.db, nowMs: { settleAt.value })

        func recording(_ name: String) async throws -> (id: String, closedAtMs: Int64) {
            await world.clock.advance(by: 60_000)
            try await store.openSegment(
                start: StreamStart(
                    protocolVersion: 1, streamId: UInt32(name.hashValue & 0xFFFF), codecIdRaw: 1,
                    channels: 1, frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800,
                    frameDurationMs: 20, startTimeMs: 1_781_000_000_000,
                    startMonotonicMs: 86_400_123, flags: 0),
                receivedAtMs: world.clock.nowMs, provenance: nil)
            let id = try #require(await store.openSegmentId)
            _ = try await store.appendFrames(
                streamId: UInt32(name.hashValue & 0xFFFF), frames: world.frames(0, 100))
            await world.clock.advance(by: 2_000)
            try await store.closeSegment(reason: .interrupted)
            let meta = try #require(await store.readMeta(id))
            return (id, try #require(meta.closedAtMs))
        }
        let result = RoutedTranscription(
            text: "the first minute", modeUsed: .localOnly, providerId: "soniox", modelUsed: "m")

        // 1. Continued after its transcript; the old code then re-announced it as Complete.
        let grew = try await recording("grew")
        settleAt.value = grew.closedAtMs - 600_000
        try rows.enqueue(grew.id)
        _ = try rows.markComplete(grew.id, result: result)
        _ = try world.transcripts.save(grew.id, result: result)
        try await store.updateTranscriptionState(grew.id, .complete)

        // 2. The same, but its first minute was silent.
        let grewQuiet = try await recording("grew-quiet")
        settleAt.value = grewQuiet.closedAtMs - 600_000
        try rows.enqueue(grewQuiet.id)
        _ = try rows.markNoSpeech(grewQuiet.id, decidedBy: "test")
        try await store.updateTranscriptionState(grewQuiet.id, .noSpeech)

        // 3. An ordinary recording, transcribed after it closed.
        let ordinary = try await recording("ordinary")
        settleAt.value = ordinary.closedAtMs + 5_000
        try rows.enqueue(ordinary.id)
        _ = try rows.markComplete(ordinary.id, result: result)
        _ = try world.transcripts.save(ordinary.id, result: result)
        try await store.updateTranscriptionState(ordinary.id, .complete)

        // 4. A crash between the queue going terminal and the sidecar write: bookkeeping only.
        let crashed = try await recording("crashed")
        settleAt.value = crashed.closedAtMs + 5_000
        try rows.enqueue(crashed.id)
        _ = try rows.markComplete(crashed.id, result: result)
        _ = try world.transcripts.save(crashed.id, result: result)

        // 5. Imported from the earlier app: its row was backfilled long after it closed.
        let imported = try await recording("imported")
        settleAt.value = imported.closedAtMs + 86_400_000
        try rows.enqueue(imported.id)
        _ = try rows.markComplete(imported.id, result: result)
        try await store.updateTranscriptionState(imported.id, .complete)

        await world.clock.advance(by: 60_000)
        try await world.service.enqueueClosedSegments()

        #expect(try world.queue.load(grew.id)?.state == .pending)
        #expect(try world.queue.load(grewQuiet.id)?.state == .pending)
        #expect(await world.waitForState(grew.id, .pending))
        #expect(await world.waitForState(grewQuiet.id, .pending))
        #expect(try world.queue.load(ordinary.id)?.state == .complete)
        #expect(try world.queue.load(crashed.id)?.state == .complete)
        #expect(await world.waitForState(crashed.id, .complete), "re-announced, not paid for again")
        #expect(try world.queue.load(imported.id)?.state == .complete)
        // The stale transcript stays where it is until the full one replaces it.
        #expect(world.transcripts.load(grew.id)?.text == "the first minute")
    }

    @Test func theRepairIsBoundedPerPass() async throws {
        let world = try World()
        let store = world.store
        let settleAt = Box<Int64>(0)
        let rows = TranscriptionQueue(database: world.db, nowMs: { settleAt.value })
        let result = RoutedTranscription(
            text: "a prefix", modeUsed: .localOnly, providerId: "soniox", modelUsed: "m")
        var ids: [String] = []
        for index in 0..<12 {
            await world.clock.advance(by: 60_000)
            let streamId = UInt32(0x100 + index)
            try await store.openSegment(
                start: StreamStart(
                    protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1,
                    frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800,
                    frameDurationMs: 20, startTimeMs: 1_781_000_000_000,
                    startMonotonicMs: 86_400_123, flags: 0),
                receivedAtMs: world.clock.nowMs, provenance: nil)
            let id = try #require(await store.openSegmentId)
            _ = try await store.appendFrames(streamId: streamId, frames: world.frames(0, 100))
            await world.clock.advance(by: 2_000)
            try await store.closeSegment(reason: .interrupted)
            settleAt.value = world.clock.nowMs - 30_000
            try rows.enqueue(id)
            _ = try rows.markComplete(id, result: result)
            try await store.updateTranscriptionState(id, .complete)
            ids.append(id)
        }

        await world.clock.advance(by: 60_000)
        try await world.service.enqueueClosedSegments()
        let firstPass = try ids.filter { try world.queue.load($0)?.state == .pending }
        #expect(firstPass.count == TranscriptionService.staleRequeueLimitPerPass)
        // Newest first: the two oldest wait for the next pass.
        #expect(Set(firstPass) == Set(ids.suffix(10)))

        await world.clock.advance(by: 60_000)
        try await world.service.enqueueClosedSegments()
        #expect(try ids.allSatisfy { try world.queue.load($0)?.state == .pending })
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
