import AppDB
import Foundation
import GRDB
import SegmentStore
import Testing

@testable import CompanionRuntime
@testable import Receiver

@Suite("Keeping the record of which watch was in use")
struct WatchUseRecorderTests {
    private static let start: Int64 = 1_781_082_000_000
    private static let hour: Int64 = 3_600_000
    private let w2 = WatchID(rawValue: "w2")

    private func recorder(_ db: AppDatabase) -> WatchUseRecorder {
        WatchUseRecorder(journal: WatchUseJournal(db: db), nowMs: { Self.start })
    }

    private func rows(_ db: AppDatabase) async throws -> [String] {
        try await WatchUseJournal(db: db).all().map {
            "\($0.watchId) \(($0.startMs - Self.start) / Self.hour) \($0.reason)"
        }
    }

    @Test("a phone with one watch never gains a row")
    func oneWatch() async throws {
        let db = try AppDatabase.inMemory()
        for _ in 0..<2 {
            let recorder = recorder(db)
            await recorder.load(ActiveWatch(id: .first))
            await recorder.note(ActiveWatch(id: .first, sinceMs: Self.start, reason: .chosen))
            #expect(recorder.timeline == .firstWatchOnly)
        }
        #expect(try await rows(db).isEmpty)
    }

    @Test("a change is written by the time the old watch is told to stop, and known before that")
    func changes() async throws {
        let db = try AppDatabase.inMemory()
        let recorder = recorder(db)
        await recorder.load(ActiveWatch(id: .first))
        await recorder.note(ActiveWatch(id: w2, sinceMs: Self.start + Self.hour, reason: .chosen))
        #expect(try await rows(db) == ["w2 1 chosen"])
        #expect(recorder.timeline.watch(atMs: Self.start + Self.hour) == "w2")
        #expect(recorder.timeline.watch(atMs: Self.start + Self.hour - 1) == "w1")

        // Two in quick succession, neither waiting for the other.
        async let back: Void = recorder.note(
            ActiveWatch(id: .first, sinceMs: Self.start + 2 * Self.hour, reason: .worn))
        async let again: Void = recorder.note(
            ActiveWatch(id: w2, sinceMs: Self.start + 3 * Self.hour, reason: .chosen))
        _ = await (back, again)
        let written = try await WatchUseJournal(db: db).timeline()
        #expect(written == recorder.timeline)
        #expect(try await WatchUseJournal(db: db).current() == written.watch(atMs: .max))
    }

    @Test("the next launch adds the change this one ended before writing")
    func healsAtLaunch() async throws {
        let db = try AppDatabase.inMemory()
        await recorder(db).load(ActiveWatch(id: w2, sinceMs: Self.start + Self.hour, reason: .removed))
        #expect(try await rows(db) == ["w2 1 removed"])
        let next = recorder(db)
        await next.load(ActiveWatch(id: w2, sinceMs: Self.start + Self.hour, reason: .removed))
        #expect(try await rows(db) == ["w2 1 removed"], "and only once")
        #expect(next.timeline.watch(atMs: .max) == "w2")
    }

    @Test("a change the database refused is known at once, and goes in with the next")
    func refused() async throws {
        let db = try AppDatabase.inMemory()
        let recorder = recorder(db)
        await recorder.load(ActiveWatch(id: .first))
        try await db.writer.write {
            try $0.execute(sql: "ALTER TABLE watch_use_intervals RENAME TO put_away")
        }
        await recorder.note(ActiveWatch(id: w2, sinceMs: Self.start + Self.hour, reason: .chosen))
        #expect(recorder.timeline.watch(atMs: .max) == "w2")
        try await db.writer.write {
            try $0.execute(sql: "ALTER TABLE put_away RENAME TO watch_use_intervals")
        }
        await recorder.note(ActiveWatch(id: .first, sinceMs: Self.start + 2 * Self.hour, reason: .chosen))
        #expect(try await rows(db) == ["w2 1 chosen", "w1 2 chosen"])
    }
}

/// The path the app takes: choosing a watch puts it in the journal, and in the store's hands.
@Suite("Choosing a watch goes on record")
struct WatchUseWiringTests {
    @Test("the service writes the change down")
    func choosingIsRecorded() async throws {
        let root = Fixture.temporaryDirectory("watch-use")
        let defaults = try #require(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let clock = TestClock()
        let database = try AppDatabase.inMemory()
        let registry = WatchRegistry(defaults: defaults, nowMs: { clock.nowMs })
        for name in ["Watch 1", "Watch 2"] {
            registry.accept(registry.add(peripheralId: UUID(), name: name))
        }
        let watchUse = WatchUseRecorder(
            journal: WatchUseJournal(db: database), nowMs: { clock.nowMs })
        await watchUse.load(registry.active.value)
        let store = SegmentStore(
            root: root, nowMs: { clock.nowMs }, watchUse: { watchUse.timeline })
        let receiver = ReceiverService(
            registry: registry, links: IdleLinks(), store: store,
            retention: RetentionManager(
                store: store, freeSpace: UnlimitedFreeSpace(), nowMs: { clock.nowMs },
                config: retentionConfig(
                    for: RuntimeSettingsBox(RuntimeSettingsSnapshot(captureIntent: .off)))),
            resumeStore: { FileReceiverResumeStore(root: root, watch: $0) },
            config: Fixture.receiverConfig(), clock: clock, initialIntent: .off, watchUse: watchUse)
        let second = try #require(registry.watches.value.last).id
        #expect(second.rawValue == "w2")

        // With recording off there is no audio to wait for, so it is in use at once.
        await receiver.watches.record(from: second)
        let journal = WatchUseJournal(db: database)
        for _ in 0..<200 where try await journal.current() != "w2" { await Task.yield() }
        #expect(try await journal.all().map(\.watchId) == ["w2"])
        #expect(try await journal.all().map(\.reason) == ["chosen"])
        #expect(watchUse.timeline.watch(atMs: .max) == "w2")
    }

    private final class IdleLinks: WatchLinks, @unchecked Sendable {
        let watchesToAdd = StateSubject(WatchesToAdd())
        let radioFault = StateSubject<ConnectFailureKind?>(nil)
        private let first = IdleGattLink()
        private let second = IdleGattLink()
        func gattLink(for watch: WatchID) -> any AudioGattLink { watch == .first ? first : second }
        func removeLink(for watch: WatchID) {}
        func startLooking() {}
        func stopLooking() {}
    }
}
