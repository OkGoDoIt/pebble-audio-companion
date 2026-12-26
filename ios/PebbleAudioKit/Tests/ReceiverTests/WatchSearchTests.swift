import Foundation
import SegmentStore
import Testing

@testable import Receiver

@Suite struct WatchSearchTests {
    private let mine = WatchPeer(id: UUID(), name: "Pebble 4F21")
    private let new = WatchPeer(id: UUID(), name: "Pebble 9C03")
    private let another = WatchPeer(id: UUID(), name: "Pebble 7A7A")
    private var known: [KnownWatch] {
        [KnownWatch(id: .first, peripheralId: mine.id, name: mine.name, hasAccepted: true)]
    }

    @Test("a watch already on the list is never connected to, whatever it is called here now")
    func registeredWatchesAreLeftAlone() {
        var search = WatchSearch()
        search.saw(mine, atMs: 0)
        search.saw(WatchPeer(id: UUID(), name: mine.name), atMs: 0)
        #expect(search.next(atMs: 0, known: known) == nil)
        search.saw(new, atMs: 0)
        #expect(search.next(atMs: 0, known: known) == new.id)
    }

    @Test("watches are checked one at a time, and one that never answers does not hold up the rest")
    func oneAtATime() {
        var search = WatchSearch()
        search.saw(new, atMs: 0)
        search.saw(another, atMs: 0)
        #expect(search.next(atMs: 0, known: []) == new.id)
        #expect(search.next(atMs: 100, known: []) == nil)
        #expect(search.expired(atMs: 9_999) == nil)
        #expect(search.expired(atMs: 10_000) == new.id)
        search.checked(new.id, hasAudio: nil, atMs: 10_000)
        #expect(search.next(atMs: 10_000, known: []) == another.id)
        search.checked(another.id, hasAudio: true, atMs: 11_000)
        #expect(search.next(atMs: 11_000, known: []) == nil)
        #expect(search.next(atMs: 20_000, known: []) == new.id)
    }

    /// The person is on this screen because they are setting a watch up. It must turn up on its
    /// own once the firmware is on it.
    @Test("a watch without the audio firmware is asked again until it has it")
    func aFlashedWatchTurnsUp() {
        var search = WatchSearch()
        search.saw(new, atMs: 0)
        #expect(search.next(atMs: 0, known: known) == new.id)
        search.checked(new.id, hasAudio: false, atMs: 1_000)
        #expect(WatchesToAdd.choose(seen: search.seen, known: known).sawWatchWithoutAudio)

        // It reboots into the new firmware: out of reach for one check, then there.
        #expect(search.next(atMs: 11_000, known: known) == new.id)
        search.checked(new.id, hasAudio: nil, atMs: 21_000)
        #expect(WatchesToAdd.choose(seen: search.seen, known: known).sawWatchWithoutAudio)
        search.saw(new, atMs: 30_000)
        #expect(search.next(atMs: 31_000, known: known) == new.id)
        search.checked(new.id, hasAudio: true, atMs: 32_000)
        let result = WatchesToAdd.choose(seen: search.seen, known: known)
        #expect(result.candidates.map(\.id) == [new.id])
        #expect(!result.sawWatchWithoutAudio)
        // Found is found: it is not connected to again.
        #expect(search.next(atMs: 100_000, known: known) == nil)
    }

    @Test("a later sighting adds a name and never takes one away")
    func sightingsAddUp() {
        var search = WatchSearch()
        search.saw(WatchPeer(id: new.id, serialHash: "aa"), atMs: 0)
        search.saw(new, atMs: 5)
        search.saw(WatchPeer(id: new.id), atMs: 10)
        #expect(search.seen.map(\.peer) == [WatchPeer(id: new.id, name: new.name, serialHash: "aa")])
    }
}
