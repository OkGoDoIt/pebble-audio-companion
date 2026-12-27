import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

@Suite struct WatchRegistryTests {
    private static let identifierKey = "ios_audio_companion_peripheral_identifier"
    private static let nameKey = "ios_audio_companion_peripheral_name"
    private static let unconfirmedKey = "ios_audio_companion_peripheral_unconfirmed"

    /// Its own defaults, gone when the test is.
    private final class Box: @unchecked Sendable {
        let suite = "watch-registry-\(UUID().uuidString)"
        let defaults: UserDefaults
        var nowMs: Int64 = 5_000
        init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }
        deinit { defaults.removePersistentDomain(forName: suite) }
    }

    private static func registryWithOneWatch(
        _ box: Box, nowMs: @escaping @Sendable () -> Int64 = { 0 }
    ) -> WatchRegistry {
        let registry = WatchRegistry(defaults: box.defaults, nowMs: nowMs)
        registry.update(.first) {
            $0.peripheralId = UUID(); $0.name = "Pebble 4F21"; $0.hasAccepted = true
        }
        return registry
    }

    @Test("a phone set up before there was a list finds its watch in it, already accepted")
    func anExistingPhonesWatchIsTheFirst() throws {
        let box = try Box()
        let id = UUID()
        box.defaults.set(id.uuidString, forKey: Self.identifierKey)
        box.defaults.set("Pebble 4F21", forKey: Self.nameKey)

        let registry = WatchRegistry(defaults: box.defaults)
        #expect(registry.watches.value == [
            KnownWatch(id: .first, peripheralId: id, name: "Pebble 4F21", hasAccepted: true)
        ])
        #expect(registry.active.value == ActiveWatch(id: .first))
    }

    @Test("a new phone has a blank first watch, and writes nothing until it meets one")
    func aNewPhoneIsBlank() throws {
        let box = try Box()
        let registry = WatchRegistry(defaults: box.defaults)
        #expect(registry.watches.value == [KnownWatch(id: .first)])
        #expect(registry.watch(.first)?.boundPeer == nil)
        #expect(box.defaults.persistentDomain(forName: box.suite) == nil)
    }

    /// An older build must still find the first watch, and what it changed must not be lost.
    @Test("the first watch stays readable by an older build, and its changes are picked up")
    func olderBuildsShareTheFirstWatch() throws {
        let box = try Box()
        let registry = WatchRegistry(defaults: box.defaults)
        let id = UUID()
        registry.update(.first) { $0.peripheralId = id; $0.name = "Pebble 4F21" }
        #expect(box.defaults.string(forKey: Self.identifierKey) == id.uuidString)
        #expect(box.defaults.string(forKey: Self.nameKey) == "Pebble 4F21")
        #expect(box.defaults.bool(forKey: Self.unconfirmedKey))
        registry.update(.first) { $0.hasAccepted = true }
        #expect(box.defaults.object(forKey: Self.unconfirmedKey) == nil)
        let second = registry.add(peripheralId: UUID(), name: "Pebble 9C03")
        registry.update(second) { $0.hasAccepted = true }

        let other = UUID()
        box.defaults.set(other.uuidString, forKey: Self.identifierKey)
        box.defaults.set("Pebble 7777", forKey: Self.nameKey)
        let reopened = WatchRegistry(defaults: box.defaults)
        #expect(reopened.watch(.first)?.peripheralId == other)
        #expect(reopened.watch(.first)?.name == "Pebble 7777")
        #expect(reopened.watch(second)?.name == "Pebble 9C03")
    }

    @Test("a watch that was removed never lends its id to another")
    func idsAreNotReused() throws {
        let box = try Box()
        let registry = Self.registryWithOneWatch(box)
        let second = registry.add(peripheralId: UUID(), name: "Pebble 9C03")
        #expect(second.rawValue == "w2")
        registry.forget(second)
        #expect(registry.watch(second) == nil)
        #expect(WatchRegistry(defaults: box.defaults).add(peripheralId: UUID(), name: nil).rawValue == "w3")
        // A late callback for a removed watch does not bring it back.
        registry.update(second) { $0.name = "Pebble 9C03" }
        #expect(registry.watch(second) == nil)
    }

    @Test("the watch in use is remembered with its time, and falls back to the first")
    func theWatchInUse() throws {
        let box = try Box()
        let registry = Self.registryWithOneWatch(box, nowMs: { box.nowMs })
        let second = registry.add(peripheralId: UUID(), name: "Pebble 9C03")
        registry.update(second) { $0.hasAccepted = true }
        #expect(registry.active.value.id == .first, "adding a watch does not put it in use")
        registry.activate(second, because: .chosen)
        box.nowMs = 9_000
        registry.activate(second, because: .chosen)
        registry.activate(WatchID(rawValue: "w9"), because: .chosen)
        #expect(registry.active.value == ActiveWatch(id: second, sinceMs: 5_000, reason: .chosen))
        #expect(WatchRegistry(defaults: box.defaults).active.value.id == second)
        registry.forget(second)
        #expect(registry.active.value == ActiveWatch(id: .first, sinceMs: 9_000, reason: .removed))
    }

    @Test("removing the watch in use puts the one that is left in use")
    func removingTheWatchInUse() throws {
        let box = try Box()
        let registry = Self.registryWithOneWatch(box, nowMs: { box.nowMs })
        let second = registry.add(peripheralId: UUID(), name: "Pebble 9C03")
        registry.forget(.first)
        #expect(registry.active.value == ActiveWatch(id: second, sinceMs: 5_000, reason: .removed))
        // The first watch's recordings still carry its id, so the next one does not get it.
        #expect(registry.add(peripheralId: UUID(), name: "Pebble 7A7A").rawValue == "w3")
    }

    @Test("the only watch, removed and picked again, takes the first place")
    func theOnlyWatchTakesTheFirstPlace() throws {
        let box = try Box()
        let registry = Self.registryWithOneWatch(box)
        registry.forget(.first)
        #expect(registry.active.value == ActiveWatch(id: .first))
        let id = UUID()
        #expect(registry.add(peripheralId: id, name: "Pebble 9C03") == .first)
        // It was picked by hand, so the link is for this one and no other.
        #expect(registry.watch(.first)?.boundPeer == WatchPeer(id: id, name: "Pebble 9C03"))
    }

    @Test("a watch that was still being asked when the app ended is not on the list")
    func anUnansweredWatchIsDropped() throws {
        let box = try Box()
        let registry = Self.registryWithOneWatch(box)
        let second = registry.add(peripheralId: UUID(), name: "Pebble 9C03")
        #expect(registry.watch(second)?.boundPeer != nil)
        #expect(WatchRegistry(defaults: box.defaults).watches.value.map(\.id) == [.first])
        registry.update(second) { $0.hasAccepted = true }
        #expect(WatchRegistry(defaults: box.defaults).watches.value.map(\.id) == [.first, second])
    }

    @Test("a change that changes nothing is neither published nor written")
    func onlyChangesArePublished() async throws {
        let box = try Box()
        let registry = WatchRegistry(defaults: box.defaults)
        registry.update(.first) { $0.name = "Pebble 4F21" }
        let written = box.defaults.data(forKey: "watch_registry")
        var updates = registry.watches.stream().makeAsyncIterator()
        _ = await updates.next()
        box.defaults.removeObject(forKey: "watch_registry")
        registry.update(.first) { $0.name = "Pebble 4F21" }
        #expect(box.defaults.data(forKey: "watch_registry") == nil)
        registry.update(.first) { $0.name = "Pebble 5A5A" }
        #expect(await updates.next()?.first?.name == "Pebble 5A5A", "the first thing published since")
        #expect(written != nil)
    }

    @Test("two watches marking the same moment save two, and the first's id is what it was")
    func markIdsNameTheWatch() async throws {
        let first = try StoreBackedSession()
        let second = try StoreBackedSession(sharing: first, watch: WatchID(rawValue: "w2"))
        let ids = IdBox()
        for session in [first, second] {
            await session.session.setMomentHandler { ids.append($0.id); return true }
            try await session.connectAndAuthorize()
            session.link.pushControl(
                MomentMark(markId: 3, flags: 0, streamId: 0, sampleIndex: 0, wallMs: 1_781_000_095_000))
            await session.waitUntil { !ids.values.isEmpty }
        }
        await second.waitUntil { ids.values.count == 2 }
        #expect(ids.values == ["watch-1781000095000-3", "watch-w2-1781000095000-3"])
    }

    private final class IdBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        var values: [String] { lock.withLock { ids } }
        func append(_ id: String) { lock.withLock { ids.append(id) } }
    }

    @Test("each watch resumes from its own file, and the first keeps the one it had")
    func resumeStateIsPerWatch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let second = WatchID(rawValue: "w2")
        let states = [
            ReceiverResumeState(lastStreamId: 1, lastContiguousSequence: 10, lastSampleIndex: 3_200),
            ReceiverResumeState(lastStreamId: 2, lastContiguousSequence: 20, lastSampleIndex: 6_400),
        ]
        await FileReceiverResumeStore(root: root).save(states[0])
        await FileReceiverResumeStore(root: root, watch: second).save(states[1])
        #expect(await FileReceiverResumeStore(root: root).load() == states[0])
        #expect(await FileReceiverResumeStore(root: root, watch: second).load() == states[1])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            == ["receiver_state-w2.json", "receiver_state.json"])
        await FileReceiverResumeStore(root: root, watch: second).clear()
        #expect(await FileReceiverResumeStore(root: root).load() == states[0])
    }
}
