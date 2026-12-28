import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import LiveAudio

// Port of `app/src/commonTest/.../TeeSegmentSinkTest.kt` — the 1 case, same name.
@Suite struct TeeSegmentSinkTests {

    private static let streamId: UInt32 = 7

    @Test func firstFramesAfterOpeningAreDatedByCaptureEvenAcrossALongHold() async throws {
        let clock = ClockBox(1_781_000_000_000)
        let store = SegmentStore(root: try makeTempRoot("tee-held"), nowMs: { clock.now })
        let monitor = LiveAudioMonitor(decoder: nil, nowMs: { clock.now })
        let sink = TeeSegmentSink(store: store, monitor: monitor, nowMs: { clock.now })
        try await sink.openSegment(start: streamStart(), receivedAtMs: clock.now, provenance: nil)
        try await sink.noteStreamTime(streamId: 7, sampleIndex: 900 * 16_000, wallMs: clock.now)
        _ = try await sink.appendFrames(streamId: 7, frames: frames(firstSequence: 0, count: 1))
        await monitor.processPending()
        #expect(await monitor.bars.isEmpty)
        _ = try await sink.appendFrames(streamId: 7, frames: frames(firstSequence: 44_000, count: 1))
        await monitor.processPending()
        #expect(await monitor.bars.map(\.timeMs) == [clock.now - 20_000])
    }

    @Test func rotationEmitsLiveCloudCloseAndOpenBoundaries() async throws {
        let clock = ClockBox(1_000)
        let root = try makeTempRoot("tee-sink")
        let store = SegmentStore(
            root: root,
            nowMs: { [clock] in clock.now },
            config: SegmentStoreConfig(rotateAfterBytes: 10)
        )
        let tap = LiveAudioTap()
        let eventStream = tap.events()

        let closedWakeups = Box(0)
        let sink = TeeSegmentSink(
            store: store,
            monitor: LiveAudioMonitor(decoder: nil, nowMs: { [clock] in clock.now }),
            nowMs: { [clock] in clock.now },
            tap: tap,
            onSegmentClosed: { closedWakeups.mutate { $0 += 1 } }
        )

        try await sink.openSegment(start: streamStart(), receivedAtMs: clock.now, provenance: nil)
        let originalSegmentId = await store.openSegmentId
        _ = try await sink.appendFrames(streamId: Self.streamId, frames: frames(firstSequence: 0, count: 1))
        let rotatedSegmentId = await store.openSegmentId

        var events: [LiveAudioEvent] = []
        var iterator = eventStream.makeAsyncIterator()
        for _ in 0..<4 {
            guard let event = await iterator.next() else { break }
            events.append(event)
        }

        #expect(events.count == 4)
        guard events.count == 4 else { return }
        if case .segmentOpened(let openedEvent) = events[0] {
            #expect(openedEvent.segmentId == originalSegmentId)
        } else {
            Issue.record("expected SegmentOpened, got \(events[0])")
        }
        if case .framesAppended(let segmentId, _) = events[1] {
            #expect(segmentId == originalSegmentId)
        } else {
            Issue.record("expected FramesAppended, got \(events[1])")
        }
        if case .segmentClosed(let segmentId) = events[2] {
            #expect(segmentId == originalSegmentId)
        } else {
            Issue.record("expected SegmentClosed, got \(events[2])")
        }
        if case .segmentOpened(let openedEvent) = events[3] {
            #expect(openedEvent.segmentId == rotatedSegmentId)
        } else {
            Issue.record("expected SegmentOpened, got \(events[3])")
        }
        #expect(closedWakeups.value == 1)
    }

    /// What was recorded before it was put down arrives after another watch took over. It is
    /// stored, but it is not what is happening now.
    @Test func liveAudioFollowsTheWatchInUse() async throws {
        let w2 = WatchID(rawValue: "w2")
        let store = SegmentStore(root: try makeTempRoot("tee-two"), nowMs: { 1_000 })
        let tap = LiveAudioTap()
        let monitor = LiveAudioMonitor(decoder: nil, nowMs: { 1_000 })
        let inUse = Box(WatchID.first)
        func sink(_ watch: WatchID) -> TeeSegmentSink {
            TeeSegmentSink(
                store: store, watch: watch, monitor: monitor, nowMs: { 1_000 }, tap: tap,
                isLive: { inUse.value == watch })
        }
        let (first, second) = (sink(.first), sink(w2))
        var events = tap.events().makeAsyncIterator()

        try await first.openSegment(start: streamStart(id: 7), receivedAtMs: 1_000, provenance: nil)
        try await second.openSegment(start: streamStart(id: 8), receivedAtMs: 1_000, provenance: nil)
        _ = try await first.appendFrames(streamId: 7, frames: frames(firstSequence: 0, count: 1))
        _ = try await second.appendFrames(streamId: 8, frames: frames(firstSequence: 0, count: 1))
        inUse.mutate { $0 = w2 }
        _ = try await second.appendFrames(streamId: 8, frames: frames(firstSequence: 1, count: 1))
        _ = try await first.appendFrames(streamId: 7, frames: frames(firstSequence: 1, count: 1))
        _ = try await second.appendFrames(streamId: 8, frames: frames(firstSequence: 2, count: 1))

        let one = try #require(await store.openSegmentId(of: .first))
        let two = try #require(await store.openSegmentId(of: w2))
        var seen: [String] = []
        for _ in 0..<6 {
            switch await events.next() {
            case .segmentOpened(let opened)?: seen.append("open \(opened.segmentId == one ? 1 : 2)")
            case .framesAppended(let id, let frames)?:
                seen.append("\(id == one ? 1 : 2) has \(frames.map(\.sequence))")
            case .segmentClosed(let id)?: seen.append("close \(id == one ? 1 : 2)")
            case nil: break
            }
        }
        #expect(seen == ["open 1", "1 has [0]", "open 2", "2 has [1]", "close 1", "2 has [2]"])
        #expect(await store.readFrames(one).count == 2)
        #expect(await store.readFrames(two).count == 3)
    }

    private func streamStart(id: UInt32 = TeeSegmentSinkTests.streamId) -> StreamStart {
        StreamStart(
            protocolVersion: 1,
            streamId: id,
            codecIdRaw: 1,
            channels: 1,
            frameSamples: 320,
            sampleRateHz: 16_000,
            bitRateBps: 9_800,
            frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000,
            startMonotonicMs: 86_400_123,
            flags: 0
        )
    }

    private func frames(firstSequence: UInt32, count: Int) -> [SegmentFrame] {
        (0..<count).map { index in
            let sequence = firstSequence + UInt32(index)
            return SegmentFrame(
                sequence: sequence,
                sampleIndex: UInt64(sequence) * 320,
                payload: (0..<25).map { UInt8($0) }
            )
        }
    }
}
