import Foundation
import Testing
import WireProtocol

@testable import SegmentStore

/// Two watches writing to one store. What they must not do to each other's CHECKPOINTs is in
/// `TwoWatchCheckpointSafetyTests`; this is the store's own half.
@Suite struct TwoWatchStoreTests {
    private let second = WatchID(rawValue: "w2")
    private let firstStream: UInt32 = 0x5EED_0001
    private let secondStream: UInt32 = 0x5EED_0002
    private let clock = ClockBox(1_000_000)

    private func makeStore(_ root: URL, _ config: SegmentStoreConfig = SegmentStoreConfig()) -> SegmentStore {
        SegmentStore(root: root, nowMs: { [clock] in clock.now }, config: config)
    }

    private func start(_ streamId: UInt32, resume: Bool = false) -> StreamStart {
        StreamStart(
            protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
            sampleRateHz: 16000, bitRateBps: 9800, frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000, startMonotonicMs: 86_400_123,
            flags: resume ? ProtocolConstants.streamStartFlagResume : 0)
    }

    private func frames(_ first: UInt32, _ count: Int) -> [SegmentFrame] {
        (0..<UInt32(count)).map {
            SegmentFrame(
                sequence: first + $0, sampleIndex: UInt64(first + $0) * 320,
                payload: [UInt8](repeating: UInt8($0 & 0xFF), count: 25))
        }
    }

    private func openBoth(_ store: SegmentStore) async throws -> (first: WatchSegmentSink, second: WatchSegmentSink) {
        let sinks = (store.sink(for: .first), store.sink(for: second))
        try await sinks.0.openSegment(start: start(firstStream), receivedAtMs: clock.now, provenance: nil)
        clock.now += 1
        try await sinks.1.openSegment(start: start(secondStream), receivedAtMs: clock.now, provenance: nil)
        return sinks
    }

    @Test func eachWatchHasItsOwnOpenRecording() async throws {
        let store = makeStore(try makeTempRoot("two-watch"))
        let sinks = try await openBoth(store)
        _ = try await sinks.first.appendFrames(streamId: firstStream, frames: frames(0, 3))
        _ = try await sinks.second.appendFrames(streamId: secondStream, frames: frames(0, 5))

        let firstId = try #require(await store.openSegmentId(of: .first))
        let secondId = try #require(await store.openSegmentId(of: second))
        #expect(await store.openSegmentIds == [firstId, secondId])
        #expect(await store.readFrames(firstId).count == 3)
        #expect(await store.readFrames(secondId).count == 5)
        #expect(await store.readMeta(firstId)?.watch == .first)
        #expect(await store.readMeta(secondId)?.watch == second)

        // A watch's own new stream still ends its old recording, and only that one.
        try await sinks.first.openSegment(
            start: start(0x5EED_0003), receivedAtMs: clock.now, provenance: nil)
        #expect(await store.readMeta(firstId)?.closeReason?.kind == CloseReasonMeta.kindSuperseded)
        #expect(await store.readMeta(secondId)?.isOpen == true)
    }

    /// Fail loud, never file it under the wrong recording: a nil answer here reads as an ordinary
    /// dedupe, and the session would checkpoint audio that went nowhere.
    @Test func aWatchCannotWriteToTheOthersRecording() async throws {
        let store = makeStore(try makeTempRoot("two-watch"))
        let sinks = try await openBoth(store)
        await #expect(throws: SegmentStoreError.self) {
            _ = try await sinks.first.appendFrames(streamId: secondStream, frames: frames(0, 1))
        }
        try await sinks.first.closeSegment(reason: .interrupted)
        await #expect(throws: SegmentStoreError.self) {
            _ = try await sinks.first.appendFrames(streamId: firstStream, frames: frames(0, 1))
        }
        #expect(await store.openSegmentIds.count == 1)
    }

    /// A phone with one watch writes the same sidecar it always has.
    @Test func theFirstWatchIsNeverWrittenDown() async throws {
        let root = try makeTempRoot("two-watch")
        let store = makeStore(root)
        _ = try await openBoth(store)
        func sidecar(_ id: String) throws -> String {
            try String(
                contentsOf: root.appendingPathComponent("segments/\(id)\(SegmentStore.metaSuffix)"),
                encoding: .utf8)
        }
        let firstId = try #require(await store.openSegmentId(of: .first))
        let secondId = try #require(await store.openSegmentId(of: second))
        #expect(try !sidecar(firstId).contains("watchId"))
        #expect(try sidecar(secondId).contains("\"watchId\""))
    }

    @Test func rotatingOneLeavesTheOtherOpen() async throws {
        let store = makeStore(
            try makeTempRoot("two-watch"), SegmentStoreConfig(rotateAfterBytes: 100))
        let sinks = try await openBoth(store)
        let firstId = try #require(await store.openSegmentId(of: .first))
        let secondId = try #require(await store.openSegmentId(of: second))
        _ = try await sinks.second.appendFrames(streamId: secondStream, frames: frames(0, 3))

        let rotated = try #require(await store.openSegmentId(of: second))
        #expect(rotated != secondId)
        #expect(await store.readMeta(rotated)?.watch == second)
        #expect(await store.openSegmentIds == [firstId, rotated])
    }

    @Test func aRelaunchClosesEveryRecordingLeftOpenAndEachStreamReattachesToItsOwn() async throws {
        let root = try makeTempRoot("two-watch")
        let store = makeStore(root)
        let sinks = try await openBoth(store)
        _ = try await sinks.first.appendFrames(streamId: firstStream, frames: frames(0, 3))
        _ = try await sinks.second.appendFrames(streamId: secondStream, frames: frames(0, 5))
        try await sinks.first.flush()
        try await sinks.second.flush()
        let firstId = try #require(await store.openSegmentId(of: .first))
        let secondId = try #require(await store.openSegmentId(of: second))

        let relaunched = makeStore(root)
        try await relaunched.recover()
        for id in [firstId, secondId] {
            #expect(
                await relaunched.readMeta(id)?.closeReason?.kind == CloseReasonMeta.kindInterrupted)
        }

        clock.now += 2_000
        let second = try await relaunched.sink(for: second).openSegment(
            start: start(secondStream, resume: true), receivedAtMs: clock.now, provenance: nil)
        #expect(second?.nextSequence == 5)
        #expect(second?.continuesSameSegment == true)
        let first = try await relaunched.sink(for: .first).openSegment(
            start: start(firstStream, resume: true), receivedAtMs: clock.now, provenance: nil)
        #expect(first?.nextSequence == 3)
        #expect(await relaunched.openSegmentIds == [firstId, secondId])
    }

    /// Stream ids are random numbers each watch picks for itself. The same one on both must not
    /// let one watch continue the other's recording, or count its audio as its own.
    @Test func theSameStreamIdOnBothWatchesIsStillTwoStreams() async throws {
        let store = makeStore(try makeTempRoot("two-watch"))
        let first = store.sink(for: .first)
        try await first.openSegment(start: start(firstStream), receivedAtMs: clock.now, provenance: nil)
        _ = try await first.appendFrames(streamId: firstStream, frames: frames(0, 9))
        try await first.closeSegment(reason: .interrupted)
        let firstId = try #require(await store.listSegments().first?.segmentId)

        clock.now += 1_000
        let answer = try await store.sink(for: second).openSegment(
            start: start(firstStream, resume: true), receivedAtMs: clock.now, provenance: nil)
        #expect(answer == nil, "this watch has nothing stored")
        #expect(await store.openSegmentId(of: second) != firstId)
    }

    @Test func eachWatchKeepsItsOwnClockReading() async throws {
        let store = makeStore(try makeTempRoot("two-watch"))
        let sinks = try await openBoth(store)
        try await sinks.first.noteStreamTime(streamId: firstStream, sampleIndex: 320, wallMs: 1_781_000_000_111)
        try await sinks.second.noteStreamTime(streamId: secondStream, sampleIndex: 640, wallMs: 1_781_000_000_222)
        let firstId = try #require(await store.openSegmentId(of: .first))
        let secondId = try #require(await store.openSegmentId(of: second))
        #expect(await store.readMeta(firstId)?.watchClock?.wallMs == 1_781_000_000_111)
        #expect(await store.readMeta(secondId)?.watchClock?.wallMs == 1_781_000_000_222)
    }

    @Test func nothingDeletesEitherOpenRecording() async throws {
        let store = makeStore(try makeTempRoot("two-watch"))
        let sinks = try await openBoth(store)
        _ = try await sinks.first.appendFrames(streamId: firstStream, frames: frames(0, 50))
        _ = try await sinks.second.appendFrames(streamId: secondStream, frames: frames(0, 50))
        let manager = RetentionManager(
            store: store, freeSpace: RetentionManagerTests.FakeFreeSpace(),
            nowMs: { [clock] in clock.now + 400 * 24 * 60 * 60 * 1000 },
            config: RetentionConfig(maxTotalBytes: 1, maxAgeMs: 1))
        #expect(try await manager.enforce().isEmpty)
        #expect(await store.openSegmentIds.count == 2)

        try await store.closeAllSegments(reason: .interrupted)
        #expect(await store.openSegmentIds.isEmpty)
        #expect(try await manager.enforce().count == 2)
    }
}
