import Foundation
import SegmentStore
import Testing

@testable import AppDB

// With its spool in external memory the watch keeps minutes of audio while the phone is out of
// reach, and sends it all when the phone is back. Arrival then says nothing about when that audio
// was recorded: a recording made entirely of held audio has no on-time frame to show the least
// lag. The watch's own reading of its capture clock (STREAM_TIME, `SegmentMeta.watchClock`)
// places it instead.

@Suite("audio the watch held")
struct HeldAudioWatchClockTests {
    static let stream: UInt32 = 0x2A
    /// 2026-10-23 00:00Z, the stream's birth on the watch's clock.
    static let birth: Int64 = 1_792_713_600_000
    static let minute: Int64 = 60_000

    /// A ten-minute recording captured from `recordedAtMs` on the watch's clock and received in
    /// one burst `heldMs` later. The sample clock has fallen `slipMs` behind the watch's clock.
    static func heldRecording(recordedAtMs: Int64, heldMs: Int64, slipMs: Int64 = 0) -> SegmentMeta {
        let first = UInt64(recordedAtMs - slipMs - birth) * 16
        let duration = UInt64(10 * minute) * 16
        var meta = makeSegment(
            id: "seg-held", stream: stream, startTimeMs: birth, firstSample: first,
            durationSamples: duration, close: .rotated, tz: "UTC")
        let arrived = recordedAtMs + heldMs
        meta.receivedAtMs = arrived
        meta.headReceivedAtMs = arrived + 20_000
        meta.closedAtMs = arrived + 20_000
        return meta
    }

    @Test("placed where the watch's clock says, not where it arrived")
    func heldAudioIsPlacedByTheWatchClock() throws {
        let recorded = Self.birth + 6 * 60 * Self.minute
        var meta = Self.heldRecording(recordedAtMs: recorded, heldMs: 20 * Self.minute)
        // Without a reading, arrival evidence files it late: by the least lag it shows, which
        // for audio sent in one burst is the newest frame's, ten minutes here.
        #expect(meta.startWallMs > recorded + 9 * Self.minute)

        // The watch's reading, taken as it sent the burst: the sample after the recording,
        // captured at the end of it.
        let end = try #require(meta.lastSampleIndexExclusive)
        meta.watchClock = WatchClockMeta(sampleIndex: end, wallMs: recorded + 10 * Self.minute)
        #expect(meta.sampleClockAnchorMs == Self.birth)
        #expect(meta.startWallMs == recorded)
        #expect(ConversationGrouper.segmentStartMs(meta) == recorded)
        #expect(SegmentMediaClock(meta).startWallMs == recorded)
    }

    @Test("a sample clock that slipped is corrected by the same reading")
    func slipIsCorrected() throws {
        let recorded = Self.birth + 30 * 60 * Self.minute
        var meta = Self.heldRecording(recordedAtMs: recorded, heldMs: 8 * Self.minute, slipMs: 90_000)
        let end = try #require(meta.lastSampleIndexExclusive)
        meta.watchClock = WatchClockMeta(sampleIndex: end, wallMs: recorded + 10 * Self.minute)
        #expect(meta.startWallMs == recorded)
    }

    @Test("no reading, an unset watch clock, or an unbelievable one: arrival places it as before")
    func unusableReadingsFallBack() throws {
        let recorded = Self.birth + 6 * 60 * Self.minute
        let plain = Self.heldRecording(recordedAtMs: recorded, heldMs: 3_000)
        let end = try #require(plain.lastSampleIndexExclusive)

        var unset = plain
        unset.watchClock = WatchClockMeta(sampleIndex: end, wallMs: 1_000_000)
        #expect(unset.startWallMs == plain.startWallMs)

        var tooOld = plain
        tooOld.watchClock = WatchClockMeta(
            sampleIndex: end, wallMs: recorded - 3 * SegmentMeta.longestHeldMs)
        #expect(tooOld.startWallMs == plain.startWallMs)
    }

    @Test("the reading is kept in the sidecar, and absent from sidecars without one")
    func roundTrips() throws {
        var meta = Self.heldRecording(recordedAtMs: Self.birth + Self.minute, heldMs: 5_000)
        let plain = String(decoding: try JSONEncoder().encode(meta), as: UTF8.self)
        #expect(!plain.contains("watchClock"))
        meta.watchClock = WatchClockMeta(sampleIndex: 1_234_560, wallMs: Self.birth + 77_160)
        let decoded = try JSONDecoder().decode(SegmentMeta.self, from: try JSONEncoder().encode(meta))
        #expect(decoded.watchClock == meta.watchClock)
    }
}
