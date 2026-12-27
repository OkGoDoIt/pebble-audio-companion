import Foundation
import GRDB
import SegmentStore

/// Which watch was in use, and from when.
///
/// The app is connected to every watch it knows and records from one. That choice is what decides,
/// for minutes two watches both recorded, whose recording is shown (`SourceOverlap`), and for a
/// watch's silence, whether anything was missed (`WatchUseTimeline.labelled`).
///
/// An empty journal means the first watch (`SegmentMeta.firstWatchId`) was always in use, which is
/// every library from before there were two. Choosing the watch already in use writes nothing, so
/// such a library never gains a row.
public struct WatchUseJournal: Sendable {
    public let db: AppDatabase
    public init(db: AppDatabase) { self.db = db }

    static func installSchema(_ db: Database) throws {
        try db.create(table: "watch_use_intervals") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("watchId", .text).notNull()
            t.column("startMs", .integer).notNull()
            t.column("endMs", .integer)
            t.column("reason", .text).notNull()
        }
        try db.create(
            index: "watch_use_intervals_start", on: "watch_use_intervals", columns: ["startMs"])
    }

    static func interval(from row: Row) -> WatchUseInterval {
        WatchUseInterval(
            id: row["id"], watchId: row["watchId"], startMs: row["startMs"], endMs: row["endMs"],
            reason: row["reason"])
    }

    private static func open(_ db: Database) throws -> WatchUseInterval? {
        try Row.fetchOne(
            db, sql: "SELECT * FROM watch_use_intervals WHERE endMs IS NULL ORDER BY id DESC"
        ).map(interval(from:))
    }

    private static func current(_ db: Database) throws -> String {
        try open(db)?.watchId ?? SegmentMeta.firstWatchId
    }

    /// `watchId` is in use from `atMs`. Returns whether that is a change; when it is not, nothing
    /// is written and nobody observing the journal is woken.
    ///
    /// `atMs` may be a little in the past (the sign of use the decision rests on), but never before
    /// the decision that stands: a time earlier than that is taken as that.
    @discardableResult
    public func begin(
        _ watchId: String, reason: String,
        atMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async throws -> Bool {
        // A read first: the ordinary answer is "already in use", and it must not take the writer.
        if try await current() == watchId { return false }
        return try await db.writer.write { db in
            let open = try Self.open(db)
            guard (open?.watchId ?? SegmentMeta.firstWatchId) != watchId else { return false }
            let startMs = max(atMs, open?.startMs ?? atMs)
            try db.execute(
                sql: "UPDATE watch_use_intervals SET endMs = ? WHERE endMs IS NULL",
                arguments: [startMs])
            try db.execute(
                sql: """
                    INSERT INTO watch_use_intervals (watchId, startMs, endMs, reason)
                    VALUES (?, ?, NULL, ?)
                    """,
                arguments: [watchId, startMs, reason])
            return true
        }
    }

    /// The watch in use now.
    public func current() async throws -> String {
        try await db.reader.read { try Self.current($0) }
    }

    /// Rows overlapping `[fromMs, toMs)`. Time no row covers was the first watch's; `timeline()`
    /// answers that too.
    public func intervals(overlappingMs fromMs: Int64, _ toMs: Int64) async throws
        -> [WatchUseInterval]
    {
        try await db.reader.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM watch_use_intervals
                    WHERE startMs < ? AND (endMs IS NULL OR endMs > ?)
                    ORDER BY startMs, id
                    """,
                arguments: [toMs, fromMs]
            ).map(Self.interval(from:))
        }
    }

    public func all() async throws -> [WatchUseInterval] {
        try await db.reader.read { try Self.fetchAll($0) }
    }

    /// The whole journal as the value the pure rules take. A few rows a day.
    public func timeline() async throws -> WatchUseTimeline {
        try await db.reader.read { try Self.fetchTimeline($0) }
    }

    static func fetchAll(_ db: Database) throws -> [WatchUseInterval] {
        try Row.fetchAll(db, sql: "SELECT * FROM watch_use_intervals ORDER BY startMs, id")
            .map(interval(from:))
    }

    static func fetchTimeline(_ db: Database) throws -> WatchUseTimeline {
        WatchUseTimeline(try fetchAll(db))
    }

    /// The watch in use, now and each time it changes.
    public func observeCurrent() -> AsyncValueObservation<String> {
        ValueObservation.tracking { try Self.current($0) }
            .removeDuplicates()
            .values(in: db.reader)
    }
}
