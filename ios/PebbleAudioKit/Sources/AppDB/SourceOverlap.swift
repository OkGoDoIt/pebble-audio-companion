import Foundation
import GRDB
import SegmentStore

// Which part of each recording the timeline is made of, when two watches recorded the same minutes.
//
// Both watches may record at once: while a swap is being decided, in the seconds around a
// hand-over, when a watch comes back with audio it was holding. Everything they send is stored and
// stays stored; what is decided here is which copy the conversations are built from:
//
//  - the watch in use (`WatchUseTimeline`) wins wherever it has audio. A quiet it reported counts:
//    it was listening, and heard nothing;
//  - the other watch fills only where the watch in use has none: a loss, a power-save pause, before
//    it started, after it stopped;
//  - minutes the person deleted from one watch (`DeletedMinutes`) are shown from neither.
//
// The answer goes into the grouper, so a second copy is in no piece of any conversation, and
// everything that reads a conversation through its pieces follows without knowing there were two.
//
// Overlaps between two recordings of ONE watch are none of this file's business and are left
// exactly as they are. A library one watch recorded is whole, always, and costs one comparison
// per recording to say so.

/// A stretch of one recording that the timeline is made of.
public struct SourceSlice: Equatable, Hashable, Sendable {
    /// The stored audio, in the recording's own media clock.
    public var piece: ConversationMember
    /// The wall clock this recording answers for: its audio here, and any hole in it that nobody
    /// filled.
    public var startWallMs: Int64
    public var endWallMs: Int64

    public init(piece: ConversationMember, startWallMs: Int64, endWallMs: Int64) {
        self.piece = piece
        self.startWallMs = startWallMs
        self.endWallMs = endWallMs
    }
}

/// What every recording contributes to the timeline.
public struct SourceContributions: Equatable, Sendable {
    /// Only the recordings that do not contribute whole; empty for one that contributes nothing.
    var partial: [String: [SourceSlice]]

    /// Every recording, whole: what one watch's library always gives.
    public static let whole = SourceContributions(partial: [:])

    /// The recording's slices in order, or nil when it contributes whole.
    public func slices(of segmentId: String) -> [SourceSlice]? { partial[segmentId] }

    /// Nothing of this recording is on the timeline: another watch's covers all of it.
    public func isCovered(_ segmentId: String) -> Bool { partial[segmentId]?.isEmpty == true }

    /// This recording is the one the timeline shows at an instant: whether to show a turn of its
    /// that starts then, for a reader that goes by the clock and not by a conversation's pieces.
    public func shows(_ segmentId: String, atMs: Int64) -> Bool {
        partial[segmentId]?.contains { $0.startWallMs <= atMs && atMs < $0.endWallMs } ?? true
    }

    /// The pieces of the recording that are on the timeline.
    public func pieces(of segmentId: String) -> [ConversationMember] {
        partial[segmentId]?.map(\.piece) ?? [ConversationMember(segmentId: segmentId)]
    }
}

public enum SourceOverlap {
    /// A hole this short is not worth filling: it would have the other watch's whole recording
    /// transcribed for a word or two. It is also how far apart two watches may put one instant.
    static let slackMs = WatchUseTimeline.slackMs
    /// How far the edge between two copies may move to keep a sentence in one piece.
    static let maxEdgeMoveMs: Int64 = 30_000
    /// Where a recording that is still open ends. Far, and safe to add to.
    private static let far = Int64.max / 4

    public static func contributions(
        segments: [SegmentMeta], use: WatchUseTimeline, openSegmentIds: Set<String> = [],
        deleted: [DeletedMinutes] = [], evidence: [String: SegmentSpeechEvidence] = [:],
        memo: SourceOverlapMemo? = nil
    ) -> SourceContributions {
        guard let firstWatch = segments.first?.watch else { return .whole }
        guard
            segments.contains(where: { $0.watch != firstWatch })
                || deleted.contains(where: { $0.watchId != firstWatch })
        else { return .whole }

        struct Placed {
            var meta: SegmentMeta
            var startMs: Int64
            var endMs: Int64
        }
        var placed: [Placed] = segments.map { meta in
            let start = ConversationGrouper.segmentStartMs(meta)
            let isOpen = openSegmentIds.contains(meta.segmentId)
            let end = isOpen ? far : max(ConversationGrouper.segmentEndMs(meta), start + 1)
            return Placed(meta: meta, startMs: start, endMs: end)
        }
        placed.sort { a, b in
            if a.startMs != b.startMs { return a.startMs < b.startMs }
            return a.meta.segmentId < b.meta.segmentId
        }

        // Recordings that touch each other in time are decided together, and a day only one watch
        // recorded is never looked at.
        var out = SourceContributions.whole
        var lower = 0
        while lower < placed.count {
            var upper = lower + 1
            var reach = placed[lower].endMs
            while upper < placed.count, placed[upper].startMs < reach {
                reach = max(reach, placed[upper].endMs)
                upper += 1
            }
            let group = placed[lower..<upper]
            let from = placed[lower].startMs
            let watches = Set(group.map(\.meta.watch))
            let removed = deleted.filter { row in
                row.startMs < reach && row.endMs > from
                    && watches.contains { $0 != row.watchId }
            }
            if watches.count > 1 || !removed.isEmpty {
                let metas = group.map(\.meta)
                let key = memo.map { _ in
                    hash(
                        metas, from: from, to: reach, use: use, openSegmentIds: openSegmentIds,
                        deleted: removed, evidence: evidence)
                }
                let resolved: [String: [SourceSlice]]
                if let memo, let key, let hit = memo.lookup(key) {
                    resolved = hit
                } else {
                    resolved = Cluster(
                        metas: metas, use: use, openSegmentIds: openSegmentIds, deleted: removed,
                        evidence: evidence
                    ).resolve()
                    if let memo, let key { memo.store(key, resolved) }
                }
                out.partial.merge(resolved) { _, latest in latest }
            }
            lower = upper
        }
        memo?.sweep()
        return out
    }

    /// The same, for the watch in use and the deleted minutes as the database has them now.
    public static func contributions(
        segments: [SegmentMeta], openSegmentId: String?,
        evidence: [String: SegmentSpeechEvidence] = [:], memo: SourceOverlapMemo? = nil,
        in db: Database
    ) throws -> SourceContributions {
        contributions(
            segments: segments, use: try WatchUseJournal.fetchTimeline(db),
            openSegmentIds: ConversationGrouper.openSegmentIds(
                among: segments, stored: openSegmentId),
            deleted: try DeletedMinutesStore.fetchAll(db), evidence: evidence, memo: memo)
    }

    /// Everything one group's answer depends on.
    private static func hash(
        _ metas: [SegmentMeta], from: Int64, to: Int64, use: WatchUseTimeline,
        openSegmentIds: Set<String>, deleted: [DeletedMinutes],
        evidence: [String: SegmentSpeechEvidence]
    ) -> Int {
        var hasher = Hasher()
        for meta in metas {
            hasher.combine(meta.segmentId)
            hasher.combine(meta.watchId)
            hasher.combine(meta.receivedAtMs)
            hasher.combine(ConversationGrouper.segmentStartMs(meta))
            hasher.combine(ConversationGrouper.segmentEndMs(meta))
            hasher.combine(meta.frameCount)
            hasher.combine(openSegmentIds.contains(meta.segmentId))
            hasher.combine(meta.gaps.count)
            for gap in meta.gaps {
                hasher.combine(gap.firstMissingSequence)
                hasher.combine(gap.missingFrameCount)
                hasher.combine(gap.origin)
                hasher.combine(gap.reasonRaw)
            }
            let item = evidence[meta.segmentId]
            hasher.combine(item?.isSettled)
            hasher.combine(item?.fingerprint)
        }
        hasher.combine(use.stretches(fromMs: from, toMs: to))
        hasher.combine(deleted)
        return hasher.finalize()
    }

    /// Where an instant is in a recording's stored audio. A recording whose records do not say
    /// where in its span the audio is holds it from its start, which is where its words are placed.
    static func media(atWall wallMs: Int64, startMs: Int64, clock: SegmentMediaClock) -> Int64 {
        let offset = max(wallMs - startMs, 0)
        return clock.isExact ? clock.media(fromWall: offset) : min(offset, clock.mediaSpanMs)
    }

    // MARK: - One group of overlapping recordings

    fileprivate struct Track {
        var meta: SegmentMeta
        var clock: SegmentMediaClock
        var startMs: Int64
        /// Where the recording ends, or is known to reach so far.
        var endMs: Int64
        /// When this watch was listening: its audio and the quiet it reported.
        var heard: [Range<Int64>]
        /// When it has audio.
        var audio: [Range<Int64>]

        init(_ meta: SegmentMeta) {
            self.meta = meta
            clock = SegmentMediaClock(meta)
            startMs = ConversationGrouper.segmentStartMs(meta)
            endMs = ConversationGrouper.segmentEndMs(meta)
            guard clock.isExact else {
                // Its records do not say where in its span the audio is (a counter that ran on
                // through a dropped link). What it holds is taken to follow its start, which is
                // where its words are placed too.
                let end = min(startMs + clock.mediaSpanMs, max(endMs, startMs))
                heard = end > startMs ? [startMs..<end] : []
                audio = heard
                return
            }
            var holes: [Range<Int64>] = []
            var quiet: [Range<Int64>] = []
            if let first = meta.firstSampleIndex {
                let rate = Int64(max(meta.sampleRateHz, 1))
                let classifier = GapClassifier(meta.gaps)
                for gap in meta.gaps {
                    let offset =
                        (Int64(gap.firstMissingSampleIndex) - Int64(first)) * 1_000 / rate
                    let length = Int64(gap.missingFrameCount) * Int64(meta.frameDurationMs)
                    let lower = max(startMs + offset, startMs)
                    let upper = min(startMs + offset + length, endMs)
                    guard upper > lower else { continue }
                    if classifier.classify(gap) == .quiet {
                        quiet.append(lower..<upper)
                    } else {
                        holes.append(lower..<upper)
                    }
                }
            }
            let extent = endMs > startMs ? [startMs..<endMs] : []
            heard = Spans.subtract(Spans.merged(holes), from: extent)
            audio = Spans.subtract(Spans.merged(quiet), from: heard)
        }

        func media(atWall wallMs: Int64) -> Int64 {
            SourceOverlap.media(atWall: wallMs, startMs: startMs, clock: clock)
        }
    }

    /// A stretch of the wall clock and the watch whose recordings speak for it. `watchId` is nil
    /// for deleted minutes nobody speaks for.
    private struct Claim {
        var watchId: String?
        var startMs: Int64
        var endMs: Int64
        /// Some of it was that watch's own time in use, so it is not only a fill.
        var ownTime: Bool
    }

    private struct Cluster {
        var tracks: [Track]
        var watches: [String]
        var use: WatchUseTimeline
        var deleted: [DeletedMinutes]
        var evidence: [String: SegmentSpeechEvidence]
        var heard: [String: [Range<Int64>]] = [:]
        var audio: [String: [Range<Int64>]] = [:]

        init(
            metas: [SegmentMeta], use: WatchUseTimeline, openSegmentIds: Set<String>,
            deleted: [DeletedMinutes], evidence: [String: SegmentSpeechEvidence]
        ) {
            tracks = metas.map(Track.init)
            watches = Set(metas.map(\.watch)).sorted()
            self.use = use
            self.deleted = deleted
            self.evidence = evidence
            for watch in watches {
                let own = tracks.filter { $0.meta.watch == watch }
                // An open recording also speaks for what it has yet to send. If there turns out to
                // be nothing there, the gap records will say so, or it will close.
                let pending = own.filter { openSegmentIds.contains($0.meta.segmentId) }
                    .map { max($0.endMs, $0.startMs)..<far }
                let gone = Spans.merged(
                    deleted.filter { $0.watchId != watch && $0.endMs > $0.startMs }
                        .map { $0.startMs..<$0.endMs })
                heard[watch] = Spans.subtract(
                    gone, from: Spans.merged(own.flatMap(\.heard) + pending))
                audio[watch] = Spans.subtract(gone, from: Spans.merged(own.flatMap(\.audio)))
            }
        }

        func resolve() -> [String: [SourceSlice]] {
            let claims = placedEdges(tiled(withoutTinyFills(rawClaims())))
            guard !claims.isEmpty else { return [:] }
            var out: [String: [SourceSlice]] = [:]
            for track in tracks {
                if let slices = slices(of: track, claims: claims) {
                    out[track.meta.segmentId] = slices
                }
            }
            return out
        }

        /// Who has something for each instant, best first: the watch in use, then the others by
        /// id. Instants nobody has anything for are left out; deleted ones are claimed by nobody.
        private func rawClaims() -> [Claim] {
            let gone = Spans.merged(deleted.map { $0.startMs..<$0.endMs })
            var edges = Set<Int64>()
            for spans in Array(heard.values) + [gone] {
                for span in spans {
                    edges.insert(span.lowerBound)
                    edges.insert(span.upperBound)
                }
            }
            guard let low = edges.min(), let high = edges.max(), high > low else { return [] }
            let stretches = use.stretches(fromMs: low, toMs: high)
            for stretch in stretches { edges.insert(stretch.startMs) }

            var cursors = [String: Int]()
            func has(_ spans: [Range<Int64>], _ key: String, _ atMs: Int64) -> Bool {
                var index = cursors[key] ?? 0
                while index < spans.count, spans[index].upperBound <= atMs { index += 1 }
                cursors[key] = index
                return index < spans.count && spans[index].lowerBound <= atMs
            }
            var out: [Claim] = []
            var stretch = 0
            let ordered = edges.sorted()
            for (start, end) in zip(ordered, ordered.dropFirst()) {
                while stretch + 1 < stretches.count, stretches[stretch + 1].startMs <= start {
                    stretch += 1
                }
                let inUse = stretches[stretch].watchId
                // Every cursor moves on every step.
                let holders = watches.filter { has(heard[$0] ?? [], $0, start) }
                let isGone = has(gone, "", start)
                let winner: String?
                if holders.contains(inUse) {
                    winner = inUse
                } else if let other = holders.first {
                    winner = other
                } else if isGone {
                    winner = nil
                } else {
                    continue
                }
                let own = winner == inUse
                if var last = out.last, last.watchId == winner, last.endMs == start {
                    last.endMs = end
                    last.ownTime = last.ownTime || own
                    out[out.count - 1] = last
                } else {
                    out.append(Claim(watchId: winner, startMs: start, endMs: end, ownTime: own))
                }
            }
            return out
        }

        /// Drops a fill with next to no audio in it, and joins what it stood between.
        private func withoutTinyFills(_ claims: [Claim]) -> [Claim] {
            var out: [Claim] = []
            for claim in claims {
                if let watch = claim.watchId, !claim.ownTime,
                    Spans.length(
                        of: audio[watch] ?? [], within: claim.startMs..<claim.endMs) <= slackMs
                {
                    continue
                }
                if var last = out.last, last.watchId == claim.watchId, claim.watchId != nil {
                    last.endMs = claim.endMs
                    last.ownTime = last.ownTime || claim.ownTime
                    out[out.count - 1] = last
                } else {
                    out.append(claim)
                }
            }
            return out
        }

        /// The claims stretched to meet: time nobody has goes to the watch in use, whose record of
        /// the hole is the one that is shown. The first reaches back and the last on for ever.
        private func tiled(_ claims: [Claim]) -> [Claim] {
            var out = claims
            for index in out.indices.dropLast() where out[index].endMs < out[index + 1].startMs {
                let inUse = use.watch(atMs: out[index].endMs)
                let toLater =
                    out[index].watchId == nil
                    || out[index + 1].watchId == inUse && out[index].watchId != inUse
                if toLater, out[index + 1].watchId != nil {
                    out[index + 1].startMs = out[index].endMs
                } else {
                    out[index].endMs = out[index + 1].startMs
                }
            }
            if !out.isEmpty {
                if out[0].watchId != nil { out[0].startMs = -far }
                if out[out.count - 1].watchId != nil { out[out.count - 1].endMs = far }
            }
            return out
        }

        // MARK: Edges

        private struct Turn {
            var startMs: Int64
            var endMs: Int64
        }

        /// The edges between two watches' claims moved to where neither is in the middle of a
        /// sentence.
        private func placedEdges(_ claims: [Claim]) -> [Claim] {
            guard claims.count > 1 else { return claims }
            var out = claims
            for index in out.indices.dropLast() {
                guard let before = out[index].watchId, let after = out[index + 1].watchId,
                    before != after, out[index].endMs == out[index + 1].startMs
                else { continue }
                let edge = placedEdge(
                    out[index].endMs, before: before, after: after,
                    within: out[index].startMs...out[index + 1].endMs)
                out[index].endMs = edge
                out[index + 1].startMs = edge
            }
            return out
        }

        /// Where the talk goes from one watch's recording to the other's: as near `edge` as
        /// possible, between two sentences, so that none is said twice and none is lost. A turn
        /// belongs to the recording its first instant is taken from, so an edge inside a sentence
        /// both heard, half a second apart, would keep both copies of it or neither.
        ///
        /// It can move only through time the watch it moves toward was listening to.
        private func placedEdge(
            _ edge: Int64, before: String, after: String, within claims: ClosedRange<Int64>
        ) -> Int64 {
            let earlier = heard[after]?.first { $0.lowerBound < edge && $0.upperBound >= edge }
            let later = heard[before]?.first { $0.lowerBound <= edge && $0.upperBound > edge }
            // The room each claim keeps, so that a move never swallows one.
            let low = max(
                earlier?.lowerBound ?? edge, edge - maxEdgeMoveMs,
                claims.lowerBound == -far ? -far : midpoint(claims.lowerBound, edge))
            let high = min(
                later?.upperBound ?? edge, edge + maxEdgeMoveMs,
                claims.upperBound == far ? far : midpoint(edge, claims.upperBound))
            guard high > low else { return edge }

            let reach = (low - maxEdgeMoveMs)..<(high + maxEdgeMoveMs)
            let mine = turns(of: before, in: reach)
            let theirs = turns(of: after, in: reach)
            guard !mine.isEmpty || !theirs.isEmpty else { return edge }

            // Every silence both share, and the edge as it stands.
            let speech = Spans.merged(
                (mine + theirs).filter { $0.endMs > $0.startMs }.map { $0.startMs..<$0.endMs })
            var candidates = [edge]
            for silence in Spans.subtract(speech, from: [low..<(high + 1)]) {
                let inset = min(edgeInsetMs, (silence.upperBound - silence.lowerBound) / 2)
                candidates.append(
                    min(max(edge, silence.lowerBound + inset), silence.upperBound - inset))
            }
            // And the start of each sentence, for talk with no silence in it.
            candidates += (mine + theirs).map(\.startMs).filter { $0 >= low && $0 <= high }

            func cost(_ at: Int64) -> Int64 {
                let kept = Spans.merged(
                    mine.filter { $0.startMs < at && $0.endMs > $0.startMs }
                        .map { $0.startMs..<$0.endMs })
                let next = Spans.merged(
                    theirs.filter { $0.startMs >= at && $0.endMs > $0.startMs }
                        .map { $0.startMs..<$0.endMs })
                let said = Spans.merged(kept + next)
                let lost = Spans.subtract(said, from: speech).reduce(Int64(0)) {
                    $0 + $1.upperBound - $1.lowerBound
                }
                let twice = kept.reduce(Int64(0)) {
                    $0 + Spans.length(of: next, within: $1)
                }
                // The nearer a sentence, the less a second's difference between the clocks takes.
                let nearest = speech.map {
                    $0.contains(at) ? 0 : min(abs($0.lowerBound - at), abs($0.upperBound - at))
                }.min() ?? edgeInsetMs
                return (lost + twice) * 1_000 + max(edgeInsetMs - nearest, 0) * 10
                    + abs(at - edge)
            }
            return candidates.min {
                let (a, b) = (cost($0), cost($1))
                return a == b ? $0 < $1 : a < b
            } ?? edge
        }

        private func midpoint(_ a: Int64, _ b: Int64) -> Int64 { a + (b - a) / 2 }

        /// What was said in one watch's settled recordings, on the wall clock.
        private func turns(of watch: String, in reach: Range<Int64>) -> [Turn] {
            var out: [Turn] = []
            for track in tracks
            where track.meta.watch == watch && track.startMs < reach.upperBound
                && track.endMs > reach.lowerBound
            {
                guard let item = evidence[track.meta.segmentId], item.isSettled else { continue }
                for span in item.speech {
                    let start = track.startMs + track.clock.wallOffset(ofMedia: span.startMs)
                    guard start < reach.upperBound else { continue }
                    let end = max(
                        track.startMs + track.clock.wallOffset(ofMedia: max(span.endMs - 1, 0)) + 1,
                        start)
                    if end > reach.lowerBound { out.append(Turn(startMs: start, endMs: end)) }
                }
            }
            return out
        }

        // MARK: Slices

        /// Nil when the recording contributes whole.
        private func slices(of track: Track, claims: [Claim]) -> [SourceSlice]? {
            let id = track.meta.segmentId
            let span = track.clock.mediaSpanMs
            var out: [SourceSlice] = []
            for claim in claims where claim.watchId == track.meta.watch {
                // An instant, for a recording with no length at all.
                let last = max(track.endMs, track.startMs + 1)
                guard claim.startMs < last, claim.endMs > track.startMs else { continue }
                let fromStart = claim.startMs <= track.startMs
                let toEnd = claim.endMs >= track.endMs
                let low = fromStart ? 0 : track.media(atWall: claim.startMs)
                let high = toEnd ? span : track.media(atWall: claim.endMs)
                // A slice with no audio in it is no slice, unless the recording never had any.
                guard high > low || span == 0 || (toEnd && claim.endMs == far && fromStart) else {
                    continue
                }
                out.append(
                    SourceSlice(
                        piece: ConversationMember(
                            segmentId: id, startMediaMs: fromStart ? nil : low,
                            endMediaMs: toEnd ? nil : high),
                        startWallMs: max(claim.startMs, track.startMs),
                        endWallMs: min(claim.endMs, track.endMs)))
            }
            if out.count == 1, out[0].piece.isWhole, out[0].startWallMs == track.startMs,
                out[0].endWallMs == track.endMs
            {
                return nil
            }
            return out
        }
    }

    /// How far from a sentence the edge would like to be.
    private static let edgeInsetMs: Int64 = 1_000
}

// MARK: - Decisions about positions inside recordings

extension SourceContributions {
    /// The standing decisions about where conversations start, moved to where their moments are on
    /// this timeline.
    ///
    /// A decision names an offset into one recording. Where another watch covers that offset, the
    /// moment is in the other watch's recording now, and what the person decided about it goes
    /// there. An offset beside the edge a recording's slice starts at is about that edge, which
    /// moves a little as the words around it become known. The segmenter's own cuts are only
    /// carried to an edge: one about covered talk is decided again from the copy that is heard.
    func placing(
        overrides: [String: BoundaryDecision], cutInputs: ConversationCutInputs,
        segments: [SegmentMeta]
    ) -> (overrides: [String: BoundaryDecision], cutInputs: ConversationCutInputs) {
        var overrides = overrides
        var out = cutInputs

        func beside(_ cut: ConversationCut) -> ConversationCut? {
            guard let slices = partial[cut.segmentId] else { return cut }
            for low in slices.compactMap(\.piece.startMediaMs)
            where abs(low - cut.mediaMs) <= SourceOverlap.maxEdgeMoveMs {
                return ConversationCut(segmentId: cut.segmentId, mediaMs: low)
            }
            return slices.contains { $0.piece.contains(mediaMs: cut.mediaMs) } ? cut : nil
        }
        func moved(_ cut: ConversationCut) -> ConversationCut? {
            if let here = beside(cut) { return here }
            guard cut.mediaMs < .max, let meta = segments.first(where: { $0.segmentId == cut.segmentId })
            else { return nil }
            let at =
                ConversationGrouper.segmentStartMs(meta)
                + SegmentMediaClock(meta).wallOffset(ofMedia: cut.mediaMs)
            for other in segments where other.watch != meta.watch {
                let start = ConversationGrouper.segmentStartMs(other)
                let holds =
                    partial[other.segmentId]?.contains { $0.startWallMs <= at && at < $0.endWallMs }
                    ?? (start <= at && at < ConversationGrouper.segmentEndMs(other))
                guard holds else { continue }
                return beside(
                    ConversationCut(
                        segmentId: other.segmentId,
                        mediaMs: SourceOverlap.media(
                            atWall: at, startMs: start, clock: SegmentMediaClock(other))))
            }
            return nil
        }

        for (segmentId, decision) in overrides
        where partial[segmentId] != nil && partial[segmentId]?.first?.piece.startMediaMs != nil
            || partial[segmentId]?.isEmpty == true
        {
            overrides[segmentId] = nil
            guard let cut = moved(ConversationCut(segmentId: segmentId, mediaMs: 0)) else { continue }
            if cut.mediaMs == 0 {
                overrides[cut.segmentId] = overrides[cut.segmentId] ?? decision
            } else if decision == .split {
                out.splits[cut.segmentId, default: []].insert(cut.mediaMs)
            } else {
                out.joins[cut.segmentId, default: []].insert(cut.mediaMs)
                out.joinPoints[cut.segmentId, default: []].insert(cut.mediaMs)
            }
        }
        for (segmentId, offsets) in cutInputs.committed where partial[segmentId] != nil {
            out.committed[segmentId] = nil
            for (mediaMs, reason) in offsets {
                if let cut = beside(ConversationCut(segmentId: segmentId, mediaMs: mediaMs)) {
                    out.committed[segmentId, default: [:]][cut.mediaMs] = reason
                }
            }
        }
        for table in [\ConversationCutInputs.splits, \.joins, \.joinPoints] {
            for (segmentId, offsets) in cutInputs[keyPath: table] where partial[segmentId] != nil {
                for mediaMs in offsets {
                    out[keyPath: table][segmentId]?.remove(mediaMs)
                }
                for mediaMs in offsets {
                    if let cut = moved(ConversationCut(segmentId: segmentId, mediaMs: mediaMs)) {
                        out[keyPath: table][cut.segmentId, default: []].insert(cut.mediaMs)
                    }
                }
            }
        }
        out.joinSpans = cutInputs.joinSpans.map { span in
            ConversationCutInputs.JoinSpan(
                from: moved(span.from) ?? span.from, to: span.to.map { moved($0) ?? $0 })
        }
        return (overrides, out)
    }
}

// MARK: - Holes the other watch filled

/// For a conversation whose pieces come from two watches: how much of a hole in one recording is
/// still a hole. A recording's gap records are about that recording; where the other watch was
/// listening the conversation is missing nothing, and anything that lists a conversation's holes
/// asks here before it says so. With one watch every hole is exactly itself.
public struct HoleFilling: Sendable {
    /// When each watch was listening, within its pieces. Empty for one watch.
    private var heard: [String: [Range<Int64>]] = [:]

    public init(_ pieces: [(meta: SegmentMeta, member: ConversationMember)]) {
        guard let first = pieces.first?.meta.watch,
            pieces.contains(where: { $0.meta.watch != first })
        else { return }
        for (watch, own) in Dictionary(grouping: pieces, by: \.meta.watch) {
            heard[watch] = Spans.merged(
                own.flatMap { meta, member in
                    let track = SourceOverlap.Track(meta)
                    let media = member.mediaRange(mediaSpanMs: track.clock.mediaSpanMs)
                    guard !media.isEmpty else { return [Range<Int64>]() }
                    let from = track.startMs + track.clock.wallOffset(ofMedia: media.lowerBound)
                    let to = track.startMs + track.clock.wallOffset(ofMedia: media.upperBound - 1) + 1
                    return track.heard.compactMap { span in
                        let lower = max(span.lowerBound, from)
                        let upper = min(span.upperBound, to)
                        return upper > lower ? lower..<upper : nil
                    }
                })
        }
    }

    /// The parts of a hole in `meta`'s recording, on the wall clock, that no other watch heard.
    public func unfilled(_ hole: Range<Int64>, in meta: SegmentMeta) -> [Range<Int64>] {
        guard !heard.isEmpty, !hole.isEmpty else { return [hole] }
        let elsewhere = Spans.merged(heard.filter { $0.key != meta.watch }.flatMap(\.value))
        return Spans.subtract(elsewhere, from: [hole])
    }
}

/// Sorted, separate, half-open stretches of the wall clock.
enum Spans {
    static func merged(_ spans: [Range<Int64>]) -> [Range<Int64>] {
        var out: [Range<Int64>] = []
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) where !span.isEmpty {
            if let last = out.last, span.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// `spans` without `holes`; both merged.
    static func subtract(_ holes: [Range<Int64>], from spans: [Range<Int64>]) -> [Range<Int64>] {
        guard !holes.isEmpty else { return spans }
        var out: [Range<Int64>] = []
        var index = 0
        for span in spans {
            var cursor = span.lowerBound
            while index < holes.count, holes[index].upperBound <= cursor { index += 1 }
            var hole = index
            while hole < holes.count, holes[hole].lowerBound < span.upperBound {
                if holes[hole].lowerBound > cursor { out.append(cursor..<holes[hole].lowerBound) }
                cursor = max(cursor, holes[hole].upperBound)
                hole += 1
            }
            if cursor < span.upperBound { out.append(cursor..<span.upperBound) }
        }
        return out
    }

    /// How much of `window` the spans cover.
    static func length(of spans: [Range<Int64>], within window: Range<Int64>) -> Int64 {
        spans.reduce(0) {
            $0 + max(min($1.upperBound, window.upperBound) - max($1.lowerBound, window.lowerBound), 0)
        }
    }
}

/// Remembers what each group of overlapping recordings came to, so that a library that has not
/// changed costs a hash. One per service; safe to share across tasks.
public final class SourceOverlapMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Int: [String: [SourceSlice]]] = [:]
    private var seen = Set<Int>()
    private var resolved = 0

    public init() {}

    func lookup(_ key: Int) -> [String: [SourceSlice]]? {
        lock.lock()
        defer { lock.unlock() }
        seen.insert(key)
        return entries[key]
    }

    func store(_ key: Int, _ value: [String: [SourceSlice]]) {
        lock.lock()
        defer { lock.unlock() }
        entries[key] = value
        seen.insert(key)
        resolved += 1
    }

    /// Ends a pass: a group nobody asked about in it has changed or gone.
    func sweep() {
        lock.lock()
        defer { lock.unlock() }
        if entries.count > seen.count { entries = entries.filter { seen.contains($0.key) } }
        seen.removeAll(keepingCapacity: true)
    }

    /// Groups actually worked out, for the test that pins "an unchanged library costs nothing".
    public var resolvedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }
}
