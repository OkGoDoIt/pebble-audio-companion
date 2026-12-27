import Foundation
import WireProtocol

/// One watch's way into the store.
///
/// The store holds a recording open for every watch that is streaming. Whoever drives one watch
/// gets this instead of the store, so it can only ever open, append to, flush and close that
/// watch's recording. The flush is why that matters: a CHECKPOINT tells a watch to delete its
/// copy, and one that had flushed the OTHER watch's recording would delete audio that is still
/// only in memory.
public struct WatchSegmentSink: SegmentSink {
    public let watch: WatchID
    private let store: SegmentStore

    init(store: SegmentStore, watch: WatchID) {
        self.store = store
        self.watch = watch
    }

    @discardableResult
    public func openSegment(
        start: StreamStart, receivedAtMs: Int64, provenance: SegmentProvenance?
    ) async throws -> StreamContinuation? {
        try await store.openSegment(
            start: start, receivedAtMs: receivedAtMs, provenance: provenance, watch: watch)
    }

    public func appendFrames(streamId: UInt32, frames: [SegmentFrame]) async throws -> [SegmentFrame] {
        try await store.appendFrames(streamId: streamId, frames: frames, watch: watch)
    }

    public func recordGap(streamId: UInt32, gap: GapRecord) async throws {
        try await store.recordGap(streamId: streamId, gap: gap, watch: watch)
    }

    public func noteStreamTime(streamId: UInt32, sampleIndex: UInt64, wallMs: Int64) async throws {
        try await store.noteStreamTime(
            streamId: streamId, sampleIndex: sampleIndex, wallMs: wallMs, watch: watch)
    }

    public func noteCapturedBy(_ source: CapturedByMeta) async {
        await store.noteCapturedBy(source, watch: watch)
    }

    public func closeSegment(reason: SegmentCloseReason) async throws {
        try await store.closeSegment(reason: reason, watch: watch)
    }

    public func flush() async throws {
        try await store.flush(watch: watch)
    }
}
