import AppDB
import Foundation
import SegmentStore
import WireProtocol

// Two watches' recordings as values, for the pure rules: placed exactly where the test says (the
// watch's clock reading pins them, as a real STREAM_TIME does), every hole a gap record.

enum TwoWatch {
    static let second: Int64 = 1_000
    static let minute: Int64 = 60_000
    static let hour: Int64 = 3_600_000
    /// 2026-06-10 09:00 UTC, inside one logical day.
    static let morning: Int64 = 1_781_082_000_000

    /// A stretch of a recording with nothing stored: when, and what its record says.
    struct Hole {
        var startMs: Int64
        var endMs: Int64
        var origin = GapMeta.originWatch
        var reason: GapReason?

        static func lost(_ startMs: Int64, _ endMs: Int64) -> Hole {
            Hole(startMs: startMs, endMs: endMs, reason: .spoolOverflow)
        }
        static func quiet(_ startMs: Int64, _ endMs: Int64) -> Hole {
            Hole(startMs: startMs, endMs: endMs, reason: .silenceSuppressed)
        }
        static func busy(_ startMs: Int64, _ endMs: Int64) -> Hole {
            Hole(startMs: startMs, endMs: endMs, reason: .watchBusy)
        }
        static func powerSave(_ startMs: Int64, _ endMs: Int64) -> Hole {
            Hole(startMs: startMs, endMs: endMs, reason: .powerSave)
        }
        /// As the store keeps the time the app paused this watch for the other.
        static func otherWatch(_ startMs: Int64, _ endMs: Int64) -> Hole {
            Hole(startMs: startMs, endMs: endMs, origin: GapMeta.originOtherWatch, reason: .userDisabled)
        }
    }

    /// A recording of `watchId` over `[startMs, endMs)` of the wall clock. `arrivedAtMs` is when
    /// the phone opened it, the start unless the watch had held it.
    static func recording(
        _ id: String, watch watchId: String?, from startMs: Int64, to endMs: Int64,
        holes: [Hole] = [], stream: UInt32? = nil, arrivedAtMs: Int64? = nil, open: Bool = false,
        close: CloseReasonMeta = .interrupted, state: TranscriptionState = .complete
    ) -> SegmentMeta {
        let frames = UInt64((endMs - startMs) / 20)
        let gaps = holes.map { hole in
            GapMeta(
                firstMissingSequence: UInt32((hole.startMs - startMs) / 20),
                missingFrameCount: UInt32((hole.endMs - hole.startMs) / 20),
                firstMissingSampleIndex: UInt64((hole.startMs - startMs) * 16), origin: hole.origin,
                reasonRaw: hole.reason.map { Int($0.rawValue) })
        }
        let missing = holes.reduce(Int64(0)) { total, hole in
            total + max(min(hole.endMs, endMs) - max(hole.startMs, startMs), 0) / 20
        }
        let arrived = arrivedAtMs ?? startMs
        return SegmentMeta(
            segmentId: id, streamId: stream ?? (watchId == nil ? 0x1000 : 0x2000), protocolVersion: 2,
            codecIdRaw: CodecId.speexWideband.rawValue, channels: 1, frameSamples: 320,
            sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
            startTimeMs: UInt64(startMs), startMonotonicMs: 0, receivedAtMs: arrived,
            firstSequence: 0, lastSequence: UInt32(frames - 1), firstSampleIndex: 0,
            lastSampleIndexExclusive: frames * 320, headReceivedAtMs: arrived + (endMs - startMs),
            watchClock: WatchClockMeta(
                sampleIndex: frames * 320, wallMs: endMs, phoneMs: endMs),
            frameCount: Int64(frames) - missing, gaps: gaps, closeReason: open ? nil : close,
            closedAtMs: open ? nil : max(arrived, endMs), transcriptionState: state,
            recordedTimeZone: "UTC", watchId: watchId)
    }
}
