import Foundation
import SegmentStore
import Testing

@testable import Receiver

/// The list a person picks a new watch from holds only watches they have not added yet.
@Suite struct WatchesToAddTests {
    private let mine = WatchPeer(id: UUID(), name: "Pebble 4F21")
    private let new = WatchPeer(id: UUID(), name: "Pebble 9C03")
    private let another = WatchPeer(id: UUID(), name: "Pebble 7A7A")

    private func registered(_ peer: WatchPeer, accepted: Bool = true) -> KnownWatch {
        KnownWatch(id: .first, peripheralId: peer.id, name: peer.name, hasAccepted: accepted)
    }

    private func choose(
        _ seen: [(WatchPeer, Bool?)], known: [KnownWatch]
    ) -> (ids: [UUID], needFirmware: [UUID]) {
        let result = WatchesToAdd.choose(
            seen: seen.map { SeenWatch(peer: $0.0, hasAudio: $0.1) }, known: known)
        return (
            result.candidates.map(\.id), result.candidates.filter(\.needsFirmware).map(\.id)
        )
    }

    @Test("a watch that is already added is left out while it is connected")
    func registeredAndConnected() {
        let result = choose([(mine, true), (new, true)], known: [registered(mine)])
        #expect(result.ids == [new.id])
        #expect(result.needFirmware.isEmpty)
    }

    /// Out of reach it is seen only in passing, before anything could be asked of it, or after a
    /// flash took its audio away. Neither makes it a new watch, or one that needs setting up.
    @Test("nor when it is out of reach, or has lost its audio firmware")
    func registeredAndOutOfReach() {
        for hasAudio in [nil, false, true] as [Bool?] {
            #expect(choose([(mine, hasAudio)], known: [registered(mine)]).ids.isEmpty)
        }
    }

    @Test("nor under a new identifier, after being paired again or on a restored phone")
    func registeredUnderANewIdentifier() {
        let renumbered = WatchPeer(id: UUID(), name: mine.name)
        #expect(choose([(renumbered, true)], known: [registered(mine)]).ids.isEmpty)
    }

    @Test("nor while a link is still asking it")
    func dialledButNotYetAccepted() {
        #expect(choose([(mine, true)], known: [registered(mine, accepted: false)]).ids.isEmpty)
    }

    @Test("a watch that was removed can be added again")
    func removedThenSeenAgain() throws {
        let suite = "watches-to-add-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = WatchRegistry(defaults: defaults)
        let id = registry.add(peripheralId: new.id, name: new.name)
        #expect(choose([(new, true)], known: registry.watches.value).ids.isEmpty)
        registry.forget(id)
        #expect(choose([(new, true)], known: registry.watches.value).ids == [new.id])
    }

    @Test("a watch without the audio firmware is listed as one that needs it")
    func noAudioService() {
        let result = choose([(new, false), (another, true)], known: [registered(mine)])
        #expect(result.ids == [new.id, another.id])
        #expect(result.needFirmware == [new.id])
        #expect(choose([(new, true)], known: []).needFirmware.isEmpty, "and no longer once it has it")
    }

    @Test("a watch nobody has checked yet is not listed: what it needs is not known")
    func notCheckedYet() {
        #expect(choose([(new, nil)], known: []).ids.isEmpty)
    }

    /// The screen draws the watch while asking it, so a round one has to be known as round by then.
    @Test("a watch keeps what it said of itself, and whether it is connected")
    func shapeAndConnection() {
        func only(_ hardware: WatchHardware, connected: Bool = false) -> WatchesToAdd.Candidate? {
            WatchesToAdd.choose(
                seen: [SeenWatch(peer: new, hasAudio: true, hardware: hardware, isConnected: connected)],
                known: []
            ).candidates.first
        }
        #expect(only(WatchHardware())?.hardware.shape == nil)
        #expect(only(WatchHardware())?.isConnected == false)
        #expect(only(WatchHardware(platform: 21))?.hardware.shape == .round)
        #expect(only(WatchHardware(revision: "getafix_dvt2"), connected: true)?.hardware.shape == .round)
        #expect(only(WatchHardware(revision: "obelix_pvt"), connected: true)?.isConnected == true)
    }

    @Test("two new watches at once are both listed, in the order they turned up")
    func twoNewWatches() {
        #expect(choose([(another, true), (new, true)], known: [registered(mine)]).ids == [another.id, new.id])
        // On a phone with no watch yet, the blank first place takes nobody out.
        #expect(choose([(new, true), (another, true)], known: [KnownWatch(id: .first)]).ids == [new.id, another.id])
    }
}
