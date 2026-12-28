import Foundation
import os
import SegmentStore
import WireProtocol

// Port of the `TeeSegmentSink` half of `app/.../LiveAudioMonitor.kt`.

/// Forwards one watch's audio to the durable `SegmentStore` first (durability is what checkpoints
/// are computed from), then feeds the live monitor.
public final class TeeSegmentSink: SegmentSink {
    private let store: SegmentStore
    private let watch: WatchID
    private let durable: WatchSegmentSink
    private let monitor: LiveAudioMonitor
    private let nowMs: @Sendable () -> Int64
    /// Optional live-audio fan-out for real-time cloud transcription; nil disables it.
    private let tap: LiveAudioTap?
    /// Whether this watch is the one to follow live. A watch that is not in use can still be
    /// sending what it recorded earlier, and that is stored but not shown, or transcribed, as
    /// happening now.
    private let isLive: @Sendable () -> Bool
    /// Called when a segment becomes newly eligible for closed-segment processing.
    private let onSegmentClosed: @Sendable () -> Void
    /// The segment the live side was last told is open. Only the session of this one watch calls
    /// this sink, one call at a time.
    private let announced = OSAllocatedUnfairLock<String?>(initialState: nil)

    private let captureHead = OSAllocatedUnfairLock<LiveAudioMonitor.CaptureHead?>(initialState: nil)

    private func head(for streamId: UInt32) -> LiveAudioMonitor.CaptureHead? {
        captureHead.withLock { $0?.streamId == streamId ? $0 : nil }
    }

    public init(
        store: SegmentStore,
        watch: WatchID = .first,
        monitor: LiveAudioMonitor,
        nowMs: @escaping @Sendable () -> Int64,
        tap: LiveAudioTap? = nil,
        isLive: @escaping @Sendable () -> Bool = { true },
        onSegmentClosed: @escaping @Sendable () -> Void = {}
    ) {
        self.store = store
        self.watch = watch
        self.durable = store.sink(for: watch)
        self.monitor = monitor
        self.nowMs = nowMs
        self.tap = tap
        self.isLive = isLive
        self.onSegmentClosed = onSegmentClosed
    }

    @discardableResult
    public func openSegment(
        start: StreamStart, receivedAtMs: Int64, provenance: SegmentProvenance?
    ) async throws -> StreamContinuation? {
        captureHead.withLock { $0 = nil }
        let previousId = await store.openSegmentId(of: watch)
        // Returned, not dropped: it is how the receiver learns where a resumed stream's stored
        // audio ends (see `StreamContinuation`).
        let continuation = try await durable.openSegment(
            start: start, receivedAtMs: receivedAtMs, provenance: provenance)
        let segmentId = await store.openSegmentId(of: watch)
        if let previousId, previousId != segmentId { onSegmentClosed() }
        await follow(isLive() ? segmentId : nil, reopened: true)
        return continuation
    }

    /// Forwarded, not defaulted: the durable store is the thing that has to reach the disk before
    /// the receiver checkpoints. See `SegmentStore.appendFrames`.
    public func flush() async throws {
        try await durable.flush()
    }

    public func appendFrames(streamId: UInt32, frames: [SegmentFrame]) async throws -> [SegmentFrame] {
        let receivingSegmentId = await store.openSegmentId(of: watch)
        // Only forward what the store actually persisted: a post-RESUME rewind re-sends frames
        // the store dedupes, and the live waveform / live transcription must not replay them.
        let accepted = try await durable.appendFrames(streamId: streamId, frames: frames)
        if !accepted.isEmpty, isLive() {
            // Its recording was open already when this watch became the one in use.
            await follow(receivingSegmentId)
            await monitor.onFrames(
                segmentId: receivingSegmentId, frames: accepted, receivedAtMs: nowMs(),
                head: head(for: streamId))
            if let tap, let receivingSegmentId {
                tap.emit(.framesAppended(segmentId: receivingSegmentId, frames: accepted))
            }
        }

        let nextSegmentId = await store.openSegmentId(of: watch)
        if let receivingSegmentId, receivingSegmentId != nextSegmentId { onSegmentClosed() }
        await follow(isLive() ? nextSegmentId : nil)
        return accepted
    }

    public func noteStreamTime(streamId: UInt32, sampleIndex: UInt64, wallMs: Int64) async throws {
        let now = nowMs()
        captureHead.withLock {
            $0 = .init(streamId: streamId, sampleIndex: sampleIndex, receivedAtMs: now)
        }
        try await durable.noteStreamTime(streamId: streamId, sampleIndex: sampleIndex, wallMs: wallMs)
    }

    public func noteCapturedBy(_ source: CapturedByMeta) async {
        await durable.noteCapturedBy(source)
    }

    public func recordGap(streamId: UInt32, gap: GapRecord) async throws {
        try await durable.recordGap(streamId: streamId, gap: gap)
        let silence: Bool
        if case .watchReported(let reasonRaw, _) = gap.origin {
            silence = UInt8(exactly: reasonRaw).flatMap(GapReason.init(rawValue:))?.isSilence == true
        } else {
            silence = false
        }
        guard isLive() else { return }
        await monitor.onGap(
            receivedAtMs: nowMs(),
            approxDurationMs: Int64(gap.missingFrameCount) * 20,
            silence: silence,
            sampleIndex: gap.firstMissingSampleIndex, head: head(for: streamId))
    }

    public func closeSegment(reason: SegmentCloseReason) async throws {
        let closingId = await store.openSegmentId(of: watch)
        try await durable.closeSegment(reason: reason)
        await follow(nil)
        if closingId != nil { onSegmentClosed() }
    }

    /// Tells the live side which of this watch's recordings is open now, when that is news.
    private func follow(_ segmentId: String?, reopened: Bool = false) async {
        let before = announced.withLock { announced in
            defer { announced = segmentId }
            return announced
        }
        if let before, before != segmentId { tap?.emit(.segmentClosed(segmentId: before)) }
        if let segmentId, reopened || before != segmentId { await emitSegmentOpened(segmentId) }
    }

    private func emitSegmentOpened(_ segmentId: String) async {
        guard let meta = await store.readMeta(segmentId) else { return }
        tap?.emit(
            .segmentOpened(
                LiveAudioEvent.SegmentOpened(
                    segmentId: segmentId,
                    sampleRateHz: Int(meta.sampleRateHz),
                    bitRateBps: Int(meta.bitRateBps),
                    frameSamples: meta.frameSamples
                )
            )
        )
    }
}
