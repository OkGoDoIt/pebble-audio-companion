import Foundation
@testable import Receiver
import SegmentStore
import Testing

/// The registry's watches as the screens get them (`LiveWatches`).
@Suite("live watches") @MainActor
struct LiveWatchesTests {
    private let second = WatchID(rawValue: "w2")

    private func known(
        _ id: WatchID, _ name: String?, accepted: Bool = true, revision: String? = nil,
        peripheral: UUID = UUID()
    ) -> KnownWatch {
        KnownWatch(
            id: id, peripheralId: peripheral, name: name, hasAccepted: accepted,
            hardware: revision.map { WatchHardware(revision: $0) })
    }

    /// The registry always has a first place, empty on a new phone, and keeps a watch that is
    /// still being asked. Neither is a watch the person has.
    @Test func onlyWatchesThatAcceptedAreTheirs() {
        let shown = LiveWatches.displays(
            of: [
                known(.first, nil, accepted: false),
                known(second, "Pebble Round 2 4C1D", accepted: false),
            ],
            active: ActiveWatch(id: .first), facts: [:])
        #expect(shown.isEmpty)
    }

    @Test func theOneInUseComesFirstAndSaysSince() {
        let watches = [
            known(.first, "Pebble Time 2 7B4E", revision: "obelix_pvt"),
            known(second, "Pebble Round 2 4C1D", revision: "getafix_dvt2"),
        ]
        let shown = LiveWatches.displays(
            of: watches, active: ActiveWatch(id: second, sinceMs: 1_770_000_000_000),
            facts: [second: .init(state: .recording, battery: 64)])
        #expect(shown.map(\.name) == ["Pebble Round 2", "Pebble Time 2"])
        #expect(shown.map(\.shape) == [.round, .rectangular])
        #expect(shown.map(\.state) == [.recording, .notConnected])
        #expect(shown[0].since == Date(timeIntervalSince1970: 1_770_000_000))
        #expect(shown[1].since == nil)
    }

    /// A first launch and an update both leave the time out, and nothing changed hands on either.
    @Test func aFirstLaunchIsNotASwap() {
        let shown = LiveWatches.displays(
            of: [known(.first, "Pebble Time 2 7B4E"), known(second, "Pebble Round 2 4C1D")],
            active: ActiveWatch(id: .first), facts: [:])
        #expect(shown.allSatisfy { $0.since == nil })
    }

    @Test func theLastFourAreSaidOnlyToTellTwoApart() {
        #expect(
            LiveWatches.shortNames(["Pebble Round 2 4C1D", "Pebble Round 2 9A07", "Pebble Time 2 7B4E"])
                == ["Pebble Round 2 4C1D", "Pebble Round 2 9A07", "Pebble Time 2"])
        // What the person called it is theirs.
        #expect(LiveWatches.shortNames(["Dana's BEEF"]) == ["Dana's BEEF"])
    }

    /// The finder leaves added watches out. If one came through all the same, the list still knows
    /// it for one.
    @Test func anAddedWatchIsNotOfferedEvenWhenFound() throws {
        let mine = UUID()
        let new = UUID()
        var toAdd = WatchesToAdd()
        toAdd.candidates = [
            .init(id: mine, name: "Pebble Time 2 7B4E"),
            .init(id: new, name: "Pebble Round 2 4C1D"),
        ]
        let watches = [known(.first, "Pebble Time 2 7B4E", peripheral: mine)]
        let look = LiveWatches.look(toAdd, fault: nil, known: watches)
        guard case .found(let found, let needsFirmware) = look else {
            Issue.record("\(look)")
            return
        }
        #expect(!needsFirmware)
        let added = LiveWatches.displays(of: watches, active: ActiveWatch(id: .first), facts: [:])
        let rows = FoundWatch.addable(found, added: added)
        #expect(rows.map(\.id) == [new.uuidString])
        #expect(rows.map(\.name) == ["Pebble Round 2"])
    }

    @Test func aRadioThatIsOffIsSaid() {
        #expect(
            LiveWatches.look(WatchesToAdd(), fault: .bluetoothOff, known: [])
                == .blocked(.bluetoothOff))
        #expect(
            LiveWatches.look(WatchesToAdd(), fault: .bluetoothUnauthorized, known: [])
                == .blocked(.bluetoothDenied))
        var seen = WatchesToAdd()
        seen.sawWatchWithoutAudio = true
        #expect(LiveWatches.look(seen, fault: nil, known: []) == .found([], needsFirmware: true))
    }
}
