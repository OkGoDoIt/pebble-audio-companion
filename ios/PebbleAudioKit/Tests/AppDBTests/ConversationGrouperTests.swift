import Foundation
import GRDB
import SegmentStore
import Testing
import WireProtocol

@testable import AppDB

@Suite struct ConversationGrouperTests {
    let t0 = testEpochMs

    func group(
        _ segments: [SegmentMeta], pauses: [PauseInterval] = [], open: String? = nil,
        previous: [GroupedConversation]? = nil
    ) -> [GroupedConversation] {
        ConversationGrouper.group(
            segments: segments, pauses: pauses, openSegmentIds: Set([open].compactMap { $0 }),
            fallbackTimeZoneID: "UTC", previous: previous)
    }

    @Test func sameStreamRotationChainsWhenSegmentsAbut() {
        // What the stream-id clause is actually for: a 15-min rotation hands straight over,
        // so the successor abuts its predecessor and stays in the same conversation.
        let a = makeSegment(
            id: "a", stream: 7, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 7, startTimeMs: t0, firstSample: minutesSamples(10),
            durationSamples: minutesSamples(5))
        let convos = group([a, b])
        #expect(convos.count == 1)
        #expect(convos[0].id == "conv-a")
        #expect(convos[0].memberSegmentIds == ["a", "b"])
        #expect(convos[0].startMs == t0)
        #expect(convos[0].endMs == t0 + minutesMs(15))
    }

    @Test func sameStreamDoesNotChainAcrossARealBreak() {
        // A Pebble stream id survives a long silent disconnect, so "same stream" cannot mean
        // "same conversation" on its own. Roger's library had 34 breaks of 5 min to 10.5 HOURS
        // glued back together by the unbounded clause, collapsing 438 segments into 17
        // conversations of up to 53 h. Past the 5-minute window it is a new conversation.
        let a = makeSegment(
            id: "a", stream: 7, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 7, startTimeMs: t0, firstSample: minutesSamples(18),
            durationSamples: minutesSamples(5))
        let convos = group([a, b])
        #expect(convos.map(\.memberSegmentIds) == [["a"], ["b"]])
        #expect(convos[0].endMs == t0 + minutesMs(10))
    }

    @Test func differentStreamsChainWithinFiveMinutes() {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(13),
            durationSamples: minutesSamples(4))
        let convos = group([a, b])
        #expect(convos.count == 1)
        #expect(convos[0].memberSegmentIds == ["a", "b"])
    }

    @Test func moreThanFiveMinutesOfNoAudioSplits() {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(16),
            durationSamples: minutesSamples(4))
        let convos = group([a, b])
        #expect(convos.map(\.id) == ["conv-a", "conv-b"])
        #expect(convos[0].endMs == t0 + minutesMs(10))
        #expect(convos[1].startMs == t0 + minutesMs(16))
    }

    @Test func userStopSplitsEvenWithinFiveMinutes() {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10),
            close: userStopClose)
        let b = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(11),
            durationSamples: minutesSamples(4))
        #expect(group([a, b]).map(\.id) == ["conv-a", "conv-b"])

        // A non-user stop reason (policy) does NOT force a split.
        let aPolicy = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10),
            close: CloseReasonMeta(
                kind: CloseReasonMeta.kindStopped,
                stopReasonRaw: Int(StopReason.policy.rawValue)))
        #expect(group([aPolicy, b]).count == 1)
    }

    @Test func pauseJournalEntryBetweenSegmentsSplitsEvenWithinFiveMinutes() {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let aEnd = t0 + minutesMs(10)
        let b = makeSegment(
            id: "b", stream: 2, startTimeMs: aEnd + minutesMs(2),
            durationSamples: minutesSamples(4))

        // Without the pause the pair chains …
        #expect(group([a, b]).count == 1)
        // … a pause interval in the between-segments window splits it.
        let pause = PauseInterval(startMs: aEnd + 10_000, endMs: aEnd + 40_000, source: "intent")
        #expect(group([a, b], pauses: [pause]).map(\.id) == ["conv-a", "conv-b"])
        // An OPEN pause (endMs nil) started between the segments splits too.
        let open = PauseInterval(startMs: aEnd + 10_000, endMs: nil, source: "statusCard")
        #expect(group([a, b], pauses: [open]).count == 2)
    }

    @Test func singleSegmentIsNeverSplit() {
        // One reattached segment spanning 30 min with internal loss, silence, and even a
        // pause interval inside its span: the rules apply between segments, never within one.
        let seg = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(30),
            gaps: [
                lossGap(atSample: minutesSamples(5), minutes: 10),
                silenceGap(atSample: minutesSamples(20), minutes: 3),
            ])
        let pauseInside = PauseInterval(
            startMs: t0 + minutesMs(10), endMs: t0 + minutesMs(12), source: "liveScreen")
        let convos = group([seg], pauses: [pauseInside])
        #expect(convos.count == 1)
        #expect(convos[0].memberSegmentIds == ["a"])
        #expect(convos[0].endMs == t0 + minutesMs(30))
    }

    @Test func liveWhileLastMemberIsTheOpenSegment() throws {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 1, startTimeMs: t0, firstSample: minutesSamples(11),
            durationSamples: minutesSamples(2), close: nil)
        #expect(group([a, b], open: "b")[0].isLive)
        #expect(!group([a, b], open: nil)[0].isLive)
        // Open segment in an OLDER conversation does not mark the newer one live.
        let c = makeSegment(
            id: "c", stream: 9, startTimeMs: t0 + minutesMs(30),
            durationSamples: minutesSamples(1))
        let convos = group([a, b, c], open: "b")
        #expect(convos.count == 2)
        #expect(convos[0].isLive && !convos[1].isLive)
    }

    @Test func timezoneComesFromFirstMemberWithDeviceFallback() {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(1),
            tz: "America/New_York")
        let b = makeSegment(
            id: "b", stream: 1, startTimeMs: t0, firstSample: minutesSamples(2),
            durationSamples: minutesSamples(1), tz: "Asia/Tokyo")
        #expect(group([a, b])[0].timeZoneID == "America/New_York")
        // First member without the field (pre-rebuild file) falls back.
        let legacy = makeSegment(
            id: "c", stream: 2, startTimeMs: t0 + minutesMs(60),
            durationSamples: minutesSamples(1))
        #expect(group([legacy])[0].timeZoneID == "UTC")
    }

    @Test func rebuildIsDeterministicAndIdempotent() async throws {
        let db = try AppDatabase.inMemory()
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(12),
            durationSamples: minutesSamples(4))
        let c = makeSegment(
            id: "c", stream: 3, startTimeMs: t0 + minutesMs(60),
            durationSamples: minutesSamples(5))

        let first = try await ConversationGrouper.rebuild(
            segments: [a, b, c], pauses: [], openSegmentIds: [],
            fallbackTimeZoneID: "UTC", db: db)
        let second = try await ConversationGrouper.rebuild(
            segments: [a, b, c], pauses: [], openSegmentIds: [],
            fallbackTimeZoneID: "UTC", db: db)
        #expect(first == second)
        #expect(first.map(\.id) == ["conv-a", "conv-c"])

        // What is stored is what was returned, less `isProvisional` — a property of the pass,
        // which is not persisted. Nothing is open here, so nothing is provisional anyway.
        let persisted = try await db.reader.read { try ConversationGrouper.fetchAll($0) }
        #expect(persisted == first.map(\.asStored))
        #expect(first.map(\.isProvisional) == [false, false])

        // With `c` still being recorded into, the conversation it ends is provisional — and
        // what is stored is still exactly the grouping without that flag.
        var open = c
        open.closeReason = nil
        let live = try await ConversationGrouper.rebuild(
            segments: [a, b, open], pauses: [], openSegmentIds: ["c"], fallbackTimeZoneID: "UTC",
            db: db)
        #expect(live.map(\.isProvisional) == [false, true])
        #expect(live.map(\.isLive) == [false, true])
        let stored = try await db.reader.read { try ConversationGrouper.fetchAll($0) }
        #expect(stored == live.map(\.asStored))
        #expect(stored.map(\.isProvisional) == [false, false])
        let memberCount = try await db.reader.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation_segments") ?? -1
        }
        #expect(memberCount == 3)
    }

    // The write that fired every observer in the app twelve times a minute. Pinned on the DB's
    // own change counter, not on the return value alone: `total_changes` is what GRDB's
    // observations react to, so "no rows changed" is the fact that actually matters.
    @Test func anUnchangedRebuildWritesNothing() async throws {
        let db = try AppDatabase.inMemory()
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(60),
            durationSamples: minutesSamples(4))
        func totalChanges() async throws -> Int {
            try await db.reader.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? -1 }
        }

        let first = try await ConversationGrouper.rebuildDetailed(
            segments: [a, b], pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC", db: db)
        #expect(first.changed)

        let before = try await db.writer.write { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? -1 }
        let second = try await ConversationGrouper.rebuildDetailed(
            segments: [a, b], pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC", db: db)
        let after = try await db.writer.write { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? -1 }
        #expect(!second.changed)
        #expect(after == before, "an identical rebuild must not touch a row")
        #expect(second.conversations == first.conversations)

        // A member's transcription state is part of what is stored, so it counts as a change.
        var bDone = b
        bDone.transcriptionState = .complete
        let third = try await ConversationGrouper.rebuildDetailed(
            segments: [a, bDone], pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC",
            db: db)
        #expect(third.changed)
        // And so does a segment becoming the open one.
        let fourth = try await ConversationGrouper.rebuildDetailed(
            segments: [a, bDone], pauses: [], openSegmentIds: ["b"], fallbackTimeZoneID: "UTC",
            db: db)
        #expect(fourth.changed)
        let fifth = try await ConversationGrouper.rebuildDetailed(
            segments: [a, bDone], pauses: [], openSegmentIds: ["b"], fallbackTimeZoneID: "UTC",
            db: db)
        #expect(!fifth.changed)
        #expect(!fifth.structureChanged)
    }

    // While the watch records, the live conversation's extent advances on every rebuild. That
    // is a write — the UI reads it — but it is not news to a title, a follow-up or a recap, and
    // it must not be what keeps the AI stages running twelve times a minute on a charger.
    @Test func aCreepingLiveExtentIsWrittenButIsNotAStructuralChange() async throws {
        let db = try AppDatabase.inMemory()
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        var live = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(60),
            durationSamples: minutesSamples(2))
        _ = try await ConversationGrouper.rebuildDetailed(
            segments: [a, live], pauses: [], openSegmentIds: ["b"], fallbackTimeZoneID: "UTC", db: db)

        // Thirty seconds of audio arrive: same members, same states, a longer live extent.
        live = makeSegment(
            id: "b", stream: 2, startTimeMs: t0 + minutesMs(60),
            durationSamples: minutesSamples(2) + 16_000 * 30)
        let grown = try await ConversationGrouper.rebuildDetailed(
            segments: [a, live], pauses: [], openSegmentIds: ["b"], fallbackTimeZoneID: "UTC", db: db)
        #expect(grown.changed, "the extent is persisted")
        #expect(!grown.structureChanged, "but nothing the AI stages read has moved")

        // The segment closing IS structural, and so is a new member arriving.
        let closed = try await ConversationGrouper.rebuildDetailed(
            segments: [a, live], pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC", db: db)
        #expect(closed.structureChanged)
    }

    // Rewriting both tables whole on every change put the app over iOS's 1 GB/day disk-write
    // limit: a creeping live extent must cost one row, and whatever is written must leave the
    // tables exactly as a from-scratch write of the same grouping would.
    @Test func aRebuildWritesOnlyTheConversationsThatChanged() async throws {
        let db = try AppDatabase.inMemory()
        let closed = (0..<3).map { i in
            makeSegment(
                id: "c\(i)", stream: UInt32(10 + i), startTimeMs: t0 + minutesMs(60 * Int64(i)),
                durationSamples: minutesSamples(10))
        }
        func live(minutes: UInt64) -> SegmentMeta {
            makeSegment(
                id: "live", stream: 2, startTimeMs: t0 + minutesMs(600),
                durationSamples: minutesSamples(minutes))
        }
        func totalChanges() async throws -> Int {
            try await db.writer.write { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? -1 }
        }
        func persisted(_ db: AppDatabase) async throws -> [[String?]] {
            try await db.reader.read { d in
                try Row.fetchAll(
                    d,
                    sql: """
                        SELECT c.id, c.startMs, c.endMs, c.state, s.segmentId, s.ordinal,
                            s.transcriptionState, s.startMediaMs, s.endMediaMs
                        FROM conversations c
                        LEFT JOIN conversation_segments s ON s.conversationId = c.id
                        ORDER BY c.id, s.ordinal
                        """
                ).map { row in (0..<row.count).map { i in row[i].map { "\($0)" } } }
            }
        }
        func rebuild(_ segments: [SegmentMeta], open: String?, in db: AppDatabase) async throws
            -> ConversationGrouper.RebuiltGrouping
        {
            try await ConversationGrouper.rebuildDetailed(
                segments: segments, pauses: [], openSegmentIds: Set([open].compactMap { $0 }), fallbackTimeZoneID: "UTC",
                db: db)
        }

        _ = try await rebuild(closed + [live(minutes: 2)], open: "live", in: db)
        let before = try await totalChanges()
        let grown = try await rebuild(closed + [live(minutes: 3)], open: "live", in: db)
        #expect(grown.changed)
        #expect(try await totalChanges() - before == 1, "one UPDATE, not the whole library")

        // A closed segment, a state change and a retention deletion together: the tables
        // match a fresh write of the same grouping.
        var done = closed
        done[1].transcriptionState = .complete
        let final = Array(done.dropFirst()) + [live(minutes: 3)]
        _ = try await rebuild(final, open: nil, in: db)
        let fresh = try AppDatabase.inMemory()
        _ = try await rebuild(final, open: nil, in: fresh)
        #expect(try await persisted(db) == persisted(fresh))
        #expect(try await persisted(db).allSatisfy { $0[4] != "c0" }, "c0's rows are gone")
    }

    @Test func previousGroupingKeepsIdStableWhenFirstMemberIsDeleted() {
        let a = makeSegment(
            id: "a", stream: 1, startTimeMs: t0, durationSamples: minutesSamples(10))
        let b = makeSegment(
            id: "b", stream: 1, startTimeMs: t0, firstSample: minutesSamples(11),
            durationSamples: minutesSamples(4))
        let before = group([a, b])
        #expect(before.map(\.id) == ["conv-a"])
        // Retention deletes "a"; with the previous grouping the id survives.
        let after = group([b], previous: before)
        #expect(after.map(\.id) == ["conv-a"])
        #expect(after[0].memberSegmentIds == ["b"])
        // Without it, the natural deterministic id applies.
        #expect(group([b]).map(\.id) == ["conv-b"])
    }
}
