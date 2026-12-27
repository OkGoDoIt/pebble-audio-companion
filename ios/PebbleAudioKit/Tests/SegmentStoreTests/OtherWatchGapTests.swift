import Foundation
import Testing
import WireProtocol

@testable import SegmentStore

// What the store writes about a watch's silence when another watch was the one in use. The rules
// themselves are `WatchUseTimelineTests`; this is when they are applied, and what stays put.
@Suite("Gaps while another watch was in use")
struct OtherWatchGapTests {
    private static let start: Int64 = 1_781_082_000_000
    private static let minute: Int64 = 60_000
    private let clock = ClockBox(Self.start)
    private let stream: UInt32 = 0x5EED_0001

    /// The first watch until `from`, then `w2`, then the first again.
    private func use(from: Int64, to: Int64? = nil) -> WatchUseTimeline {
        var rows = [WatchUseInterval(id: 1, watchId: "w2", startMs: Self.start + from * Self.minute, reason: "chosen")]
        if let to {
            rows.append(WatchUseInterval(id: 2, watchId: "w1", startMs: Self.start + to * Self.minute, reason: "chosen"))
        }
        return WatchUseTimeline(rows)
    }

    private func store(_ use: WatchUseTimeline?) throws -> SegmentStore {
        let root = try makeTempRoot("other-watch")
        guard let use else { return SegmentStore(root: root, nowMs: { [clock] in clock.now }) }
        return SegmentStore(root: root, nowMs: { [clock] in clock.now }, watchUse: { use })
    }

    private func open(_ store: SegmentStore) async throws -> (sink: WatchSegmentSink, id: String) {
        let sink = store.sink(for: .first)
        try await sink.openSegment(
            start: StreamStart(
                protocolVersion: 1, streamId: stream, codecIdRaw: 1, channels: 1, frameSamples: 320,
                sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
                startTimeMs: UInt64(Self.start), startMonotonicMs: 0, flags: 0),
            receivedAtMs: clock.now, provenance: nil)
        return (sink, try #require(await store.openSegmentId(of: .first)))
    }

    /// The watch's word that it sent nothing for minutes `from..<to` of its stream.
    private func gap(_ from: Int64, _ to: Int64, _ reason: GapReason = .spoolOverflow) -> GapRecord {
        GapRecord(
            firstMissingSequence: UInt32(from * 3_000), missingFrameCount: UInt32((to - from) * 3_000),
            firstMissingSampleIndex: UInt64(from * 960_000),
            origin: .watchReported(reasonRaw: Int(reason.rawValue), watchDropCounter: 0))
    }

    private func frame(atMinute minute: Int64) -> SegmentFrame {
        SegmentFrame(
            sequence: UInt32(minute * 3_000), sampleIndex: UInt64(minute * 960_000),
            payload: [UInt8](repeating: 1, count: 25))
    }

    private func tellsTheTime(_ sink: WatchSegmentSink, atMinute minute: Int64) async throws {
        try await sink.noteStreamTime(
            streamId: stream, sampleIndex: UInt64(minute * 960_000),
            wallMs: Self.start + minute * Self.minute)
    }

    private struct Piece: Equatable, CustomStringConvertible {
        var minutes: Range<Int64>
        var origin: String
        var description: String { "\(minutes) \(origin)" }
    }

    private func gaps(_ store: SegmentStore, _ id: String) async throws -> [Piece] {
        try #require(await store.readMeta(id)).gaps.map {
            let first = Int64($0.firstMissingSequence) / 3_000
            return Piece(minutes: first..<(first + Int64($0.missingFrameCount) / 3_000), origin: $0.origin)
        }
    }

    @Test("the time another watch was in use is never written as missing, and what was lost before it is")
    func fromTheFirstWrite() async throws {
        let store = try store(use(from: 20, to: 50))
        clock.now = Self.start + 60 * Self.minute
        let (sink, id) = try await open(store)
        try await tellsTheTime(sink, atMinute: 60)
        try await sink.recordGap(streamId: stream, gap: gap(10, 55))
        let expected = [
            Piece(minutes: 10..<20, origin: GapMeta.originWatch),
            Piece(minutes: 20..<50, origin: GapMeta.originOtherWatch),
            Piece(minutes: 50..<55, origin: GapMeta.originWatch),
        ]
        #expect(try await gaps(store, id) == expected)

        // The watch says it again at the next connection, and the phone notices the hole itself.
        try await sink.recordGap(streamId: stream, gap: gap(10, 55))
        try await sink.recordGap(streamId: stream, gap: GapRecord(
            firstMissingSequence: 30_000, missingFrameCount: 135_000, firstMissingSampleIndex: 9_600_000,
            origin: .sequenceSkip))
        #expect(try await gaps(store, id) == expected)

        _ = try await sink.appendFrames(streamId: stream, frames: [frame(atMinute: 55)])
        try await sink.closeSegment(reason: .handedOver)
        #expect(try await gaps(store, id) == expected)
        #expect(await store.readMeta(id)?.closeReason == .handedOver)
        #expect(await store.readMeta(id)?.closeReason?.kind == CloseReasonMeta.kindHandedOver)
    }

    /// By its arrival the loss of 10:10 to 10:30 would be placed just before 12:00, in the time of
    /// the watch that took over at 11:50, and nobody would ever hear of it.
    @Test("until the watch says how its clock stands, a loss stays a loss")
    func waitsForTheClock() async throws {
        let store = try store(use(from: 110))
        clock.now = Self.start + 120 * Self.minute
        let (sink, id) = try await open(store)
        try await sink.recordGap(streamId: stream, gap: gap(10, 30))
        let lost = [Piece(minutes: 10..<30, origin: GapMeta.originWatch)]
        #expect(try await gaps(store, id) == lost)
        _ = try await sink.appendFrames(streamId: stream, frames: [frame(atMinute: 30)])
        try await tellsTheTime(sink, atMinute: 120)
        #expect(try await gaps(store, id) == lost)
        try await sink.closeSegment(reason: .interrupted)
        #expect(try await gaps(store, id) == lost)
    }

    @Test("what was said before the clock is marked as soon as the clock is known")
    func markedByTheClock() async throws {
        let store = try store(use(from: 20))
        clock.now = Self.start + 60 * Self.minute
        let (sink, id) = try await open(store)
        try await sink.recordGap(streamId: stream, gap: gap(30, 50))
        #expect(try await gaps(store, id) == [Piece(minutes: 30..<50, origin: GapMeta.originWatch)])
        try await tellsTheTime(sink, atMinute: 60)
        #expect(try await gaps(store, id) == [Piece(minutes: 30..<50, origin: GapMeta.originOtherWatch)])
    }

    @Test("a watch that never says how its clock stands is placed by its arrival when it closes")
    func withoutAClock() async throws {
        let store = try store(use(from: 20, to: 40))
        let (sink, id) = try await open(store)
        _ = try await sink.appendFrames(streamId: stream, frames: [frame(atMinute: 0)])
        clock.now = Self.start + 40 * Self.minute
        try await sink.recordGap(streamId: stream, gap: gap(20, 40, .userDisabled))
        #expect(try await gaps(store, id) == [Piece(minutes: 20..<40, origin: GapMeta.originWatch)])
        _ = try await sink.appendFrames(streamId: stream, frames: [frame(atMinute: 40)])
        try await sink.closeSegment(reason: .interrupted)
        #expect(try await gaps(store, id) == [Piece(minutes: 20..<40, origin: GapMeta.originOtherWatch)])
    }

    @Test("with one watch every gap stays what the watch said it was")
    func oneWatch() async throws {
        let store = try store(nil)
        clock.now = Self.start + 60 * Self.minute
        let (sink, id) = try await open(store)
        try await tellsTheTime(sink, atMinute: 60)
        try await sink.recordGap(streamId: stream, gap: gap(10, 20))
        try await sink.recordGap(streamId: stream, gap: gap(30, 40, .userDisabled))
        _ = try await sink.appendFrames(streamId: stream, frames: [frame(atMinute: 40)])
        try await sink.closeSegment(reason: .interrupted)
        #expect(try await gaps(store, id) == [
            Piece(minutes: 10..<20, origin: GapMeta.originWatch),
            Piece(minutes: 30..<40, origin: GapMeta.originWatch),
        ])
    }

    /// A reading that says nothing new must not cost a sidecar write; the phone's clock is
    /// different each time.
    @Test("the watch's clock is checked against the phone's, and the same reading is not written twice")
    func clockIsChecked() async throws {
        let store = try store(nil)
        clock.now = Self.start + 60 * Self.minute
        let (sink, id) = try await open(store)
        try await tellsTheTime(sink, atMinute: 60)
        let written = try #require(await store.readMeta(id)?.watchClock)
        #expect(written.isChecked)
        #expect(written.phoneMs == clock.now)
        clock.now += 5_000
        try await tellsTheTime(sink, atMinute: 60)
        #expect(await store.readMeta(id)?.watchClock == written)
    }
}
