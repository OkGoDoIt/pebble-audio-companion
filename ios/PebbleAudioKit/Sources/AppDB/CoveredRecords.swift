import Foundation
import GRDB
import SegmentStore

// What was written about a conversation, when the other watch's recording takes its place.
//
// `ConversationReconciler` moves records by position: the conversation that now holds a segment's
// offset takes what was about it. When another watch covers that offset, no conversation holds it
// any more, and the same instant is in the other recording. This finds it there. With one watch
// nothing is ever covered, and none of this looks at the database.

extension SourceContributions {
    /// Where a moment of a recording is on the timeline: where it is, when it is shown, and
    /// otherwise the same instant in the recording that is shown there. Nil when nothing is
    /// (deleted minutes, or a recording that is gone).
    func shown(_ cut: ConversationCut, segments: [SegmentMeta]) -> ConversationCut? {
        guard let slices = partial[cut.segmentId] else { return cut }
        if slices.contains(where: { $0.piece.contains(mediaMs: cut.mediaMs) }) { return cut }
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
            return ConversationCut(
                segmentId: other.segmentId,
                mediaMs: SourceOverlap.media(
                    atWall: at, startMs: start, clock: SegmentMediaClock(other)))
        }
        return nil
    }
}

extension ConversationReconciler {
    /// Hands what belonged to a conversation whose start is now covered to the conversation that
    /// has that instant. Runs BEFORE the ordinary reconciliation, which would find another piece
    /// of the same recording and give it to that one.
    @discardableResult
    public func supersedeCovered(
        previous: [GroupedConversation], contributions: SourceContributions, segments: [SegmentMeta]
    ) async throws -> Outcome {
        guard !contributions.partial.isEmpty else { return Outcome() }
        let starts = Dictionary(
            previous.compactMap { conversation in
                conversation.members.first.map {
                    (conversation.id, Departed(
                        id: conversation.id, segmentId: $0.segmentId, mediaMs: $0.startMediaMs ?? 0))
                }
            }, uniquingKeysWith: { first, _ in first })
        return try await db.writer.write { d in
            var outcome = Outcome()
            let gone = try String.fetchAll(
                d,
                sql: """
                    SELECT named FROM (
                        SELECT conversationId AS named FROM notes
                        UNION SELECT conversationId FROM conversation_tags
                        UNION SELECT conversationId FROM speaker_assignments
                        UNION SELECT conversationId FROM annotations)
                    WHERE named NOT IN (SELECT id FROM conversations) ORDER BY named
                    """)
            let departed = gone.compactMap { id -> Departed? in
                let start =
                    starts[id]
                    ?? Self.startPositions(ofConversationId: id).first {
                        contributions.partial[$0.segmentId] != nil
                    }
                guard let start else { return nil }
                let cut = ConversationCut(segmentId: start.segmentId, mediaMs: start.mediaMs)
                guard let shown = contributions.shown(cut, segments: segments), shown != cut
                else { return nil }
                return Departed(id: id, segmentId: shown.segmentId, mediaMs: shown.mediaMs)
            }
            try Self.supersede(d, departed, into: &outcome)
            return outcome
        }
    }

    /// Points follow-ups said in a covered stretch at the conversation that has those minutes. The
    /// source stays the recording they were heard in, which is still there to play. Runs AFTER the
    /// ordinary reconciliation, for the same reason.
    @discardableResult
    public func repointCovered(
        contributions: SourceContributions, segments: [SegmentMeta]
    ) async throws -> Outcome {
        guard !contributions.partial.isEmpty else { return Outcome() }
        return try await db.writer.write { d in
            var outcome = Outcome()
            func repoint(
                _ table: String, conversation: String, segment: String, start: String,
                where filter: String
            ) throws -> Int {
                var moved = 0
                for row in try Row.fetchAll(
                    d,
                    sql: """
                        SELECT id, \(conversation) AS conversationId, \(segment) AS segmentId,
                            \(start) AS startMs
                        FROM \(table) WHERE \(segment) IS NOT NULL \(filter)
                        """)
                {
                    let segmentId: String = row["segmentId"]
                    let startMs: Int64? = row["startMs"]
                    let named: String? = row["conversationId"]
                    guard contributions.partial[segmentId] != nil, let named, let startMs else {
                        continue
                    }
                    let cut = ConversationCut(segmentId: segmentId, mediaMs: max(startMs, 0))
                    guard let shown = contributions.shown(cut, segments: segments), shown != cut,
                        let owner = try ConversationQueries.conversationId(
                            d, ofSegment: shown.segmentId, atMediaMs: shown.mediaMs),
                        owner != named
                    else { continue }
                    try d.execute(
                        sql: "UPDATE \(table) SET \(conversation) = ? WHERE id = ?",
                        arguments: [owner, row["id"] as String])
                    moved += 1
                }
                return moved
            }
            outcome.followUpsRepointed = try repoint(
                "follow_ups", conversation: "sourceConversationId", segment: "sourceSegmentId",
                start: "sourceStartMs", where: "AND sourceConversationId IS NOT NULL")
            outcome.candidatesRepointed = try repoint(
                "follow_up_candidates", conversation: "conversationId", segment: "segmentId",
                start: "startMs", where: "AND state = 'pending'")
            return outcome
        }
    }
}
