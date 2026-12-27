import AppDB
import AudioCodec
import CompanionRuntime
import Foundation
import SegmentStore
import Testing
import Transcription
import WireProtocol

/// The runtime fixture with both watches' recordings on disk: real Speex in every frame, so what a
/// delete silenced is unmistakable, and sidecars placed where the test says (`TwoWatch.recording`).
struct TwoWatchLibrary {
    typealias Turn = Transcription.TranscriptSegment

    let fixture: RuntimeFixture
    var store: SegmentStore { fixture.store }
    var journal: WatchUseJournal { WatchUseJournal(db: fixture.database) }

    /// `nowMin` minutes into the morning, long enough after everything for nothing to still chain.
    init(nowMin: Double = 600) async throws {
        fixture = try RuntimeFixture()
        await fixture.clock.advance(by: Self.at(nowMin) - fixture.clock.nowMs)
    }

    static func at(_ minutes: Double) -> Int64 {
        TwoWatch.morning + Int64(minutes * Double(TwoWatch.minute))
    }

    private static let speechFrames: [[UInt8]] = {
        let encoder = try! SpeexFrameEncoder()
        return (0..<40).map { frame in
            let samples = (0..<320).map { i -> Int16 in
                let t = Double(frame * 320 + i) / 16_000
                return Int16(6_000 * sin(2 * .pi * (180 + Double(frame) * 9) * t))
            }
            return [UInt8](try! encoder.encodeFrame(samples))
        }
    }()

    /// Puts a recording on disk, as a launch finds it, with its transcript when it has one. Turns
    /// are placed on the wall clock; a recording added without any is waiting to be transcribed.
    func add(_ recording: SegmentMeta, saying turns: [(text: String, atMs: Int64)] = []) async throws {
        var meta = recording
        let gone = meta.gaps.map {
            UInt64($0.firstMissingSequence)..<UInt64($0.firstMissingSequence)
                + UInt64($0.missingFrameCount)
        }
        var writer = WireWriter(initialCapacity: 1 << 16)
        var count: Int64 = 0
        for index in UInt64(0)...UInt64(meta.lastSequence ?? 0)
        where !gone.contains(where: { $0.contains(index) }) {
            let payload = Self.speechFrames[Int(index) % Self.speechFrames.count]
            writer.u32(UInt32(index))
            writer.u64(index * 320)
            writer.u16(payload.count)
            writer.bytes(payload)
            count += 1
        }
        let log = writer.toData()
        meta.frameCount = count
        meta.logBytes = Int64(log.count)
        meta.transcriptionState = turns.isEmpty ? .pending : .complete
        let folder = store.rootURL.appendingPathComponent("segments", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try log.write(to: folder.appendingPathComponent(meta.segmentId + SegmentStore.logSuffix))
        try JSONEncoder().encode(meta).write(
            to: folder.appendingPathComponent(meta.segmentId + SegmentStore.metaSuffix))
        try await store.recover()
        if !turns.isEmpty { try transcribe(meta, saying: turns) }
        await fixture.enrichment.invalidateGrouping()
    }

    /// Saves a transcript for a recording, as a finished transcription does.
    func transcribe(_ meta: SegmentMeta, saying turns: [(text: String, atMs: Int64)]) throws {
        let clock = SegmentMediaClock(meta)
        let segments = turns.map { turn in
            let start = clock.media(fromWall: turn.atMs - meta.startWallMs)
            return Turn(text: turn.text, startMs: start, endMs: start + 4_000, speaker: "1")
        }
        let result = RoutedTranscription(
            text: segments.map(\.text).joined(separator: " "), modeUsed: .localOnly,
            providerId: "fake", modelUsed: nil, segments: segments,
            words: segments.map {
                TranscriptWord(
                    text: String($0.text.split(separator: " ").first ?? ""), startMs: $0.startMs,
                    endMs: $0.startMs + 300)
            })
        try fixture.transcriptStore.save(meta.segmentId, result: result)
        try fixture.queue.enqueue(meta.segmentId)
        _ = try fixture.queue.markRunning(meta.segmentId)
        _ = try fixture.queue.markComplete(meta.segmentId, result: result)
    }

    /// Whether a recording still has sound at an instant: false where it was silenced, where it
    /// has a hole, and when it is gone.
    func hasSound(_ segmentId: String, at wallMs: Int64) async throws -> Bool {
        guard let meta = await store.readMeta(segmentId) else { return false }
        let silence = try SpeexSilence.frame()
        let sample = UInt64(max(wallMs - meta.startWallMs, 0)) * 16
        return await store.readFrames(segmentId).contains {
            $0.sampleIndex <= sample && sample < $0.sampleIndex + 320 && $0.payload != silence
        }
    }

    /// Every word on disk, whoever it belongs to.
    func wordsOnDisk() async -> String {
        await store.listSegments().compactMap { fixture.transcriptStore.load($0.segmentId)?.text }
            .joined(separator: " ")
    }

    func onDisk() async -> [String] { await store.listSegments().map(\.segmentId) }

    /// What the pipeline does with recordings that closed, and once in fifteen minutes with all.
    func enqueuePass() async throws { try await fixture.transcription.enqueueClosedSegments() }

    func queued() throws -> [String] {
        try fixture.queue.all().filter { $0.state == .pending }.map(\.segmentId).sorted()
    }

    @discardableResult
    func regroup() async throws -> [GroupedConversation] {
        try await fixture.enrichment.regroup()
    }
}
