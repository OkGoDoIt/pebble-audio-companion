import Foundation
import Testing
import WireProtocol

@testable import SegmentStore

/// The second microphone is stored in the same record as the first: whatever happens to a
/// recording's audio happens to both, and everything that listens still hears only the first.
@Suite struct SecondMicrophoneTests {
    private let streamId: UInt32 = 0x5EED_0007
    private let clock = ClockBox(1_000_000)

    /// The shape of a 16.8 kbps frame: narrowband mode 5, wideband mode 1.
    private func speex(_ fill: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: UInt8(fill & 0x7F), count: 42)
        bytes[0] = 0b0010_1000 | bytes[0] & 0b111
        bytes[37] = bytes[37] & 0xF0 | 0b1001
        return bytes
    }

    private func frames(_ sequences: Range<UInt32>, both: (UInt32) -> Bool = { _ in true }) -> [SegmentFrame] {
        sequences.map { n in
            SegmentFrame(
                sequence: n, sampleIndex: UInt64(n) * 320, payload: speex(Int(n)),
                secondPayload: both(n) ? speex(Int(n) + 64) : [])
        }
    }

    private func record(_ store: SegmentStore, _ frames: [SegmentFrame]) async throws -> String {
        try await store.openSegment(
            start: StreamStart(
                protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
                sampleRateHz: 16000, bitRateBps: 16_800, frameDurationMs: 20,
                startTimeMs: 1_781_000_000_000, startMonotonicMs: 1, flags: 0),
            receivedAtMs: clock.now, provenance: nil)
        let stored = try await store.appendFrames(streamId: streamId, frames: frames)
        #expect(stored == frames)
        return try #require(await store.openSegmentId)
    }

    private func same(_ records: [FrameRecord], _ frames: [SegmentFrame]) -> Bool {
        records.count == frames.count
            && zip(records, frames).allSatisfy {
                $0.sequence == $1.sequence && $0.sampleIndex == $1.sampleIndex && $0.payload == $1.payload
                    && $0.secondPayload == $1.secondPayload
            }
    }

    @Test func bothAreStoredAndReadBackThroughACrash() async throws {
        let root = try makeTempRoot("second-mic")
        // The watch leaves the second out when it is short of room or time.
        let sent = frames(0..<60) { !(20..<30).contains($0) }
        let store = SegmentStore(root: root, nowMs: { [clock] in clock.now })
        let id = try await record(store, sent)
        #expect(same(await store.readFrames(id), sent))
        #expect(same(SegmentFileReader(root: root).readFrames(id), sent))
        #expect(await store.logSizeBytes(id) == Int64(60 * 14 + 50 * 84 + 10 * 42))

        // The phone dies in the middle of a record: the whole ones survive, both microphones.
        let log = root.appendingPathComponent("segments/\(id)\(SegmentStore.logSuffix)")
        try appendBytes([UInt8](repeating: 1, count: 40), to: log)
        let restarted = SegmentStore(root: root, nowMs: { [clock] in clock.now })
        try await restarted.recover()
        #expect(same(await restarted.readFrames(id), sent))
        #expect(await restarted.readMeta(id)?.frameCount == 60)
    }

    // Deleting a conversation has to take what both microphones heard.
    @Test func deletingAStretchRemovesBoth() async throws {
        let root = try makeTempRoot("second-mic-delete")
        let store = SegmentStore(root: root, nowMs: { [clock] in clock.now })
        let sent = frames(0..<50)
        let id = try await record(store, sent)
        try await store.closeSegment(
            reason: .stopped(reasonRaw: 0, finalSequence: 49, finalSampleIndex: 16_000))
        let silence = speex(0)

        #expect(try await store.silenceAudio(id, mediaRangeMs: 200..<600, silenceFrame: silence) == 20)
        let after = await store.readFrames(id)
        #expect(after[10..<30].allSatisfy { $0.payload == silence && $0.secondPayload.isEmpty })
        #expect(same(Array(after[..<10] + after[30...]), Array(sent[..<10] + sent[30...])))
        let log = root.appendingPathComponent("segments/\(id)\(SegmentStore.logSuffix)")
        let bytes = [UInt8](try Data(contentsOf: log))
        for gone in sent[10..<30] {
            #expect(!bytes.contains(gone.payload) && !bytes.contains(gone.secondPayload))
        }
        #expect(await store.readMeta(id)?.logBytes == Int64(bytes.count))

        // A first microphone already silent does not hide that the second is not.
        let quiet = SegmentFrame(sequence: 0, sampleIndex: 0, payload: silence, secondPayload: speex(9))
        let other = SegmentStore(root: try makeTempRoot("second-mic-quiet"), nowMs: { [clock] in clock.now })
        let otherId = try await record(other, [quiet])
        try await other.closeSegment(reason: .interrupted)
        #expect(try await other.silenceAudio(otherId, mediaRangeMs: 0..<20, silenceFrame: silence) == 1)
        #expect(await other.readFrames(otherId).first?.secondPayload.isEmpty == true)
    }
}
