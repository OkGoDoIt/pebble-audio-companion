import AppDB
import Foundation
import Receiver
import SegmentStore
import os

/// Keeps the record of which watch was in use when, from what the registry decides.
///
/// The journal in the database is for whoever builds the timeline. `timeline` is the same thing in
/// memory, for the store, which has to know what a gap is about at the moment it writes it. A
/// phone with one watch never writes a row.
public actor WatchUseRecorder {
    public nonisolated var timeline: WatchUseTimeline { current.withLock { $0 } }

    private let journal: WatchUseJournal
    private let nowMs: @Sendable () -> Int64
    private let log: RuntimeLog
    private nonisolated let current = OSAllocatedUnfairLock(
        initialState: WatchUseTimeline.firstWatchOnly)
    private var rows: [WatchUseInterval] = []
    /// Changes the database has not taken yet, oldest first.
    private var unwritten: [WatchUseInterval] = []
    /// The newest round of writing. Each waits for the one before, so they land in order.
    private var writing: Task<Void, Never>?

    public init(
        journal: WatchUseJournal,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        log: RuntimeLog = .silent
    ) {
        self.journal = journal
        self.nowMs = nowMs
        self.log = log
    }

    /// Reads what is there, and adds the change a run that ended right after making it left out.
    /// Before any recording is opened: until then every gap is taken for the first watch's.
    public func load(_ active: ActiveWatch) async {
        do { rows = try await journal.all() } catch { log.failure("watch use read", error) }
        publish()
        await note(active)
    }

    /// This watch is in use. Returns once that is written; nothing happens when it already was.
    public func note(_ active: ActiveWatch) async {
        if (rows.last?.watchId ?? SegmentMeta.firstWatchId) != active.id.rawValue {
            let row = WatchUseInterval(
                watchId: active.id.rawValue,
                startMs: max(active.sinceMs ?? nowMs(), rows.last?.startMs ?? 0),
                reason: active.reason?.rawValue ?? "unknown")
            rows.append(row)
            unwritten.append(row)
            publish()
        }
        guard !unwritten.isEmpty else { return }
        let earlier = writing
        let round = Task {
            await earlier?.value
            await write()
        }
        writing = round
        await round.value
    }

    private func write() async {
        while let row = unwritten.first {
            do {
                try await journal.begin(row.watchId, reason: row.reason, atMs: row.startMs)
            } catch {
                // It stays, and goes with the next change or, at the latest, the next launch.
                return log.failure("watch use write", error)
            }
            unwritten.removeFirst()
        }
    }

    private func publish() {
        let timeline = WatchUseTimeline(rows)
        current.withLock { $0 = timeline }
    }
}
