import Foundation

// Which watch was the one in use, over time.
//
// A person may own two watches and wears one at a time. `WatchUseJournal` (AppDB) keeps the
// decisions; this is their meaning, as a value the store, the grouper, and the readers can all ask.
// It lives here because the store needs it: what a gap record is about depends on whether its
// watch was in use (`labelled`).

/// One row of the journal: from when a watch was in use, and why it was chosen.
public struct WatchUseInterval: Equatable, Hashable, Sendable {
    public var id: Int64?
    public var watchId: String
    public var startMs: Int64
    /// When another watch took over; nil for the one in use now.
    public var endMs: Int64?
    /// The arbiter's word for the decision. Kept for the log; nothing reads it back.
    public var reason: String

    public init(
        id: Int64? = nil, watchId: String, startMs: Int64, endMs: Int64? = nil, reason: String
    ) {
        self.id = id
        self.watchId = watchId
        self.startMs = startMs
        self.endMs = endMs
        self.reason = reason
    }
}

/// An unbroken stretch of one watch being in use.
public struct WatchUseStretch: Equatable, Hashable, Sendable {
    public var watchId: String
    public var startMs: Int64
    public var endMs: Int64

    public init(watchId: String, startMs: Int64, endMs: Int64) {
        self.watchId = watchId
        self.startMs = startMs
        self.endMs = endMs
    }
}

public struct WatchUseTimeline: Equatable, Hashable, Sendable {
    /// A library that has only ever known one watch.
    public static let firstWatchOnly = WatchUseTimeline([])

    /// Where the watch in use changed, ascending, neighbours always different. Before the first
    /// one it was `SegmentMeta.firstWatchId`.
    private let changes: [Change]

    private struct Change: Equatable, Hashable, Sendable {
        var atMs: Int64
        var watchId: String
    }

    public init(_ intervals: [WatchUseInterval]) {
        let ordered = intervals.sorted {
            $0.startMs == $1.startMs ? ($0.id ?? 0) < ($1.id ?? 0) : $0.startMs < $1.startMs
        }
        var changes: [Change] = []
        for row in ordered {
            // A decision made at the same instant as the one before replaces it.
            if changes.last?.atMs == row.startMs { changes.removeLast() }
            if (changes.last?.watchId ?? SegmentMeta.firstWatchId) != row.watchId {
                changes.append(Change(atMs: row.startMs, watchId: row.watchId))
            }
        }
        self.changes = changes
    }

    /// True when no watch but the first has ever been in use.
    public var isFirstWatchOnly: Bool { changes.isEmpty }

    public func watch(atMs: Int64) -> String {
        changes.last { $0.atMs <= atMs }?.watchId ?? SegmentMeta.firstWatchId
    }

    /// Who was in use when, over `[fromMs, toMs)`: ascending, no holes, neighbours different.
    public func stretches(fromMs: Int64, toMs: Int64) -> [WatchUseStretch] {
        guard toMs > fromMs else { return [] }
        var out: [WatchUseStretch] = []
        var cursor = fromMs
        var watchId = watch(atMs: fromMs)
        for change in changes where change.atMs > fromMs && change.atMs < toMs {
            out.append(WatchUseStretch(watchId: watchId, startMs: cursor, endMs: change.atMs))
            cursor = change.atMs
            watchId = change.watchId
        }
        out.append(WatchUseStretch(watchId: watchId, startMs: cursor, endMs: toMs))
        return out
    }

    /// How far apart the two watches' accounts of one instant may be: their clocks, the delay
    /// between a decision and the pause it causes, and a frame or two of rounding.
    public static let slackMs: Int64 = 3_000

    /// `gaps` of one recording with every stretch that fell while another watch was in use marked
    /// as such (`GapMeta.originOtherWatch`). A record that crosses a hand-over is split there; the
    /// part inside this watch's own time keeps what the watch said about it.
    ///
    /// A pause or a quiet of a few seconds between the hand-over and the record's edge belongs to
    /// the hand-over (`slackMs`). Loss that short is still said.
    ///
    /// Safe to run twice, and returns the list untouched when there is nothing to mark.
    public func labelled(_ gaps: [GapMeta], in meta: SegmentMeta) -> [GapMeta] {
        guard !(isFirstWatchOnly && meta.watch == SegmentMeta.firstWatchId), !gaps.isEmpty,
            meta.frameDurationMs > 0, meta.frameSamples > 0, meta.sampleRateHz > 0
        else { return gaps }
        let anchor = meta.sampleClockAnchorMs
        let frameMs = Int64(meta.frameDurationMs)
        let classifier = GapClassifier(gaps)
        var out: [GapMeta] = []
        out.reserveCapacity(gaps.count)
        for gap in gaps {
            guard gap.origin != GapMeta.originOtherWatch, gap.missingFrameCount > 0 else {
                out.append(gap)
                continue
            }
            let start =
                anchor + Int64(gap.firstMissingSampleIndex) * 1_000 / Int64(meta.sampleRateHz)
            let end = start + Int64(gap.missingFrameCount) * frameMs
            var parts = stretches(fromMs: start, toMs: end)
            guard parts.contains(where: { $0.watchId != meta.watch }) else {
                out.append(gap)
                continue
            }
            // `.userDisabled` here is the app's own pause of the watch it is handing over from.
            if classifier.classify(gap) != .loss
                || gap.origin == GapMeta.originWatch && gapReason(of: gap) == .userDisabled
            {
                // Every neighbour of an own-time part is another watch's.
                parts = parts.filter {
                    $0.watchId != meta.watch || $0.endMs - $0.startMs > Self.slackMs
                }
            }
            // Frame edges: each part starts where the one before it ended, the last ends the gap.
            var frame: UInt32 = 0
            for index in parts.indices {
                let isLast = index == parts.count - 1
                let upTo =
                    isLast
                    ? gap.missingFrameCount
                    : UInt32(
                        min(
                            max((parts[index + 1].startMs - start) / frameMs, Int64(frame)),
                            Int64(gap.missingFrameCount)))
                guard upTo > frame else { continue }
                var part = gap
                part.firstMissingSequence = gap.firstMissingSequence &+ frame
                part.firstMissingSampleIndex =
                    gap.firstMissingSampleIndex + UInt64(frame) * UInt64(meta.frameSamples)
                part.missingFrameCount = upTo - frame
                if parts[index].watchId != meta.watch { part.origin = GapMeta.originOtherWatch }
                if var last = out.last, frame > 0, last.origin == part.origin {
                    last.missingFrameCount += part.missingFrameCount
                    out[out.count - 1] = last
                } else {
                    out.append(part)
                }
                frame = upTo
            }
        }
        return out
    }
}
