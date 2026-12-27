import Foundation
import Testing
import WireProtocol

@testable import SegmentStore

// Which watch and firmware a recording was made with. It is looked up in the recording itself or
// nowhere: watches come off the list, and the first one's id passes to its successor.
@Suite("What captured a recording")
struct CapturedByTests {
    private static let start: Int64 = 1_781_082_000_000
    private let clock = ClockBox(Self.start)
    private let round = CapturedByMeta(hardware: "getafix_dvt2", firmware: "v4.48.0-1618-gef7b0fe26")

    private func open(_ sink: WatchSegmentSink, resume: Bool = false) async throws {
        try await sink.openSegment(
            start: StreamStart(
                protocolVersion: 1, streamId: 0x5EED_0001, codecIdRaw: 1, channels: 1,
                frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
                startTimeMs: UInt64(Self.start), startMonotonicMs: 0,
                flags: resume ? ProtocolConstants.streamStartFlagResume : 0),
            receivedAtMs: clock.now, provenance: nil)
    }

    private func append(_ sink: WatchSegmentSink, _ sequence: UInt32) async throws {
        _ = try await sink.appendFrames(streamId: 0x5EED_0001, frames: [
            SegmentFrame(
                sequence: sequence, sampleIndex: UInt64(sequence) * 320,
                payload: [UInt8](repeating: 1, count: 25))
        ])
    }

    private func all(_ store: SegmentStore) async -> [CapturedByMeta?] {
        await store.listSegments().sorted { $0.receivedAtMs < $1.receivedAtMs }.map(\.capturedBy)
    }

    /// The sidecar on disk, not the copy in memory.
    private func onDisk(_ root: URL) throws -> [CapturedByMeta?] {
        let folder = root.appendingPathComponent("segments", isDirectory: true)
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".meta.json") }
            .map { try JSONDecoder().decode(SegmentMeta.self, from: Data(contentsOf: $0)).capturedBy }
    }

    @Test("what arrives late is filled in at once, and what is set stays")
    func filledInOnce() async throws {
        let root = try makeTempRoot("captured-by")
        let store = SegmentStore(root: root, nowMs: { [clock] in clock.now })
        let sink = store.sink(for: .first)
        try await open(sink)
        #expect(try onDisk(root) == [nil])
        await sink.noteCapturedBy(CapturedByMeta(hardware: round.hardware))
        #expect(try onDisk(root) == [CapturedByMeta(hardware: round.hardware)])
        await sink.noteCapturedBy(round)
        #expect(try onDisk(root) == [round])
        await sink.noteCapturedBy(CapturedByMeta(hardware: "obelix_pvt", firmware: "v9"))
        await sink.noteCapturedBy(CapturedByMeta())
        #expect(try onDisk(root) == [round])
        // The other watch's recordings are its own.
        try await open(store.sink(for: WatchID(rawValue: "w2")))
        let second = try #require(await store.listSegments().first { $0.watchId == "w2" })
        #expect(second.capturedBy == nil)
    }

    @Test("a recording that follows on, and one taken up after a relaunch, say it too")
    func successorsAndRelaunch() async throws {
        let root = try makeTempRoot("captured-by")
        let config = SegmentStoreConfig(rotateAfterMs: 60_000)
        let store = SegmentStore(root: root, nowMs: { [clock] in clock.now }, config: config)
        let sink = store.sink(for: .first)
        await sink.noteCapturedBy(round)
        try await open(sink)
        try await append(sink, 0)
        // The connection was lost and is back, and the watch has not said again yet.
        await sink.noteCapturedBy(CapturedByMeta(hardware: round.hardware))
        clock.now += 61_000
        try await append(sink, 1)
        try await append(sink, 2)
        #expect(await all(store) == [round, round])

        let next = SegmentStore(root: root, nowMs: { [clock] in clock.now }, config: config)
        try await next.recover()
        try await open(next.sink(for: .first), resume: true)
        #expect(await next.openSegmentId != nil)
        #expect(await all(next) == [round, round])
    }

    @Test("a recording an older build began is given it when its stream goes on")
    func olderRecordingTakenUp() async throws {
        let root = try makeTempRoot("captured-by")
        let old = SegmentStore(root: root, nowMs: { [clock] in clock.now })
        try await open(old.sink(for: .first))
        try await append(old.sink(for: .first), 0)
        try await old.sink(for: .first).closeSegment(reason: .interrupted)
        clock.now += 5_000

        let store = SegmentStore(root: root, nowMs: { [clock] in clock.now })
        await store.sink(for: .first).noteCapturedBy(round)
        try await open(store.sink(for: .first), resume: true)
        #expect(await all(store) == [round], "the same recording, not a second one")
        #expect(try onDisk(root) == [round])
    }

    @Test("an older sidecar keeps its bytes")
    func olderSidecarKeepsItsBytes() throws {
        let old = """
            {
              "bitRateBps" : 9800,
              "channels" : 1,
              "closeReason" : {
                "kind" : "interrupted"
              },
              "closedAtMs" : 1781082060000,
              "codecIdRaw" : 1,
              "firstSampleIndex" : 0,
              "firstSequence" : 0,
              "frameCount" : 8,
              "frameDurationMs" : 20,
              "frameSamples" : 320,
              "lastSampleIndexExclusive" : 2560,
              "lastSequence" : 7,
              "logBytes" : 264,
              "protocolVersion" : 1,
              "provenance" : {
                "fwVersionPacked" : 67379200,
                "protocolVersion" : 1
              },
              "receivedAtMs" : 1781082000000,
              "recordedTimeZone" : "America\\/Los_Angeles",
              "sampleRateHz" : 16000,
              "segmentId" : "seg-1781082000000-5eed0001-1",
              "startMonotonicMs" : 1,
              "startTimeMs" : 1781082000000,
              "streamId" : 1592590337
            }
            """
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var meta = try JSONDecoder().decode(SegmentMeta.self, from: Data(old.utf8))
        #expect(meta.capturedBy == nil)
        #expect(String(decoding: try encoder.encode(meta), as: UTF8.self) == old)
        meta.capturedBy = round
        #expect(try JSONDecoder().decode(SegmentMeta.self, from: encoder.encode(meta)) == meta)
    }
}
