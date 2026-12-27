import AppDB
import AudioCodec
import CompanionRuntime
import Foundation
import SegmentStore
import Testing
import Transcription
import WireProtocol

// Deleting a conversation is a promise about the minutes, not about one file. Where two watches
// recorded them, both copies go: the one on screen, the one behind it, and one that arrives from
// the other watch next Tuesday.

@Suite("Deleting minutes two watches recorded")
struct TwoWatchDeleteTests {
    private let minute = TwoWatch.minute
    private let second = TwoWatch.second
    private func at(_ minutes: Double) -> Int64 { TwoWatchLibrary.at(minutes) }

    private func split(_ library: TwoWatchLibrary, _ segmentId: String, atMedia ms: Int64) async throws {
        try await ConversationCutStore(db: library.fixture.database).setOverride(
            at: ConversationCut(segmentId: segmentId, mediaMs: ms), decision: .split)
    }

    @Test("the other watch's copy goes with the conversation")
    func theCopyBehindIt() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(3)),
            saying: [("Dana calls the dentist", at(1))])
        // The same three minutes, heard by both and transcribed before the first watch's arrived.
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(0.01), to: at(3.01)),
            saying: [("Dana calls the dentist", at(1))])
        let shown = try await library.regroup()
        #expect(shown.map(\.memberSegmentIds) == [["a"]])

        let deleted = await library.fixture.cascade.deleteConversation(try #require(shown.first).id)

        #expect(Set(deleted) == ["a", "b"])
        #expect(await library.onDisk().isEmpty)
        #expect(library.fixture.transcriptStore.load("b") == nil)
        #expect(try library.fixture.queue.all().isEmpty)
        #expect(try await library.regroup().isEmpty)
    }

    @Test("a copy that also holds a neighbor's minutes loses only the deleted ones")
    func theCopyOfASharedRecording() async throws {
        let library = try await TwoWatchLibrary()
        let words: [(text: String, atMs: Int64)] = [
            ("Sam books the train", at(1)), ("Oliver reads the budget", at(4)),
        ]
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(6)), saying: words)
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(0), to: at(6)), saying: words)
        try await split(library, "a", atMedia: 3 * minute)
        let shown = try await library.regroup()
        try #require(shown.count == 2)
        let before = await library.store.readFrames("a").prefix(Int(3 * minute / 20))

        await library.fixture.cascade.deleteConversation(shown[1].id)

        // The neighbor on screen: untouched, to the byte.
        #expect(await library.store.readFrames("a").prefix(before.count) == before)
        #expect(try await library.regroup().first?.id == shown[0].id)
        // The deleted minutes: silent in both, and in neither transcript.
        for id in ["a", "b"] {
            #expect(try await library.hasSound(id, at: at(1)))
            #expect(try await library.hasSound(id, at: at(2.8)))
            for minutes in [3.0, 3.01, 4, 5.99] {
                #expect(try await library.hasSound(id, at: at(minutes)) == false)
            }
        }
        #expect(await library.wordsOnDisk().contains("train"))
        #expect(await library.wordsOnDisk().contains("budget") == false)
        // And a transcript that was already being made of the copy brings none of it back.
        let copy = try #require(await library.store.readMeta("b"))
        try library.transcribe(copy, saying: words)
        #expect(await library.wordsOnDisk().contains("budget") == false)
    }

    @Test("a copy that arrives after the delete is never shown, never transcribed, and removed")
    func aCopyThatArrivesLater() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(3)),
            saying: [("Dana calls the dentist", at(1))])
        await library.fixture.cascade.deleteConversation(
            try #require(try await library.regroup().first).id)
        #expect(await library.onDisk().isEmpty)

        // Three days on, the second watch comes back with the same minutes, a second off.
        await library.fixture.clock.advance(by: 72 * TwoWatch.hour)
        try await library.add(
            TwoWatch.recording(
                "b", watch: "w2", from: at(0) - second, to: at(3) + second,
                arrivedAtMs: library.fixture.clock.nowMs))
        #expect(try await library.regroup().isEmpty)
        try await library.enqueuePass()
        #expect(try library.fixture.queue.all().isEmpty)
        #expect(await library.onDisk().isEmpty)
        #expect(try await library.regroup().isEmpty)
    }

    @Test("a late copy with more in it keeps the rest, in order, without the deleted minutes")
    func aLateCopyWithMoreInIt() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(20), to: at(23)),
            saying: [("Dana calls the dentist", at(21))])
        await library.fixture.cascade.deleteConversation(
            try #require(try await library.regroup().first).id)

        let late = TwoWatch.recording(
            "b", watch: "w2", from: at(10), to: at(30), arrivedAtMs: at(590))
        try await library.add(late)
        let shown = try await library.regroup()
        // The three minutes are a hole in the middle, too short to end the talk around it.
        #expect(shown.map(\.memberSegmentIds) == [["b", "b"]])
        for media in [10 * minute, 11 * minute, 13 * minute - 20] {
            #expect(!shown.flatMap(\.members).contains { $0.contains(mediaMs: media) })
        }

        try await library.enqueuePass()
        #expect(try library.queued() == ["b"])
        for minutes in [20.0, 21, 22.99] {
            #expect(try await library.hasSound("b", at: at(minutes)) == false)
        }
        for minutes in [10.5, 19.5, 23.5, 29.5] {
            #expect(try await library.hasSound("b", at: at(minutes)))
        }
        try library.transcribe(
            late,
            saying: [
                ("Sam books the train", at(12)), ("Dana calls the dentist", at(21)),
                ("Oliver reads the budget", at(25)),
            ])
        #expect(await library.wordsOnDisk() == "Sam books the train Oliver reads the budget")

        // Settled: another pass finds nothing to do.
        let frames = await library.store.readFrames("b")
        let modified = try modificationDate(library, "b")
        try await library.enqueuePass()
        #expect(await library.store.readFrames("b") == frames)
        #expect(try modificationDate(library, "b") == modified)
    }

    private func modificationDate(_ library: TwoWatchLibrary, _ id: String) throws -> Date? {
        let url = library.store.rootURL.appendingPathComponent("segments/\(id)\(SegmentStore.logSuffix)")
        return try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    @Test("a conversation that moved from one watch to the other leaves nothing in either")
    func aConversationOfBothWatches() async throws {
        let library = try await TwoWatchLibrary()
        try await library.journal.begin("w2", reason: "put on", atMs: at(5))
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(5.2), close: .handedOver),
            saying: [("Dana starts a story", at(2)), ("and puts on the other watch", at(4.5))])
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(4), to: at(9)),
            saying: [("and puts on the other watch", at(4.5)), ("then ends the story", at(7))])
        let shown = try await library.regroup()
        #expect(shown.map(\.memberSegmentIds) == [["a", "b"]])

        let deleted = await library.fixture.cascade.deleteConversation(try #require(shown.first).id)
        #expect(Set(deleted) == ["a", "b"])
        #expect(await library.onDisk().isEmpty)
        #expect(try await library.regroup().isEmpty)
    }

    @Test("what only the other watch heard next door is left alone")
    func theNeighborTheOtherWatchHeard() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(3)),
            saying: [("Dana calls the dentist", at(1))])
        // The second watch heard those three minutes and ten more that the first one missed.
        let words: [(text: String, atMs: Int64)] = [
            ("Dana calls the dentist", at(1)), ("Sam books the train", at(3.1)),
            ("Oliver reads the budget", at(11)),
        ]
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(0), to: at(13)), saying: words)
        var shown = try await library.regroup()
        if shown.count == 1 {
            let member = try #require(shown[0].members.last)
            #expect(member.segmentId == "b")
            try await split(library, "b", atMedia: try #require(member.startMediaMs))
            shown = try await library.regroup()
        }
        try #require(shown.map(\.memberSegmentIds) == [["a"], ["b"]])

        await library.fixture.cascade.deleteConversation(shown[0].id)

        #expect(await library.onDisk() == ["b"])
        for minutes in [0.0, 1, 2.9] {
            #expect(try await library.hasSound("b", at: at(minutes)) == false)
        }
        let start = try #require(shown[1].members.first?.startMediaMs) + at(0)
        #expect(try await library.hasSound("b", at: start + 100))
        #expect(try await library.hasSound("b", at: at(3.1)))
        #expect(await library.wordsOnDisk() == "Sam books the train Oliver reads the budget")
        #expect(try await library.regroup().map(\.id) == [shown[1].id])
    }

    @Test("a delete interrupted before it reached the copy is finished by the next pass")
    func anInterruptedDelete() async throws {
        let library = try await TwoWatchLibrary()
        // The minutes were noted, the first watch's recording destroyed, and the app killed.
        try await DeletedMinutesStore(db: library.fixture.database).add([
            DeletedMinutes(watchId: SegmentMeta.firstWatchId, startMs: at(0), endMs: at(3))
        ])
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(0), to: at(3)),
            saying: [("Dana calls the dentist", at(1))])
        #expect(try await library.regroup().isEmpty)
        try await library.enqueuePass()
        #expect(await library.onDisk().isEmpty)
        #expect(library.fixture.transcriptStore.load("b") == nil)
    }

    @Test("deleting one recording by hand, or all of them, is a delete of its minutes too")
    func deletingRecordings() async throws {
        for reason in [DeleteReason.user, .wipe] {
            let library = try await TwoWatchLibrary()
            try await library.add(
                TwoWatch.recording("a", watch: nil, from: at(0), to: at(3)),
                saying: [("Dana calls the dentist", at(1))])
            try await library.add(TwoWatch.recording("b", watch: "w2", from: at(0), to: at(3)))
            _ = try await library.regroup()
            #expect(await library.fixture.cascade.deleteSegment("a", reason: reason))
            #expect(await library.onDisk().isEmpty)
            try await library.add(TwoWatch.recording("c", watch: "w2", from: at(0), to: at(3)))
            #expect(try await library.regroup().isEmpty)
        }
    }

    @Test("a recording that aged out was not deleted by anyone: the other copy stays")
    func retentionIsNotADelete() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(3)),
            saying: [("Dana calls the dentist", at(1))])
        try await library.add(TwoWatch.recording("b", watch: "w2", from: at(0), to: at(3)))
        _ = try await library.regroup()
        #expect(await library.fixture.cascade.deleteSegment("a", reason: .expired))
        #expect(await library.onDisk() == ["b"])
        #expect(try await library.hasSound("b", at: at(1)))
        #expect(try await library.regroup().map(\.memberSegmentIds) == [["b"]])
    }

    @Test("one watch's own recordings are never touched by what was deleted from it")
    func oneWatch() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(3)),
            saying: [("Dana calls the dentist", at(1))])
        await library.fixture.cascade.deleteConversation(
            try #require(try await library.regroup().first).id)
        try await library.add(TwoWatch.recording("c", watch: nil, from: at(1), to: at(4)))
        #expect(try await library.regroup().map(\.memberSegmentIds) == [["c"]])
        try await library.enqueuePass()
        #expect(try library.queued() == ["c"])
        #expect(try await library.hasSound("c", at: at(1.5)))
    }
}
