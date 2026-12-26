import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

// `CheckpointSafetyTests` with a second watch streaming into the same store.
//
// The property is the same one — a CHECKPOINT may only cover audio this app has stored, flushed,
// or recorded as lost, because the watch deletes everything below it — and two watches add two
// ways to break it. A store with one open recording closes the first watch's when the second
// starts, and the first watch's next batch then has nowhere to go. And a flush that means "the
// open recording" can reach the other watch's file, after which the checkpoint claims audio that
// is still only in memory.
@Suite struct TwoWatchCheckpointSafetyTests {
    /// Two watches on one store, each with its own link and session.
    private struct Pair {
        let first: StoreBackedSession
        let second: StoreBackedSession
        let firstStream: UInt32 = 0x5EED_0001
        let secondStream: UInt32 = 0x5EED_0002
        var store: SegmentStore { first.store }

        init() throws {
            first = try StoreBackedSession()
            second = try StoreBackedSession(sharing: first, watch: WatchID(rawValue: "w2"))
        }

        /// Both connected, both streaming, eight frames each.
        func startBoth() async throws {
            try await first.connectAndAuthorize()
            try await second.connectAndAuthorize()
            first.link.pushData(start(firstStream))
            try await first.push(data(firstStream, 0, 8))
            second.link.pushData(start(secondStream))
            try await second.push(data(secondStream, 0, 8))
        }

        func start(_ streamId: UInt32, resume: Bool = false) -> StreamStart {
            StreamStart(
                protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1,
                frameSamples: 320, sampleRateHz: 16000, bitRateBps: 9800, frameDurationMs: 20,
                startTimeMs: 1_781_000_000_000, startMonotonicMs: 1,
                flags: resume ? ProtocolConstants.streamStartFlagResume : 0)
        }

        func data(_ streamId: UInt32, _ first: UInt32, _ count: Int) -> StreamData {
            StreamData(
                streamId: streamId, firstSequence: first, firstSampleIndex: UInt64(first) * 320,
                flags: 0, frames: (0..<count).map { _ in [UInt8](repeating: 0x21, count: 12) })
        }

        /// `count` frames in as many notifications as they need.
        func push(_ first: UInt32, _ count: Int, on session: StoreBackedSession, _ streamId: UInt32)
            async throws
        {
            for offset in stride(from: 0, to: count, by: 32) {
                try await session.push(
                    data(streamId, first + UInt32(offset), min(32, count - offset)))
            }
        }

        /// The watch's answer to the newest checkpoint, which is what lets the next one go out.
        func acknowledge(_ session: StoreBackedSession) async {
            guard let token = session.checkpoints().last?.requestToken else { return }
            session.link.pushControl(Ack(requestToken: token, statusRaw: 0))
            await session.clock.settle()
        }

        /// Sequences in [0, through] of one stream that are neither stored nor recorded as gaps.
        func unaccounted(_ streamId: UInt32, through: UInt32) async -> [UInt32] {
            var known = Set<UInt32>()
            for meta in await store.listSegments() where meta.streamId == streamId {
                for frame in await store.readFrames(meta.segmentId) { known.insert(frame.sequence) }
                for gap in meta.gaps where gap.missingFrameCount > 0 {
                    known.formUnion(
                        gap.firstMissingSequence..<(gap.firstMissingSequence + gap.missingFrameCount))
                }
            }
            return (0...through).filter { !known.contains($0) }
        }

        func recordings(of streamId: UInt32) async -> [SegmentMeta] {
            await store.listSegments().filter { $0.streamId == streamId }
        }
    }

    private func claimed(_ session: StoreBackedSession, after count: Int = 0) -> UInt32? {
        session.checkpoints().dropFirst(count).map(\.highestContiguousSequencePersisted).max()
    }

    @Test("two watches streaming at once each keep their recording, and claim only their own audio")
    func bothStreamsStayOpenAndAccountedFor() async throws {
        let pair = try Pair()
        try await pair.startBoth()

        for round in UInt32(1)...10 {
            await pair.first.clock.advance(by: 500)
            try await pair.first.push(pair.data(pair.firstStream, round * 8, 8))
            try await pair.second.push(pair.data(pair.secondStream, round * 8, 8))
            await pair.acknowledge(pair.first)
            await pair.acknowledge(pair.second)
        }
        try await pair.push(88, 40, on: pair.first, pair.firstStream)
        try await pair.second.push(pair.data(pair.secondStream, 88, 1))
        await pair.acknowledge(pair.first)
        await pair.acknowledge(pair.second)
        await pair.first.clock.advance(by: 3_500)
        await pair.first.waitUntil {
            claimed(pair.first) == 127 && claimed(pair.second) == 88
        }

        #expect(claimed(pair.first) == 127)
        #expect(claimed(pair.second) == 88)
        #expect(await pair.unaccounted(pair.firstStream, through: 127).isEmpty)
        #expect(await pair.unaccounted(pair.secondStream, through: 88).isEmpty)
        for stream in [pair.firstStream, pair.secondStream] {
            let recordings = await pair.recordings(of: stream)
            #expect(recordings.count == 1, "one unbroken recording, not one per hand-over")
            #expect(recordings.first?.isOpen == true)
        }
        #expect(pair.first.link.resyncCount == 0)
        #expect(pair.second.link.resyncCount == 0)
        #expect(pair.first.checkpoints().allSatisfy { $0.streamId == pair.firstStream })
        #expect(pair.second.checkpoints().allSatisfy { $0.streamId == pair.secondStream })
    }

    /// The one that loses audio for good: the wrong file reaches the disk, and the claim goes out.
    @Test("a flush that fails holds that watch's checkpoint, and only that one")
    func aCheckpointWaitsForItsOwnRecordingsFlush() async throws {
        let pair = try Pair()
        try await pair.startBoth()
        let refused = try #require(await pair.recordings(of: pair.firstStream).first?.segmentId)
        await pair.store.injectFaults(
            SegmentStore.Faults(beforeFlush: { id in
                if id == refused { throw POSIXError(.EIO) }
            }))

        await pair.first.clock.advance(by: 3_500)
        try await pair.first.push(pair.data(pair.firstStream, 8, 8))
        try await pair.second.push(pair.data(pair.secondStream, 8, 8))
        await pair.second.waitUntil { claimed(pair.second) == 15 }

        #expect(claimed(pair.second) == 15)
        #expect(pair.first.checkpoints().isEmpty, "its audio has not reached the disk")

        // And once the disk takes it, the claim goes out.
        await pair.store.injectFaults(SegmentStore.Faults())
        await pair.first.clock.advance(by: 3_500)
        try await pair.first.push(pair.data(pair.firstStream, 16, 1))
        await pair.first.waitUntil { claimed(pair.first) == 16 }
        #expect(claimed(pair.first) == 16)
        #expect(await pair.unaccounted(pair.firstStream, through: 16).isEmpty)
    }

    @Test("the skip under a batch is written before the batch, in the recording it belongs to")
    func theSkipUnderABatchStaysWithItsOwnStream() async throws {
        let pair = try Pair()
        try await pair.startBoth()
        try await pair.first.push(pair.data(pair.firstStream, 12, 4)) // 8..11 never arrive
        try await pair.second.push(pair.data(pair.secondStream, 8, 4))

        let gapAt = try #require(pair.first.sink.ledger.firstIndex(of: .gap(first: 8, count: 4)))
        let appendAt = try #require(pair.first.sink.ledger.firstIndex(of: .append(first: 12)))
        #expect(gapAt < appendAt)
        #expect(await pair.recordings(of: pair.firstStream).flatMap(\.gaps).count == 1)
        #expect(await pair.recordings(of: pair.secondStream).flatMap(\.gaps).isEmpty)
    }

    /// A kill between recording the skip and storing the batch, then a RESUME, all while the
    /// other watch keeps streaming: the seed must come from this stream's own recording.
    @Test("a resumed stream is held to account while the other watch streams", arguments: [false, true])
    func aResumeBesideAStreamingWatchClaimsNothingUnrecorded(newSegment: Bool) async throws {
        let pair = try Pair()
        try await pair.startBoth()
        for first in stride(from: UInt32(8), to: 100, by: 23) {
            try await pair.first.push(pair.data(pair.firstStream, first, 23))
        }
        #expect(pair.first.checkpoints().isEmpty)
        // 100..149 lost in transit; the process died after recording that and before storing the
        // batch above it.
        try await pair.store.sink(for: .first).recordGap(
            streamId: pair.firstStream,
            gap: GapRecord(
                firstMissingSequence: 100, missingFrameCount: 50, firstMissingSampleIndex: 100 * 320,
                origin: .sequenceSkip))
        try await pair.first.disconnect()

        await pair.first.clock.advance(by: newSegment ? 11 * 60_000 : 5_000)
        try await pair.push(8, 400, on: pair.second, pair.secondStream)
        try await pair.first.connectAndAuthorize()
        pair.first.link.pushData(pair.start(pair.firstStream, resume: true))
        for first in stride(from: UInt32(0), to: 150, by: 25) {
            pair.first.link.pushData(pair.data(pair.firstStream, first, 25))
        }
        try await pair.first.push(pair.data(pair.firstStream, 150, 20))
        try await pair.second.push(pair.data(pair.secondStream, 408, 8))
        await pair.first.clock.advance(by: 3_500)
        try await pair.first.push(pair.data(pair.firstStream, 170, 1))
        await pair.first.waitUntil { !pair.first.checkpoints().isEmpty }

        let through = try #require(claimed(pair.first))
        #expect(through == 170)
        #expect(await pair.unaccounted(pair.firstStream, through: through).isEmpty)
        #expect(await pair.recordings(of: pair.firstStream).count == (newSegment ? 2 : 1))
        let other = await pair.recordings(of: pair.secondStream)
        #expect(other.count == 1 && other[0].isOpen, "the other watch's recording was not touched")
        #expect(await pair.unaccounted(pair.secondStream, through: 415).isEmpty)
    }

    @Test("a held notice above the rewind point cannot claim the re-sent audio, beside another stream")
    func aHeldNoticeBesideAStreamingWatchClaimsNothingUnrecorded() async throws {
        let pair = try Pair()
        try await pair.startBoth()
        for first in stride(from: UInt32(8), to: 100, by: 23) {
            try await pair.first.push(pair.data(pair.firstStream, first, 23))
        }
        try await pair.first.disconnect()
        await pair.first.clock.advance(by: 5_000)
        try await pair.push(8, 300, on: pair.second, pair.secondStream)
        try await pair.first.connectAndAuthorize()
        pair.first.link.pushData(
            StreamGap(
                streamId: pair.firstStream, firstMissingSequence: 150, missingFrameCount: 20,
                firstMissingSampleIndex: 150 * 320,
                reasonRaw: GapReason.silenceSuppressed.rawValue, watchDropCounter: 0))
        pair.first.link.pushData(pair.start(pair.firstStream, resume: true))
        for first in stride(from: UInt32(0), to: 150, by: 25) {
            pair.first.link.pushData(pair.data(pair.firstStream, first, 25))
        }
        try await pair.first.push(pair.data(pair.firstStream, 170, 10))
        await pair.first.clock.advance(by: 3_500)
        try await pair.first.push(pair.data(pair.firstStream, 180, 1))
        await pair.first.waitUntil { !pair.first.checkpoints().isEmpty }

        let through = try #require(claimed(pair.first))
        #expect(await pair.unaccounted(pair.firstStream, through: through).isEmpty)
    }

    @Test("one watch stopping or dropping ends its own recording and leaves the other's running")
    func endingOneLeavesTheOther() async throws {
        let pair = try Pair()
        try await pair.startBoth()
        pair.first.link.pushData(
            StreamStop(
                streamId: pair.firstStream, reasonRaw: StopReason.policy.rawValue,
                finalSequence: 7, finalSampleIndex: 8 * 320, countersCrcOrZero: 0))
        await pair.first.waitUntil { pair.first.session.state.value == .authorized }
        #expect(await pair.recordings(of: pair.firstStream).first?.isOpen == false)
        #expect(await pair.recordings(of: pair.secondStream).first?.isOpen == true)

        try await pair.second.push(pair.data(pair.secondStream, 8, 8))
        try await pair.second.disconnect()
        #expect(await pair.recordings(of: pair.secondStream).first?.isOpen == false)
        #expect(await pair.unaccounted(pair.secondStream, through: 15).isEmpty)
    }
}
