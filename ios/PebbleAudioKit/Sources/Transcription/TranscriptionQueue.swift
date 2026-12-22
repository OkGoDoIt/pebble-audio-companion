import AppDB
import Foundation
import GRDB

// Port of `core/transcription/.../TranscriptionQueue.kt` (FileTranscriptionQueue). The
// behavioral contract is identical; persistence moved from one-JSON-file-per-task to the AppDB
// `transcription_tasks` table (plan Part 3 / 4.4: "the queue's behavioral contract is kept but
// its persistence is a DB table"), so durability comes from SQLite transactions instead of
// temp-file + atomic rename.

/// Raw values match the Kotlin enum constant names — they are what the old app persisted and
/// what the `transcription_tasks.state` column stores.
public enum TaskState: String, Codable, CaseIterable, Sendable {
    case pending = "Pending"
    case running = "Running"

    /// Handed to the suspension-proof background upload transport. Distinct from `running` so
    /// process-restart recovery does NOT reset it (the OS may still be uploading); the upload
    /// coordinator reconciles it against the transport's in-flight set instead.
    case uploading = "Uploading"
    case complete = "Complete"
    case noSpeech = "NoSpeech"
    case failed = "Failed"
    case disabled = "Disabled"
}

/// One row of `transcription_tasks`.
public struct TranscriptionTask: Equatable, Sendable, Codable {
    public var segmentId: String
    public var state: TaskState
    public var attempts: Int
    public var retryable: Bool
    public var lastError: String?
    public var createdAtMs: Int64
    public var updatedAtMs: Int64
    /// Provenance: routing mode that produced the final transcript.
    public var modeUsed: TranscriptionMode?
    public var providerId: String?
    public var modelUsed: String?
    /// Who this device stood in for when it settled this segment ("soniox: accountOutOfFunds"),
    /// or nil. Set only when the chosen cloud account was refusing work, on a transcript and on a
    /// "no speech" verdict alike; every other terminal write clears it. While it is set, the
    /// segment is owed a hearing by the cloud (`StandInRehearing`).
    public var standInFor: String?
    /// Times the audio has been sent to the cloud for that hearing.
    public var rehearAttempts: Int?

    public init(
        segmentId: String,
        state: TaskState = .pending,
        attempts: Int = 0,
        retryable: Bool = true,
        lastError: String? = nil,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        modeUsed: TranscriptionMode? = nil,
        providerId: String? = nil,
        modelUsed: String? = nil,
        standInFor: String? = nil,
        rehearAttempts: Int? = nil
    ) {
        self.segmentId = segmentId
        self.state = state
        self.attempts = attempts
        self.retryable = retryable
        self.lastError = lastError
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.modeUsed = modeUsed
        self.providerId = providerId
        self.modelUsed = modelUsed
        self.standInFor = standInFor
        self.rehearAttempts = rehearAttempts
    }
}

extension TranscriptionTask: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "transcription_tasks"
}

/// What the cloud made of a stand-in, for `TranscriptionQueue.settleReheard`.
public struct ReheardTask: Sendable {
    public enum Outcome: Sendable {
        case transcript(RoutedTranscription)
        case noSpeech(decidedBy: String)
    }
    public var segmentId: String
    /// The stand-in's `updatedAtMs` when its audio was sent.
    public var settledAtMs: Int64
    public var outcome: Outcome

    public init(segmentId: String, settledAtMs: Int64, outcome: Outcome) {
        self.segmentId = segmentId
        self.settledAtMs = settledAtMs
        self.outcome = outcome
    }
}

/// Durable transcription queue over the AppDB `transcription_tasks` table. Every mutation is
/// one SQLite transaction, so the queue survives process death; `recoverOnStart()` returns
/// tasks that died mid-run to Pending.
public final class TranscriptionQueue: Sendable {
    private let database: AppDatabase
    private let nowMs: @Sendable () -> Int64

    public init(database: AppDatabase, nowMs: @escaping @Sendable () -> Int64) {
        self.database = database
        self.nowMs = nowMs
    }

    /// Ascending creation order (rowid breaks `createdAtMs` ties in insertion order, matching
    /// the KMP stable sort over the in-memory index).
    private static let orderedQuery = TranscriptionTask
        .order(Column("createdAtMs").asc, Column.rowID.asc)

    /// Adds a Pending task for `segmentId`; no-op when a task already exists.
    ///
    /// `createdAtMs` normally stamps itself with the queue clock. It is overridable for backfill
    /// of audio that is not new: `nextRunnable` runs the NEWEST pending task first, so a
    /// backfilled task stamped with the age of its own audio drains behind everything the user
    /// is currently waiting on instead of jumping the queue.
    @discardableResult
    public func enqueue(_ segmentId: String, createdAtMs: Int64? = nil) throws -> TranscriptionTask
    {
        try database.writer.write { db in
            if let existing = try TranscriptionTask.fetchOne(db, key: segmentId) {
                return existing
            }
            let task = TranscriptionTask(
                segmentId: segmentId,
                createdAtMs: createdAtMs ?? nowMs(),
                updatedAtMs: nowMs()
            )
            try task.insert(db)
            return task
        }
    }

    public func load(_ segmentId: String) throws -> TranscriptionTask? {
        try database.reader.read { db in
            try TranscriptionTask.fetchOne(db, key: segmentId)
        }
    }

    /// Every task there has ever been, oldest first: thousands of rows. For a screen, or a pass
    /// over the whole library; what the pipeline asks between segments is answered from the
    /// waiting rows alone (`nextRunnable`, `nextRetryAtMs`, `stateCounts`).
    public func all() throws -> [TranscriptionTask] {
        try database.reader.read { db in
            try Self.orderedQuery.fetchAll(db)
        }
    }

    /// How many tasks are in each state; a state with none is absent.
    public func stateCounts() throws -> [TaskState: Int] {
        try database.reader.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT state, COUNT(*) AS n FROM transcription_tasks GROUP BY state")
            return rows.reduce(into: [:]) { counts, row in
                guard let state = TaskState(rawValue: row["state"]) else { return }
                counts[state] = row["n"]
            }
        }
    }

    /// The newest task that can run: Pending, or a retryable Failed one whose backoff has
    /// elapsed. Newest-first so the audio the user most likely cares about (their most recent
    /// conversation) transcribes first; the older backlog still drains once the recent work is
    /// clear, so everything is eventually transcribed. Failed tasks back off exponentially with
    /// `retryBackoffMs` so a persistently failing segment cannot spin the worker loop.
    ///
    /// Pending did not always beat Failed: when it did, a recording from minutes ago whose upload
    /// failed waited behind every old recording a repair had put back to Pending (20 of them on
    /// 2026-12-10, more every pass), so tonight's audio was the last thing heard.
    ///
    /// Asked several times a minute, so it reads only the rows that are waiting. It used to sort
    /// the whole history each time, and on the phone a sort that size goes through a temporary
    /// file: with 9,000 settled tasks that was most of the 4 GB a day iOS reported this app for
    /// writing (2026-12-15, 12-17 and 12-19).
    public func nextRunnable() throws -> TranscriptionTask? {
        let now = nowMs()
        return try database.reader.read { db in
            let newestFirst = Self.orderedQuery.reversed()
            let pending = try newestFirst
                .filter(Column("state") == TaskState.pending.rawValue)
                .fetchOne(db)
            let failed = try newestFirst
                .filter(Column("state") == TaskState.failed.rawValue)
                .filter(Column("retryable") == true)
                .fetchAll(db)
                .first { now >= $0.updatedAtMs + Self.retryBackoffMs(attempts: $0.attempts) }
            guard let pending, let failed else { return pending ?? failed }
            // The table's own order decides between them, ties included.
            return try newestFirst
                .filter([pending.segmentId, failed.segmentId].contains(Column("segmentId")))
                .fetchOne(db)
        }
    }

    /// Soonest time a Failed-retryable task becomes runnable, or nil when nothing is waiting on
    /// backoff. Lets the worker sleep precisely instead of polling.
    public func nextRetryAtMs() throws -> Int64? {
        try database.reader.read { db in
            try TranscriptionTask
                .filter(Column("state") == TaskState.failed.rawValue)
                .filter(Column("retryable") == true)
                .fetchAll(db)
        }
            .map { $0.updatedAtMs + Self.retryBackoffMs(attempts: $0.attempts) }
            .min()
    }

    /// Tasks parked as Disabled (no provider was usable when they ran) go back to Pending —
    /// called when transcription becomes available again (model downloaded, key added, mode
    /// changed). Returns the segment ids that were reset.
    @discardableResult
    public func resetDisabled() throws -> [String] {
        try resetToPending(from: .disabled)
    }

    /// Gives exhausted failures a fresh start when their cause may have gone away.
    ///
    /// A task stops retrying after `maxAttempts`, and the ladder gets there in about an hour. That
    /// is the right shape for a burst of failures; it is the wrong shape for an OUTAGE, because an
    /// hour offline then means those recordings are never transcribed again — no automatic path,
    /// and no manual one either. This is what makes "everything is eventually transcribed" true
    /// rather than aspirational.
    ///
    /// `attempts` is reset as well as the state, so a revived task gets the whole ladder again
    /// instead of failing once and dying immediately. Callers decide WHICH tasks (see
    /// `TranscriptionFailureKind.isWorthRevisiting`) and how stale they must be.
    @discardableResult
    public func reviveExhausted(
        notAttemptedWithinMs: Int64,
        where shouldRevive: (TranscriptionTask) -> Bool
    ) throws -> [String] {
        let cutoff = nowMs() - notAttemptedWithinMs
        return try database.writer.write { db in
            let matching = try Self.orderedQuery
                .filter(Column("state") == TaskState.failed.rawValue)
                .fetchAll(db)
                .filter { !$0.retryable && $0.updatedAtMs <= cutoff && shouldRevive($0) }
            for task in matching {
                var next = task
                next.state = .pending
                next.attempts = 0
                next.retryable = true
                next.updatedAtMs = nowMs()
                try next.update(db)
            }
            return matching.map(\.segmentId)
        }
    }

    @discardableResult
    public func markRunning(_ segmentId: String) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            var next = task
            next.state = .running
            next.attempts += 1
            return next
        }
    }

    /// Hands a task to the background upload transport. Counts as an attempt (bounds retries).
    @discardableResult
    public func markUploading(_ segmentId: String) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            var next = task
            next.state = .uploading
            next.attempts += 1
            return next
        }
    }

    /// Segment ids currently handed to the upload transport.
    public func uploadingSegmentIds() throws -> [String] {
        try segmentIds(in: .uploading)
    }

    /// Segment ids of the tasks in `state`, oldest first. Filtered in SQL: the background pass asks
    /// this every minute, and decoding all of a long history's tasks to keep a handful was the
    /// larger part of what that minute cost.
    public func segmentIds(in state: TaskState) throws -> [String] {
        try database.reader.read { db in
            try Self.orderedQuery
                .filter(Column("state") == state.rawValue)
                .select(Column("segmentId"), as: String.self)
                .fetchAll(db)
        }
    }

    /// Returns Uploading tasks whose id is not in `inFlight` to Pending (the transport forgot
    /// them, e.g. across a relaunch). Returns the reset ids.
    @discardableResult
    /// Returns uploads the transport no longer knows about to `Pending`.
    ///
    /// `notUpdatedWithinMs` is a REGISTRATION GRACE, and it is what makes this safe to call on a
    /// timer. There is a window where a task has been marked `Uploading` but the transport has not
    /// yet registered its URLSession task, so it appears in neither set; resetting it there would
    /// hand the same segment to the uploader twice, which costs the user money and produces two
    /// transcripts for one recording. Anything genuinely in flight is either in `inFlight` or
    /// younger than the grace.
    public func resetAbandonedUploads(
        inFlight: Set<String>,
        notUpdatedWithinMs: Int64 = 0
    ) throws -> [String] {
        let cutoff = nowMs() - notUpdatedWithinMs
        return try resetToPending(from: .uploading) {
            !inFlight.contains($0.segmentId) && $0.updatedAtMs <= cutoff
        }
    }

    /// A task whose run was interrupted — the model released under it, the pass cancelled —
    /// goes back to Pending with its attempt given back: nothing about the audio or the provider
    /// failed, so it must not eat into the eight-attempt budget, and it must not stay `Running`,
    /// which nothing but a process launch would ever reset (2026-09-18: four segments sat there
    /// 16-20 hours until the app was relaunched).
    @discardableResult
    public func markInterrupted(_ segmentId: String) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            guard task.state == .running else { return task }
            var next = task
            next.state = .pending
            next.attempts = max(0, task.attempts - 1)
            return next
        }
    }

    /// Settles a task with a transcript.
    ///
    /// When the row had been completed before — a requeue of a recording that grew after it was
    /// transcribed, or a re-transcribe the person asked for — these words REPLACE earlier ones,
    /// and everything written from the earlier ones has to hear about it in the same transaction
    /// (`TranscriptReplacement.wordsChanged`): a final title and summary written from the first
    /// minute of a fifteen-minute recording are otherwise final for good, and the day's recap
    /// counts the recording as already read. `providerId` is the evidence: only this method sets
    /// it, and nothing clears it, so a row carries one exactly when it has completed before.
    @discardableResult
    public func markComplete(
        _ segmentId: String, result: RoutedTranscription, standInFor: String? = nil
    ) throws -> TranscriptionTask? {
        try database.writer.write { db in
            guard let task = try TranscriptionTask.fetchOne(db, key: segmentId) else {
                return nil
            }
            let replacesEarlierWords = task.providerId != nil
            var next = task
            next.state = .complete
            next.lastError = nil
            next.modeUsed = result.modeUsed
            next.providerId = result.providerId
            next.modelUsed = result.modelUsed
            next.standInFor = standInFor
            next.rehearAttempts = nil
            next.updatedAtMs = nowMs()
            try next.update(db)
            if replacesEarlierWords {
                // Never at the transcript's expense: in its own savepoint, so a schema that
                // cannot take the invalidation (the annotation columns are added by the
                // enrichment store on first use) leaves the derived text as it was and the
                // transcript still lands.
                try? db.inSavepoint {
                    try TranscriptReplacement.wordsChanged(db, segmentIds: [segmentId])
                    return .commit
                }
            }
            return next
        }
    }

    /// Settles a task as "nothing was said", keeping who decided it — the silence floor, or the
    /// provider in its own words — in `lastError` behind `noSpeechPrefix`. Nothing on screen
    /// reads `lastError` for anything but a Failed task.
    ///
    /// Required, not optional: until 2026-09-30 a NoSpeech row could not say whether the silence
    /// floor, the on-device model or the cloud had settled it, and some of those verdicts were
    /// wrong (see `requeueUnexplainedNoSpeech`). A verdict with no author is now exactly what
    /// marks one from before then.
    @discardableResult
    public func markNoSpeech(
        _ segmentId: String, decidedBy: String, standInFor: String? = nil
    ) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            var next = task
            next.state = .noSpeech
            next.lastError = Self.noSpeechPrefix + decidedBy
            next.standInFor = standInFor
            next.rehearAttempts = nil
            return next
        }
    }

    /// Marks a NoSpeech task's `lastError` as a verdict's provenance rather than a failure.
    public static let noSpeechPrefix = "no speech - "

    /// Puts back to Pending every NoSpeech verdict that has no author — all of them from before
    /// 2026-09-30 — whose audio is still here (`existing`), with a fresh attempt budget.
    ///
    /// Some of those verdicts were wrong, and a NoSpeech task is never looked at again. Until the
    /// 2026-09-29 lease fix, releasing the on-device model under a running segment made the old
    /// engines return empty text for every remaining chunk instead of an error, and an all-empty
    /// segment was settled as "nothing was said": on 09-24 and 09-28, within seconds of the loop
    /// watchdog restarting a stuck pass, conversations of 1,501, 1,592 and 2,335 words were
    /// settled that way (re-heard on the Mac from the 2026-09-29 backup; 7 of 16 sampled verdicts
    /// held 5+ words). Nothing distinguishes those from honest verdicts after the fact, so all of
    /// them are heard again once: the silence floor re-settles a silent one for the price of a
    /// decode, and every verdict reached from here on carries its author, so this finds nothing
    /// the second time.
    @discardableResult
    public func requeueUnexplainedNoSpeech(among existing: Set<String>) throws -> [String] {
        try database.writer.write { db in
            let matching = try Self.orderedQuery
                .filter(Column("state") == TaskState.noSpeech.rawValue)
                .filter(Column("lastError") == nil)
                .fetchAll(db)
                .filter { existing.contains($0.segmentId) }
            for task in matching {
                var next = task
                next.state = .pending
                next.attempts = 0
                next.retryable = true
                next.updatedAtMs = nowMs()
                try next.update(db)
            }
            return matching.map(\.segmentId)
        }
    }

    // MARK: - Stand-ins (see `StandInRehearing`)

    /// Settled segments this device handled for a cloud account that was refusing work.
    public func standIns() throws -> [TranscriptionTask] {
        try database.reader.read { db in
            try TranscriptionTask
                .filter(Column("standInFor") != nil)
                .filter([TaskState.complete.rawValue, TaskState.noSpeech.rawValue]
                    .contains(Column("state")))
                .fetchAll(db)
        }
    }

    /// Counts a send BEFORE it happens, so a process that dies mid-request has still spent it.
    /// `updatedAtMs` is left alone: it says when the segment was settled, and a result made for
    /// that settling is applied only while it still stands.
    public func addRehearAttempt(_ segmentId: String, by delta: Int) throws {
        try database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE transcription_tasks
                    SET rehearAttempts = MAX(0, COALESCE(rehearAttempts, 0) + ?)
                    WHERE segmentId = ? AND standInFor IS NOT NULL
                    """,
                arguments: [delta, segmentId])
        }
    }

    /// Settles stand-ins as the cloud heard them, all in one transaction, together with what has
    /// to notice that their words changed (`TranscriptReplacement`).
    ///
    /// Only rows that are still the stand-in the result was made for (`settledAtMs`) are touched;
    /// one that was re-transcribed, reopened or deleted meanwhile is left alone. A Complete row
    /// goes through Running on the way: the archive outbox and the voice names listen for a
    /// change INTO Complete, and this one never left it.
    public func settleReheard(_ results: [ReheardTask]) throws {
        try database.writer.write { db in
            var replaced: [String] = []
            for result in results {
                guard var task = try TranscriptionTask.fetchOne(db, key: result.segmentId),
                    task.standInFor != nil, task.updatedAtMs == result.settledAtMs,
                    task.state == .complete || task.state == .noSpeech
                else { continue }
                task.standInFor = nil
                task.rehearAttempts = nil
                task.updatedAtMs = nowMs()
                switch result.outcome {
                case .transcript(let transcript):
                    let before = task.state
                    task.state = .running
                    try task.update(db)
                    task.state = .complete
                    task.lastError = nil
                    task.modeUsed = transcript.modeUsed
                    task.providerId = transcript.providerId
                    task.modelUsed = transcript.modelUsed
                    try task.update(db)
                    replaced.append(task.segmentId)
                    if before == .noSpeech {
                        try TranscriptReplacement.gainedWords(db, segmentId: task.segmentId)
                    }
                case .noSpeech(let decidedBy):
                    // Words already here are kept: the cloud's silence does not unsay them.
                    if task.state == .noSpeech { task.lastError = Self.noSpeechPrefix + decidedBy }
                    try task.update(db)
                }
            }
            try TranscriptReplacement.wordsChanged(db, segmentIds: replaced)
        }
    }

    @discardableResult
    public func markFailed(
        _ segmentId: String, error: String, retryable: Bool
    ) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            var next = task
            next.state = .failed
            next.lastError = error
            next.retryable = retryable && task.attempts < Self.maxAttempts
            return next
        }
    }

    @discardableResult
    public func markDisabled(_ segmentId: String) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            var next = task
            next.state = .disabled
            return next
        }
    }

    /// Forces a task back to Pending for a user-requested re-transcribe, regardless of its
    /// current (possibly terminal) state, and clears the attempt count/error so it runs
    /// immediately under the current transcription mode. Returns nil when no task exists for
    /// `segmentId`.
    @discardableResult
    public func requeue(_ segmentId: String) throws -> TranscriptionTask? {
        try update(segmentId) { task in
            var next = task
            next.state = .pending
            next.attempts = 0
            next.retryable = true
            next.lastError = nil
            return next
        }
    }

    public func delete(_ segmentId: String) throws {
        _ = try database.writer.write { db in
            try TranscriptionTask.deleteOne(db, key: segmentId)
        }
    }

    public func deleteAll() throws {
        _ = try database.writer.write { db in
            try TranscriptionTask.deleteAll(db)
        }
    }

    /// Process-restart recovery: tasks that died mid-run go back to Pending. Uploading is left
    /// alone — the OS background transport may still be carrying it; `resetAbandonedUploads`
    /// reconciles that state against the transport instead.
    public func recoverOnStart() throws {
        try resetToPending(from: .running)
    }

    // MARK: - Internals

    @discardableResult
    private func resetToPending(
        from state: TaskState,
        where include: (TranscriptionTask) -> Bool = { _ in true }
    ) throws -> [String] {
        try database.writer.write { db in
            let matching = try Self.orderedQuery
                .filter(Column("state") == state.rawValue)
                .fetchAll(db)
                .filter(include)
            for task in matching {
                var next = task
                next.state = .pending
                next.updatedAtMs = nowMs()
                try next.update(db)
            }
            return matching.map(\.segmentId)
        }
    }

    private func update(
        _ segmentId: String,
        _ transform: (TranscriptionTask) -> TranscriptionTask
    ) throws -> TranscriptionTask? {
        try database.writer.write { db in
            guard let task = try TranscriptionTask.fetchOne(db, key: segmentId) else {
                return nil
            }
            var updated = transform(task)
            updated.updatedAtMs = nowMs()
            try updated.update(db)
            return updated
        }
    }

    // MARK: - Retry policy

    /// After this many attempts a failing task stops retrying and stays Failed.
    public static let maxAttempts = 8

    /// Exponential backoff: 30 s, 1 m, 2 m, … capped at 30 m.
    public static func retryBackoffMs(attempts: Int) -> Int64 {
        let exponent = min(max(attempts - 1, 0), 6)
        return min(Int64(30_000) << exponent, Int64(30 * 60_000))
    }
}
