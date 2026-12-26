import Foundation
import GRDB
import SegmentStore
import Testing

@testable import AppDB

@Suite("The journal of which watch was in use")
struct WatchUseJournalTests {
    private let start: Int64 = 1_781_082_000_000
    private let hour: Int64 = 3_600_000

    private func rowCount(_ db: AppDatabase) async throws -> Int {
        try await db.reader.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM watch_use_intervals") ?? -1
        }
    }

    @Test("an empty journal is the first watch, always in use")
    func empty() async throws {
        let journal = WatchUseJournal(db: try AppDatabase.inMemory())
        #expect(try await journal.current() == "w1")
        #expect(try await journal.timeline() == .firstWatchOnly)
        #expect(try await journal.intervals(overlappingMs: 0, .max).isEmpty)
    }

    @Test("using the watch already in use writes nothing, so one watch never fills the table")
    func sameWatchWritesNothing() async throws {
        let db = try AppDatabase.inMemory()
        let journal = WatchUseJournal(db: db)
        #expect(try await journal.begin("w1", reason: "launch", atMs: start) == false)
        #expect(try await rowCount(db) == 0)
        #expect(try await journal.begin("w2", reason: "put on", atMs: start) == true)
        #expect(try await journal.begin("w2", reason: "button", atMs: start + hour) == false)
        #expect(try await rowCount(db) == 1)
        #expect(try await journal.current() == "w2")
    }

    @Test("beginning one watch ends the other at the same instant")
    func handOver() async throws {
        let journal = WatchUseJournal(db: try AppDatabase.inMemory())
        try await journal.begin("w2", reason: "put on", atMs: start)
        try await journal.begin("w1", reason: "chosen", atMs: start + 2 * hour)
        let all = try await journal.all()
        #expect(all.map(\.watchId) == ["w2", "w1"])
        #expect(all.map(\.startMs) == [start, start + 2 * hour])
        #expect(all.map(\.endMs) == [start + 2 * hour, nil])
        #expect(all.map(\.reason) == ["put on", "chosen"])
        #expect(
            try await journal.intervals(overlappingMs: start, start + hour).map(\.watchId) == ["w2"])
        #expect(
            try await journal.intervals(overlappingMs: start + 2 * hour, start + 3 * hour)
                .map(\.watchId) == ["w1"])
    }

    @Test("a decision dated before the last one starts where that one did: history is not rewritten")
    func neverBeforeTheOpenRow() async throws {
        let journal = WatchUseJournal(db: try AppDatabase.inMemory())
        try await journal.begin("w2", reason: "put on", atMs: start)
        try await journal.begin("w1", reason: "clock went back", atMs: start - hour)
        let use = try await journal.timeline()
        #expect(use.watch(atMs: start - 1) == "w1")
        #expect(use.watch(atMs: start) == "w1")
        #expect(try await journal.all().allSatisfy { ($0.endMs ?? .max) >= $0.startMs })
    }

    @Test("a library from before two watches gains an empty table and nothing else")
    func migrates() async throws {
        let db = try AppDatabase.inMemory()
        let columns = try await db.reader.read {
            try $0.columns(in: "watch_use_intervals").map(\.name)
        }
        #expect(columns == ["id", "watchId", "startMs", "endMs", "reason"])
        #expect(try await rowCount(db) == 0)
    }

    @Test("only a change of watch wakes an observer")
    func observes() async throws {
        let journal = WatchUseJournal(db: try AppDatabase.inMemory())
        var seen: [String] = []
        for try await watch in journal.observeCurrent() {
            seen.append(watch)
            switch seen.count {
            case 1:
                try await journal.begin("w1", reason: "launch", atMs: start)
                try await journal.begin("w2", reason: "put on", atMs: start)
            case 2:
                try await journal.begin("w2", reason: "again", atMs: start + 1)
                try await journal.begin("w1", reason: "chosen", atMs: start + hour)
            default: break
            }
            if seen.count == 3 { break }
        }
        #expect(seen == ["w1", "w2", "w1"])
    }
}
