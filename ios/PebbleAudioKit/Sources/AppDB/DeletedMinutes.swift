import Foundation
import GRDB
import SegmentStore

/// Minutes of the day a person deleted, and the watch whose recording they were deleted from.
///
/// That recording is destroyed by the delete itself. This is about every OTHER watch: a copy of
/// the same minutes may be on disk already, may still be recording, or may arrive days later from
/// a watch that was out of reach. Whenever it comes, those minutes of it are shown nowhere
/// (`SourceOverlap`) and their audio is removed.
public struct DeletedMinutes: Equatable, Hashable, Sendable {
    public var id: Int64?
    public var watchId: String
    public var startMs: Int64
    public var endMs: Int64

    public init(id: Int64? = nil, watchId: String, startMs: Int64, endMs: Int64) {
        self.id = id
        self.watchId = watchId
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// Where they are kept. Written by a delete, before anything is destroyed; read by every grouping.
public struct DeletedMinutesStore: Sendable {
    public let db: AppDatabase
    public init(db: AppDatabase) { self.db = db }

    static func installSchema(_ db: Database) throws {
        try db.create(table: "deleted_minutes") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("watchId", .text).notNull()
            t.column("startMs", .integer).notNull()
            t.column("endMs", .integer).notNull()
        }
    }

    static func fetchAll(_ db: Database) throws -> [DeletedMinutes] {
        try Row.fetchAll(db, sql: "SELECT * FROM deleted_minutes ORDER BY startMs, id").map {
            DeletedMinutes(
                id: $0["id"], watchId: $0["watchId"], startMs: $0["startMs"], endMs: $0["endMs"])
        }
    }

    public func all() async throws -> [DeletedMinutes] {
        try await db.reader.read { try Self.fetchAll($0) }
    }

    /// Records minutes as deleted, joined to what they touch, so years of deletes are a few rows
    /// and clearing a library is one for each watch.
    public func add(_ minutes: [DeletedMinutes]) async throws {
        guard minutes.contains(where: { $0.endMs > $0.startMs }) else { return }
        try await db.writer.write { db in
            for row in minutes where row.endMs > row.startMs {
                let touching = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM deleted_minutes
                        WHERE watchId = ? AND startMs <= ? AND endMs >= ?
                        """,
                    arguments: [row.watchId, row.endMs, row.startMs])
                let start = touching.map { $0["startMs"] as Int64 }.min() ?? row.startMs
                let end = touching.map { $0["endMs"] as Int64 }.max() ?? row.endMs
                if touching.count == 1, start <= row.startMs, end >= row.endMs { continue }
                for old in touching {
                    try db.execute(
                        sql: "DELETE FROM deleted_minutes WHERE id = ?",
                        arguments: [old["id"] as Int64])
                }
                try db.execute(
                    sql: "INSERT INTO deleted_minutes (watchId, startMs, endMs) VALUES (?, ?, ?)",
                    arguments: [row.watchId, min(start, row.startMs), max(end, row.endMs)])
            }
        }
    }
}

// MARK: - From pieces to minutes, and from minutes to the other copies

extension DeletedMinutes {
    /// How far past a deleted conversation its minutes reach. Two watches' clocks put one word up
    /// to a few seconds apart, so a copy cut exactly where the original was would keep a syllable.
    static let marginMs: Int64 = 10_000

    /// The minutes a delete of `pieces` deletes: when each was said, the short holes between them
    /// included, and `marginMs` either side, never into what another conversation holds.
    public static func of(
        _ pieces: [ConversationMember], conversations: [GroupedConversation],
        segments: [String: SegmentMeta], contributions: SourceContributions
    ) -> [DeletedMinutes] {
        func placed(_ pieces: [ConversationMember]) -> [(watch: String, span: Range<Int64>)] {
            pieces.compactMap { piece in
                guard let meta = segments[piece.segmentId],
                    let span = wallSpan(of: piece, in: meta, contributions: contributions)
                else { return nil }
                return (meta.watch, span)
            }
        }
        var out = placed(pieces)
        guard let low = out.map(\.span.lowerBound).min(),
            let high = out.map(\.span.upperBound).max()
        else { return [] }
        for index in out.indices.dropLast() {
            let (end, next) = (out[index].span.upperBound, out[index + 1].span.lowerBound)
            if next > end, next - end < ConversationGrouper.chainWindowMs {
                out[index].span = out[index].span.lowerBound..<next
            }
        }
        // Found by when their recordings are: a conversation's own times are when it was talking,
        // and it holds the silence around that too.
        let gone = Set(pieces)
        let others = placed(
            conversations.flatMap(\.members).filter { piece in
                guard !gone.contains(piece), let meta = segments[piece.segmentId] else { return false }
                return ConversationGrouper.segmentStartMs(meta) <= high + marginMs
                    && ConversationGrouper.segmentEndMs(meta) >= low - marginMs
            }
        ).map(\.span)
        return out.map { item in
            var lower = item.span.lowerBound - marginMs
            var upper = item.span.upperBound + marginMs
            for other in others {
                if other.lowerBound < item.span.lowerBound {
                    lower = max(lower, min(other.upperBound, item.span.lowerBound))
                }
                if other.upperBound > item.span.upperBound {
                    upper = min(upper, max(other.lowerBound, item.span.upperBound))
                }
            }
            return DeletedMinutes(watchId: item.watch, startMs: lower, endMs: upper)
        }
    }

    /// When a piece's audio was recorded.
    private static func wallSpan(
        of piece: ConversationMember, in meta: SegmentMeta, contributions: SourceContributions
    ) -> Range<Int64>? {
        var item = RunMember(meta: meta)
        if let slices = contributions.slices(of: piece.segmentId) {
            guard
                let slice = slices.first(where: {
                    $0.piece.contains(mediaMs: piece.startMediaMs ?? 0)
                })
            else { return nil }
            item.slice = slice
        }
        let member = ConversationRunPlanner.members([item], evidence: [:])[0]
        let start = piece.startMediaMs.map { member.wallStart(ofPieceAt: $0) } ?? member.startWallMs
        let end = piece.endMediaMs.map { member.wallEnd(ofPieceTo: $0) } ?? member.heardEndWallMs
        return end > start ? start..<end : nil
    }

    /// What a delete takes out of one recording of another watch.
    public struct Removal: Equatable, Sendable {
        public var segmentId: String
        /// Stretches of its stored audio.
        public var ranges: [Range<Int64>]
        /// Nothing worth keeping would be left: the whole recording goes.
        public var isWhole: Bool
    }

    /// What has still to go from `recordings`, for `rows`: from every closed recording of another
    /// watch, the minutes themselves, and the margin around them as far as this recording is not
    /// what the timeline shows there. `alreadyRemoved` is what earlier deletes took from it, which
    /// makes asking again free once everything has gone.
    public static func removals(
        from recordings: [SegmentMeta], rows: [DeletedMinutes], contributions: SourceContributions,
        alreadyRemoved: (String) -> [Range<Int64>]
    ) -> [Removal] {
        guard !rows.isEmpty else { return [] }
        return recordings.compactMap { meta in
            guard !meta.isOpen, meta.frameCount > 0 else { return nil }
            let start = ConversationGrouper.segmentStartMs(meta)
            let end = ConversationGrouper.segmentEndMs(meta)
            let near = rows.filter {
                $0.watchId != meta.watch && $0.startMs < end && $0.endMs > start
            }
            guard !near.isEmpty else { return nil }
            let clock = SegmentMediaClock(meta)
            func media(_ from: Int64, _ to: Int64) -> Range<Int64> {
                let low = SourceOverlap.media(atWall: from, startMs: start, clock: clock)
                let high =
                    to >= end
                    ? clock.mediaSpanMs : SourceOverlap.media(atWall: to, startMs: start, clock: clock)
                return low..<max(high, low)
            }
            let shown = Spans.merged(
                contributions.pieces(of: meta.segmentId).map {
                    $0.mediaRange(mediaSpanMs: clock.mediaSpanMs)
                }.filter { !$0.isEmpty })
            let minutes = near.map { media($0.startMs, $0.endMs) }
            let margins = near.map { media($0.startMs - marginMs, $0.endMs + marginMs) }
            let going = Spans.merged(
                (minutes + Spans.subtract(shown, from: Spans.merged(margins.filter { !$0.isEmpty })))
                    .filter { !$0.isEmpty })
            guard !going.isEmpty else { return nil }
            let before = Spans.merged(alreadyRemoved(meta.segmentId).filter { !$0.isEmpty })
            let gone = Spans.merged(going + before)
            let left = clock.mediaSpanMs - Spans.length(of: gone, within: 0..<clock.mediaSpanMs)
            if left <= SourceOverlap.slackMs {
                return Removal(segmentId: meta.segmentId, ranges: going, isWhole: true)
            }
            guard !Spans.subtract(before, from: going).isEmpty else { return nil }
            return Removal(segmentId: meta.segmentId, ranges: going, isWhole: false)
        }
    }
}
