import Foundation
import GRDB
import SegmentStore
import Testing

@testable import AppDB

// Conversations over two watches' recordings.

@Suite("Conversations across two watches")
struct TwoWatchGroupingTests {
    private let t0 = TwoWatch.morning
    private let minute = TwoWatch.minute
    private let hour = TwoWatch.hour

    private func at(_ minutes: Double) -> Int64 { t0 + Int64(minutes * 60_000) }

    private func use(_ rows: (String, Int64)...) -> WatchUseTimeline {
        WatchUseTimeline(
            rows.enumerated().map {
                WatchUseInterval(
                    id: Int64($0.offset + 1), watchId: $0.element.0, startMs: $0.element.1,
                    reason: "test")
            })
    }

    /// Steady talk about one thing from `from` to `to`: an eight-second turn every ten seconds of
    /// the wall clock, so both watches hear the same turns wherever they both record.
    private func talk(_ meta: SegmentMeta, _ from: Double, _ to: Double, skewMs: Int64 = 0)
        -> SegmentSpeechEvidence
    {
        let clock = SegmentMediaClock(meta)
        var speech: [SpeechSpan] = []
        var start = at(from)
        while start < at(to) {
            let inside = start + skewMs - meta.startWallMs
            if inside >= 0, inside + 8_000 <= clock.wallSpanMs,
                clock.wall(fromMedia: clock.media(fromWall: inside)) == inside
            {
                let media = clock.media(fromWall: inside)
                speech.append(SpeechSpan(startMs: media, endMs: media + 8_000, wordCount: 20))
            }
            start += 10_000
        }
        return SegmentSpeechEvidence(segmentId: meta.segmentId, isSettled: true, speech: speech)
    }

    private func group(
        _ segments: [SegmentMeta], _ use: WatchUseTimeline, open: Set<String> = [],
        evidence: [SegmentSpeechEvidence] = [], previous: [GroupedConversation]? = nil,
        overrides: [String: BoundaryDecision] = [:], cutInputs: ConversationCutInputs = .none,
        nowMs: Int64 = .max
    ) -> [GroupedConversation] {
        let map = Dictionary(uniqueKeysWithValues: evidence.map { ($0.segmentId, $0) })
        return ConversationGrouper.groupDetailed(
            segments: segments, pauses: [], openSegmentIds: open, fallbackTimeZoneID: "UTC",
            previous: previous, evidence: map, overrides: overrides, cutInputs: cutInputs,
            nowMs: nowMs,
            contributions: SourceOverlap.contributions(
                segments: segments, use: use, openSegmentIds: open, evidence: map)
        ).conversations
    }

    /// Wall starts of every turn the conversations hold, in the order they are read.
    private func turnStarts(
        _ conversations: [GroupedConversation], _ segments: [SegmentMeta],
        _ evidence: [SegmentSpeechEvidence]
    ) -> [Int64] {
        conversations.flatMap(\.members).flatMap { piece -> [Int64] in
            let meta = segments.first { $0.segmentId == piece.segmentId }!
            let clock = SegmentMediaClock(meta)
            return evidence.first { $0.segmentId == piece.segmentId }!.speech
                .filter { piece.contains(mediaMs: $0.startMs) }
                .map { meta.startWallMs + clock.wallOffset(ofMedia: $0.startMs) }
        }
    }

    @Test("a swap in the middle of a conversation: one conversation, nothing said twice or lost")
    func swap() {
        for skew in [Int64(0), 700, -700] {
            let a = TwoWatch.recording(
                "a", watch: nil, from: at(0), to: at(10.4), close: .handedOver)
            let b = TwoWatch.recording("b", watch: "w2", from: at(9.3), to: at(20))
            let evidence = [talk(a, 0, 20), talk(b, 0, 20, skewMs: skew)]
            let result = group([a, b], use(("w2", at(10.05))), evidence: evidence)
            #expect(result.count == 1, "skew \(skew)")
            #expect(result.first?.memberSegmentIds == ["a", "b"])
            #expect(result.first?.id == "conv-a")
            let starts = turnStarts(result, [a, b], evidence)
            #expect(starts.count == 120, "skew \(skew): \(starts.count) of 120 turns")
            #expect(starts == starts.sorted())
            #expect(result.first.map { $0.endMs > at(19.5) } == true)
        }
    }

    @Test("the other watch's words sit in the hole of the one being worn")
    func fillsTheHole() {
        let worn = TwoWatch.recording(
            "worn", watch: nil, from: at(0), to: at(30), holes: [.lost(at(10), at(20))])
        let other = TwoWatch.recording("other", watch: "w2", from: at(0), to: at(30))
        let evidence = [talk(worn, 0, 30), talk(other, 0, 30)]
        let result = group([worn, other], .firstWatchOnly, evidence: evidence)
        #expect(result.count == 1)
        #expect(result.first?.memberSegmentIds == ["worn", "other", "worn"])
        #expect(turnStarts(result, [worn, other], evidence).count == 180)
        #expect(
            turnStarts(result, [worn, other], evidence)
                == (0..<180).map { t0 + Int64($0) * 10_000 })
    }

    @Test("an hour both recorded is one conversation, made of one recording of it")
    func doubleRecording() {
        let worn = TwoWatch.recording("worn", watch: "w2", from: at(0), to: at(60))
        let dresser = TwoWatch.recording("dresser", watch: nil, from: at(0), to: at(60))
        let result = group([worn, dresser], use(("w2", at(-1))), evidence: [talk(worn, 0, 60)])
        #expect(Set(result.flatMap(\.memberSegmentIds)) == ["worn"])
    }

    @Test("three-day-old audio lands on its own day, in order, and today's stays as it was")
    func oldAudio() {
        let day = 24 * hour
        // The second watch, in use for the last three days.
        let worn = (0..<4).map { index in
            TwoWatch.recording(
                "worn-\(index)", watch: "w2", from: t0 + Int64(index) * day,
                to: t0 + Int64(index) * day + 15 * minute)
        }
        let before = group(worn, use(("w2", t0 - hour)), evidence: worn.map { talk($0, 0, 6_000) })
        // The first comes back today with half an hour from two hours after the swap.
        let old = TwoWatch.recording(
            "old", watch: nil, from: t0 + 2 * hour, to: t0 + 2 * hour + 30 * minute,
            arrivedAtMs: t0 + 3 * day + hour)
        #expect(old.startWallMs == t0 + 2 * hour)
        let segments = worn + [old]
        let after = group(
            segments, use(("w2", t0 - hour)), evidence: segments.map { talk($0, 0, 6_000) })
        #expect(after.map(\.id).contains("conv-old"))
        #expect(after.map(\.startMs) == after.map(\.startMs).sorted())
        #expect(after.firstIndex { $0.id == "conv-old" } == 1)
        #expect(after.filter { $0.id != "conv-old" } == before)
    }

    @Test("five hours in the drawer make no conversation, no quiet and no break of their own")
    func hoursNotInUse() {
        // One stream with the drawer's hours marked in it, as after a reconnect the store could
        // not close a recording for.
        let first = TwoWatch.recording(
            "first", watch: nil, from: at(0), to: at(330),
            holes: [.otherWatch(at(15), at(315))])
        let second = TwoWatch.recording("second", watch: "w2", from: at(14.5), to: at(315.5))
        let evidence = [talk(first, 0, 330), talk(second, 0, 330)]
        let result = group(
            [first, second], use(("w2", at(15)), ("w1", at(315))), evidence: evidence)
        #expect(!result.contains { $0.startReason == .interrupted })
        let starts = turnStarts(result, [first, second], evidence)
        #expect(starts == (0..<1_980).map { t0 + Int64($0) * 10_000 })
    }

    @Test("with both recording, the live conversation is the watch in use's")
    func live() {
        let worn = TwoWatch.recording(
            "worn", watch: "w2", from: at(0), to: at(5), open: true, state: .pending)
        let other = TwoWatch.recording(
            "other", watch: nil, from: at(-10), to: at(5.2), open: true, state: .pending)
        let result = group(
            [worn, other], use(("w2", at(0.5))), open: ["worn", "other"], nowMs: at(5.2))
        #expect(result.count == 1)
        #expect(result.first?.memberSegmentIds == ["other", "worn"])
        #expect(result.first?.isLive == true)
        #expect(result.first?.isProvisional == true)
        #expect(result.first?.members.first?.endMediaMs != nil)
        #expect(result.first?.members.last?.endMediaMs == nil)
    }

    @Test("old audio still arriving is not finished, whatever is live now")
    func oldAudioStillArriving() {
        let worn = TwoWatch.recording(
            "worn", watch: "w2", from: at(0), to: at(5), open: true, state: .pending)
        let old = TwoWatch.recording(
            "old", watch: nil, from: at(-600), to: at(-590), arrivedAtMs: at(4), open: true,
            state: .pending)
        let result = group(
            [worn, old], use(("w2", at(-700))), open: ["worn", "old"], nowMs: at(5))
        #expect(result.map(\.id) == ["conv-old", "conv-worn"])
        #expect(result.map(\.isLive) == [true, true])
        #expect(result.map(\.isProvisional) == [true, true])
    }

    @Test("a conversation keeps its id while the edge it starts at settles")
    func stableId() {
        // Nothing before the hand-over: the conversation starts with b's first kept moment.
        let a = TwoWatch.recording("a", watch: nil, from: at(-60), to: at(0.2), close: .handedOver)
        let b = TwoWatch.recording("b", watch: "w2", from: at(-2), to: at(20))
        let inUse = use(("w2", at(0)))
        let quietA = SegmentSpeechEvidence(segmentId: "a", isSettled: true, speech: [])
        let first = group(
            [a, b], inUse, evidence: [quietA], overrides: [:],
            cutInputs: ConversationCutInputs(splits: ["b": [2 * minute]]))
        let mine = first.first { $0.memberSegmentIds == ["b"] }
        #expect(mine?.id == "conv-b-m\(2 * minute)")
        // b is transcribed, and a sentence of its own moves the edge back a few seconds.
        let speech = SegmentSpeechEvidence(
            segmentId: "b", isSettled: true,
            speech: [
                SpeechSpan(startMs: 2 * minute - 4_000, endMs: 2 * minute + 4_000, wordCount: 20),
                SpeechSpan(startMs: 3 * minute, endMs: 10 * minute, wordCount: 900),
            ])
        let second = group(
            [a, b], inUse, evidence: [quietA, speech], previous: first,
            cutInputs: ConversationCutInputs(splits: ["b": [2 * minute]]))
        let kept = second.first { $0.memberSegmentIds == ["b"] }
        #expect(kept?.id == mine?.id)
        #expect((kept?.members.first?.startMediaMs ?? 0) < 2 * minute - 4_000)
    }

    @Test("the person can split a conversation at a hand-over, and put it back")
    func splitAndJoin() {
        let a = TwoWatch.recording("a", watch: nil, from: at(0), to: at(10), close: .handedOver)
        let b = TwoWatch.recording("b", watch: "w2", from: at(9), to: at(20))
        let inUse = use(("w2", at(9.5)))
        let start = minute / 2
        let split = group(
            [a, b], inUse, cutInputs: ConversationCutInputs(splits: ["b": [start]]))
        #expect(split.map(\.memberSegmentIds) == [["a"], ["b"]])
        #expect(split.last?.startReason == .manual)
        // A break the rules make (six minutes with nothing recorded), joined by the person.
        let late = TwoWatch.recording("late", watch: "w2", from: at(16), to: at(30))
        let apart = group([a, late], inUse)
        #expect(apart.count == 2)
        #expect(group([a, late], inUse, overrides: ["late": .join]).count == 1)
    }

    @Test("a Stop on the watch not in use ends nothing")
    func stopOfTheOther() {
        let worn1 = TwoWatch.recording("worn1", watch: "w2", from: at(0), to: at(15), stream: 5)
        let worn2 = TwoWatch.recording("worn2", watch: "w2", from: at(15), to: at(30), stream: 5)
        let other = TwoWatch.recording(
            "other", watch: nil, from: at(2), to: at(14),
            close: CloseReasonMeta(kind: CloseReasonMeta.kindStopped, stopReasonRaw: 1))
        let result = group([worn1, other, worn2], use(("w2", at(-1))))
        #expect(result.map(\.memberSegmentIds) == [["worn1", "worn2"]])
    }

    // MARK: - Through the database

    @Test("a join made where a recording's covered opening ends survives every rebuild")
    func joinAtATrimmedStart() async throws {
        let db = try AppDatabase.inMemory()
        // The watch in use is stopped by hand; the other carries on from two minutes in.
        let a = TwoWatch.recording(
            "a", watch: nil, from: at(0), to: at(10),
            close: CloseReasonMeta(kind: CloseReasonMeta.kindStopped, stopReasonRaw: 1))
        let b = TwoWatch.recording("b", watch: "w2", from: at(8), to: at(30))
        func rebuild() async throws -> [GroupedConversation] {
            try await ConversationGrouper.rebuildDetailed(
                segments: [a, b], pauses: [], openSegmentId: nil, fallbackTimeZoneID: "UTC",
                nowMs: at(600), db: db
            ).conversations
        }
        let apart = try await rebuild()
        #expect(apart.map(\.memberSegmentIds) == [["a"], ["b"]])
        let later = try #require(apart.last)
        #expect(later.id == "conv-b-m\(2 * minute)")
        try await ConversationCutStore(db: db).joinWithPrevious(conversationId: later.id)
        #expect(try await rebuild().map(\.memberSegmentIds) == [["a", "b"]])
        #expect(try await rebuild().count == 1)
    }

    @Test("the rebuild reads the journal itself, and an unchanged library writes nothing")
    func rebuild() async throws {
        let db = try AppDatabase.inMemory()
        try await WatchUseJournal(db: db).begin("w2", reason: "put on", atMs: at(10.05))
        let a = TwoWatch.recording("a", watch: nil, from: at(0), to: at(10.4), close: .handedOver)
        let b = TwoWatch.recording("b", watch: "w2", from: at(9.3), to: at(20))
        let evidence = Dictionary(
            uniqueKeysWithValues: [talk(a, 0, 20), talk(b, 0, 20)].map { ($0.segmentId, $0) })
        let first = try await ConversationGrouper.rebuildDetailed(
            segments: [a, b], pauses: [], openSegmentId: nil, fallbackTimeZoneID: "UTC",
            evidence: evidence, nowMs: at(60), db: db)
        #expect(first.conversations.map(\.memberSegmentIds) == [["a", "b"]])
        #expect(first.changed)
        let second = try await ConversationGrouper.rebuildDetailed(
            segments: [a, b], pauses: [], openSegmentId: nil, fallbackTimeZoneID: "UTC",
            evidence: evidence, nowMs: at(60), db: db)
        #expect(!second.changed)
        #expect(second.conversations == first.conversations)
        #expect(second.contributions == first.contributions)
    }
}
