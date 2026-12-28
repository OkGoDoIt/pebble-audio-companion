#if os(macOS)
import Foundation
import Receiver
import SegmentStore
import Testing

/// All the audio virtual watches heard, as the store has it: see `HeardFrame`.
struct HeardAudio {
    private(set) var stored: [HeardFrame: Int] = [:]
    /// Frames whose place on the timeline is more than two seconds from when they were heard.
    private(set) var misplaced: [(HeardFrame, Int64)] = []
    /// Recordings with more than one watch's audio in them.
    private(set) var mixed: [String] = []
    /// Frames with what the second microphone heard in the same 20 ms.
    private(set) var withSecond: Set<HeardFrame> = []
    /// Frames beside which something else is stored.
    private(set) var mismatched: [HeardFrame] = []
    /// Audio recorded as lost, by watch.
    private(set) var lostMs: [UInt8: Int64] = [:]

    /// - Parameter clockErrorsMs: how far each watch's own clock is ahead of the phone's.
    init(in store: SegmentStore, clockErrorsMs: [UInt8: Int64] = [:]) async {
        for meta in await store.listSegments() {
            var watches = Set<UInt8>()
            for frame in await store.readFrames(meta.segmentId) {
                guard let heard = HeardFrame(payload: frame.payload) else {
                    Issue.record("a frame no watch sent, in \(meta.segmentId)")
                    continue
                }
                watches.insert(heard.watch)
                stored[heard, default: 0] += 1
                if !frame.secondPayload.isEmpty {
                    if HeardFrame(payload: frame.secondPayload, second: true) == heard {
                        withSecond.insert(heard)
                    } else {
                        mismatched.append(heard)
                    }
                }
                let placed = meta.sampleClockAnchorMs + Int64(frame.sampleIndex / 16)
                let off = placed - (heard.capturedAtMs - (clockErrorsMs[heard.watch] ?? 0) - 20)
                if abs(off) > 2_000 { misplaced.append((heard, off)) }
            }
            if watches.count > 1 { mixed.append(meta.segmentId) }
            guard let watch = watches.first else { continue }
            lostMs[watch, default: 0] += meta.gaps.reduce(0) { $0 + Int64($1.missingFrameCount) * 20 }
            let filedUnder = meta.watchId ?? "w1"
            #expect(filedUnder == "w\(watch)", "\(meta.segmentId) is filed under \(filedUnder)")
        }
    }

    func numbers(of watch: UInt8) -> Set<UInt32> {
        Set(stored.keys.filter { $0.watch == watch }.map(\.number))
    }

    /// Everything the watches heard is stored once, in its own watch's recording, at the right
    /// time. A watch that is recording may have its newest two seconds still on their way.
    ///
    /// What a watch recorded while it was not in use (`unused`, its frames by number) may be missing.
    func expectAll(
        from watches: [VirtualWatch], unused: [UInt8: Set<UInt32>] = [:],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for watch in watches {
            let have = numbers(of: watch.number)
            let onTheWay: UInt32 = watch.state.microphoneOn ? 100 : 0
            let due = watch.state.captured > onTheWay ? watch.state.captured - onTheWay : 0
            let missing = (0..<due).filter {
                !have.contains($0) && unused[watch.number]?.contains($0) != true
            }
            #expect(
                missing.isEmpty,
                "watch \(watch.number): \(missing.count) of \(due) frames not stored, from \(missing.first ?? 0)",
                sourceLocation: sourceLocation)
        }
        let twice = stored.filter { $0.value > 1 }
        #expect(twice.isEmpty, "\(twice.count) frames stored more than once", sourceLocation: sourceLocation)
        #expect(mixed.isEmpty, "mixed: \(mixed)", sourceLocation: sourceLocation)
        #expect(
            mismatched.isEmpty, "\(mismatched.count) frames beside another moment's second microphone",
            sourceLocation: sourceLocation)
        #expect(
            misplaced.isEmpty,
            "\(misplaced.count) frames misplaced, the first by \(misplaced.first?.1 ?? 0) ms",
            sourceLocation: sourceLocation)
    }

    /// The second microphone is there all along, but for the start of a recording, before the phone
    /// has asked for it. A watch that cannot record it has none.
    func expectBothMicrophones(
        from watches: [VirtualWatch], sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for watch in watches {
            let all = stored.keys.filter { $0.watch == watch.number }.count
            let both = withSecond.filter { $0.watch == watch.number }.count
            if watch.recordsBothMicrophones {
                #expect(
                    all - both <= all / 20 + 100,
                    "watch \(watch.number): \(both) of \(all) frames have the second microphone",
                    sourceLocation: sourceLocation)
            } else {
                #expect(both == 0, sourceLocation: sourceLocation)
            }
        }
    }

    /// Between these two times one watch or another heard everything: no stretch longer than a
    /// tenth of a second is in no recording at all.
    func holes(from: Int64, to: Int64) -> [(from: Int64, ms: Int64)] {
        var holes: [(Int64, Int64)] = []
        var heardUntil = from
        for at in stored.keys.map(\.capturedAtMs).sorted() where at > from && at <= to {
            if at - 20 - heardUntil > 100 { holes.append((heardUntil, at - 20 - heardUntil)) }
            heardUntil = max(heardUntil, at)
        }
        if to - heardUntil > 100 { holes.append((heardUntil, to - heardUntil)) }
        return holes
    }
}
#endif
