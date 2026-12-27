import AppDB
import CompanionRuntime
import Foundation
import SegmentStore
import Testing

// A conversation can be on screen from one watch before the other's recording of it arrives and
// takes its place. What the person wrote about it is about those minutes, and goes along.

@Suite("What was written about a conversation the other watch then covers")
struct TwoWatchRecordsTests {
    private let minute = TwoWatch.minute
    private func at(_ minutes: Double) -> Int64 { TwoWatchLibrary.at(minutes) }

    private struct Records {
        let notes: NotesStore
        let people: PeopleStore
        let tags: TagStore
        let followUps: FollowUpStore

        init(_ library: TwoWatchLibrary) {
            let db = library.fixture.database
            notes = NotesStore(db: db)
            people = PeopleStore(db: db)
            tags = TagStore(db: db)
            followUps = library.fixture.followUps
        }

        /// A note, a tag, a name, and a follow-up said at `atMs` of `segmentId`.
        func write(_ name: String, on id: String, segmentId: String, atMs: Int64) async throws {
            _ = try await notes.create(
                conversationId: id, templateId: "summary", title: "\(name) note", body: name)
            _ = try await tags.addTag(conversationId: id, name: name, source: "user")
            let person = try await people.createPerson(name: name)
            try await people.assign(conversationId: id, label: "1", personId: person.id)
            try await followUps.upsertExtracted(
                FollowUp(
                    id: "fu-\(name)", text: "ask \(name)", done: false, sourceConversationId: id,
                    sourceSegmentId: segmentId, createdAtMs: 0, quote: name, sourceStartMs: atMs,
                    sourceEndMs: atMs + 1_000))
        }

        func expect(_ name: String, on id: String) async throws {
            #expect(try await notes.list(conversationId: id).map(\.title) == ["\(name) note"])
            #expect(try await tags.tags(forConversation: id).map(\.name) == [name])
            #expect(try await people.assignments(forConversation: id).count == 1)
            let followUp = try await followUps.list(scope: .all).first { $0.id == "fu-\(name)" }
            #expect(followUp?.sourceConversationId == id)
        }
    }

    @Test("it follows to the recording that is shown, whole")
    func covered() async throws {
        let library = try await TwoWatchLibrary()
        let records = Records(library)
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(2), to: at(8)),
            saying: [("Dana calls the dentist", at(3))])
        #expect(try await library.regroup().map(\.id) == ["conv-b"])
        try await records.write("Dana", on: "conv-b", segmentId: "b", atMs: minute)

        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(10), arrivedAtMs: at(300)),
            saying: [("Dana calls the dentist", at(3))])
        #expect(try await library.regroup().map(\.id) == ["conv-a"])
        try await records.expect("Dana", on: "conv-a")
    }

    @Test("each goes to the conversation that has its own minutes")
    func partlyCovered() async throws {
        let library = try await TwoWatchLibrary()
        let records = Records(library)
        let words: [(text: String, atMs: Int64)] = [
            ("Dana calls the dentist", at(1)), ("Sam books the train", at(6)),
            ("Oliver reads the budget", at(12)),
        ]
        try await library.add(
            TwoWatch.recording("b", watch: "w2", from: at(0), to: at(15)), saying: words)
        for minutes in [Int64(5), 10] {
            try await ConversationCutStore(db: library.fixture.database).setOverride(
                at: ConversationCut(segmentId: "b", mediaMs: minutes * minute), decision: .split)
        }
        let first = try await library.regroup()
        try #require(first.count == 3)
        for (index, name) in ["Dana", "Sam", "Oliver"].enumerated() {
            try await records.write(
                name, on: first[index].id, segmentId: "b", atMs: words[index].atMs - at(0))
        }

        // The watch in use had the first eight minutes all along.
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(8), arrivedAtMs: at(300)),
            saying: Array(words.prefix(2)))
        let second = try await library.regroup()
        try #require(second.count == 3)
        #expect(second[0].memberSegmentIds == ["a"])
        #expect(second[1].memberSegmentIds == ["a", "b"])
        #expect(second[2].id == first[2].id)
        for (index, name) in ["Dana", "Sam", "Oliver"].enumerated() {
            try await records.expect(name, on: second[index].id)
        }
        // And stays: the next pass, and the next launch's, move nothing.
        await library.fixture.enrichment.invalidateGrouping()
        #expect(try await library.regroup() == second)
        try await records.expect("Sam", on: second[1].id)
    }
}
