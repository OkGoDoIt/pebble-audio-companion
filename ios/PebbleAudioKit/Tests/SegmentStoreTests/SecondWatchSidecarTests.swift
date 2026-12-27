import Foundation
import Testing

@testable import SegmentStore

// What a sidecar says about a second watch: which watch recorded it (`watchId`, nothing for the
// first), how a recording made days ago and handed over now is placed (`WatchClockMeta.phoneMs`),
// and the two values a swap adds (the `other_watch` origin and the handed-over close).

@Suite("A second watch's sidecar")
struct SecondWatchSidecarTests {
    private static let hour: Int64 = 60 * 60 * 1000
    private static let minute: Int64 = 60 * 1000
    private static let recorded: Int64 = 1_790_000_000_000

    private func recording(watchId: String? = nil, receivedAtMs: Int64 = recorded) -> SegmentMeta {
        SegmentMeta(
            segmentId: "100-1-7", streamId: 7, protocolVersion: 2, codecIdRaw: 1, channels: 1,
            frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 12_800, frameDurationMs: 20,
            startTimeMs: UInt64(Self.recorded), startMonotonicMs: 0, receivedAtMs: receivedAtMs,
            firstSequence: 0, lastSequence: 29_999, firstSampleIndex: 0,
            lastSampleIndexExclusive: 9_600_000, frameCount: 30_000, watchId: watchId)
    }

    private func json(_ meta: SegmentMeta) throws -> String {
        String(decoding: try JSONEncoder().encode(meta), as: UTF8.self)
    }

    @Test("The first watch's sidecar never names it, so a one-watch library keeps its bytes")
    func firstWatchIsNeverWritten() throws {
        let plain = recording()
        #expect(plain.watchId == nil)
        #expect(plain.watch == "w1")
        #expect(try !json(plain).contains("watchId"))

        // However it is spelled, the first watch is the first watch: one value, equal and unwritten.
        let spelled = recording(watchId: "w1")
        #expect(spelled == plain)
        #expect(try !json(spelled).contains("watchId"))
        var assigned = recording(watchId: "w2")
        assigned.watchId = "w1"
        #expect(assigned == plain)
        #expect(try !json(assigned).contains("watchId"))
    }

    @Test("The second watch's name survives the sidecar and the recovery index")
    func secondWatchRoundTrips() throws {
        let second = recording(watchId: "w2")
        #expect(second.watch == "w2")
        let decoded = try JSONDecoder().decode(SegmentMeta.self, from: JSONEncoder().encode(second))
        #expect(decoded == second)
        #expect(decoded.watchId == "w2")
    }

    @Test("A sidecar naming the first watch reads as every other sidecar of it does")
    func namedFirstWatchDecodesToNil() throws {
        let named = try json(recording(watchId: "w2")).replacingOccurrences(of: "\"w2\"", with: "\"w1\"")
        #expect(named.contains("watchId"))
        let decoded = try JSONDecoder().decode(SegmentMeta.self, from: Data(named.utf8))
        #expect(decoded.watchId == nil)
        #expect(decoded == recording())
    }

    // --- held audio, however old --------------------------------------------------------------

    /// Ten minutes recorded at `recorded`, handed over `later` when the watch's clock and the
    /// phone's stood `clockErrorMs` apart.
    private func heldRecording(later: Int64, clockErrorMs: Int64?, watchClockMs: Int64? = nil) -> SegmentMeta {
        let now = Self.recorded + later
        var meta = recording(watchId: "w2", receivedAtMs: now)
        meta.headReceivedAtMs = now + 30_000
        meta.closedAtMs = now + 30_000
        meta.watchClock = WatchClockMeta(
            sampleIndex: UInt64(later) * 16, wallMs: watchClockMs ?? now,
            phoneMs: clockErrorMs.map { (watchClockMs ?? now) + $0 })
        return meta
    }

    @Test("Audio three days old lands on its own day when the watch's clock was checked")
    func threeDaysHeld() {
        let meta = heldRecording(later: 72 * Self.hour, clockErrorMs: 900)
        #expect(meta.startWallMs == Self.recorded)
        #expect(heldRecording(later: 72 * Self.hour, clockErrorMs: -2 * Self.minute).startWallMs == Self.recorded)
    }

    @Test("An unchecked clock, or one more than two minutes out, keeps the one-day limit")
    func uncheckedOldAudioFallsBackToArrival() {
        for error in [nil, 2 * Self.minute + 1, -(2 * Self.minute + 1), 72 * Self.hour] as [Int64?] {
            let meta = heldRecording(later: 72 * Self.hour, clockErrorMs: error)
            // As before: placed by arrival, not three days back.
            #expect(meta.startWallMs > Self.recorded + 71 * Self.hour, "\(String(describing: error))")
            // Within a day, the watch's reading is used whether or not it was checked.
            #expect(heldRecording(later: 20 * Self.hour, clockErrorMs: error).startWallMs == Self.recorded)
        }
    }

    @Test("A checked clock still cannot date audio before the app existed, or after it arrived")
    func checkedClockIsStillBounded() {
        // The reading says the stream's sample 0 was thirty years ago.
        var absurd = heldRecording(later: 72 * Self.hour, clockErrorMs: 0)
        absurd.watchClock?.sampleIndex = UInt64(30 * 365 * 24) * UInt64(Self.hour) * 16
        #expect(absurd.startWallMs > Self.recorded + 71 * Self.hour)
        #expect(heldRecording(later: 72 * Self.hour, clockErrorMs: 0).startWallMs <= Self.recorded + 72 * Self.hour)
    }

    @Test("The phone's time beside a reading is optional and left out when unknown")
    func phoneTimeIsOptional() throws {
        var meta = recording()
        meta.watchClock = WatchClockMeta(sampleIndex: 320, wallMs: Self.recorded)
        #expect(try !json(meta).contains("phoneMs"))
        let old = #"{"sampleIndex":320,"wallMs":1790000000000}"#
        #expect(
            try JSONDecoder().decode(WatchClockMeta.self, from: Data(old.utf8))
                == WatchClockMeta(sampleIndex: 320, wallMs: Self.recorded))
        meta.watchClock?.phoneMs = Self.recorded + 5
        let decoded = try JSONDecoder().decode(SegmentMeta.self, from: JSONEncoder().encode(meta))
        #expect(decoded.watchClock?.phoneMs == Self.recorded + 5)
    }

    @Test("The values a swap adds are the ones on disk")
    func swapVocabulary() throws {
        #expect(GapMeta.originOtherWatch == "other_watch")
        #expect(CloseReasonMeta.handedOver.kind == "handed_over")
        var meta = recording(watchId: "w2")
        meta.closeReason = .handedOver
        #expect(try JSONDecoder().decode(SegmentMeta.self, from: JSONEncoder().encode(meta)) == meta)
    }
}
