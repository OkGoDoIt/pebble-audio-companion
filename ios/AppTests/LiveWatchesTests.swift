import Foundation
@testable import Receiver
import SegmentStore
import Testing

/// The receiver's watches as the screens get them (`LiveWatches`).
@Suite("live watches") @MainActor
struct LiveWatchesTests {
    private let second = WatchID(rawValue: "w2")

    private func row(
        _ id: WatchID, _ name: String, revision: String? = nil, connected: Bool = true,
        recording: Bool = false, switchedOff: Bool = false, charging: Bool? = nil,
        battery: Int? = nil, inUse: Bool = false, takingOver: Bool = false
    ) -> WatchSummary {
        WatchSummary(
            id: id, name: name, hardware: WatchHardware(revision: revision),
            firmwareRevision: nil, isConnected: connected, isRecording: recording,
            isSwitchedOff: switchedOff, isCharging: charging, batteryPercent: battery,
            isInUse: inUse, isTakingOver: takingOver)
    }

    @Test func theOneInUseComesFirstAndSaysSince() {
        let rows = [
            row(.first, "Pebble Time 2 7B4E", revision: "obelix_pvt", connected: false, battery: 41),
            row(
                second, "Pebble Round 2 4C1D", revision: "getafix_dvt2", recording: true,
                battery: 64, inUse: true),
        ]
        let shown = LiveWatches.displays(
            of: rows,
            active: ActiveWatch(id: second, sinceMs: 1_770_000_000_000, reason: .chosen))
        #expect(shown.map(\.name) == ["Pebble Round 2", "Pebble Time 2"])
        #expect(shown.map(\.shape) == [.round, .rectangular])
        #expect(shown.map(\.state) == [.recording, .notConnected])
        #expect(shown[0].since == Date(timeIntervalSince1970: 1_770_000_000))
        #expect(shown[1].since == nil)
        // The number it last said is kept by the receiver, and not shown while it is away.
        #expect(shown[1].facts == ["Not connected"])
    }

    /// A first launch and an update leave both out, and nothing changed hands on either.
    @Test func aFirstLaunchIsNotASwap() {
        let shown = LiveWatches.displays(
            of: [row(.first, "Pebble Time 2", inUse: true), row(second, "Pebble Round 2")],
            active: ActiveWatch(id: .first))
        #expect(shown.allSatisfy { $0.since == nil })
    }

    /// Both microphones are on for a moment while one takes over. The new one is not called
    /// recording before it is the one in use.
    @Test func aWatchTakingOverIsStarting() {
        let shown = LiveWatches.displays(
            of: [
                row(.first, "Pebble Time 2", recording: true, inUse: true),
                row(second, "Pebble Round 2", recording: true, takingOver: true),
            ],
            active: ActiveWatch(id: .first, next: second, nextReason: .chosen))
        #expect(shown.map(\.state) == [.recording, .starting])
        // Chosen while out of reach: it is not starting, it is away.
        #expect(
            LiveWatches.state(of: row(second, "b", connected: false, takingOver: true))
                == .notConnected)
    }

    @Test func aStateIsOnlyWhatTheWatchSaid() {
        #expect(LiveWatches.state(of: row(second, "b")) == .ready)
        #expect(LiveWatches.state(of: row(second, "b", charging: false)) == .ready)
        #expect(LiveWatches.state(of: row(second, "b", charging: true)) == .charging)
        #expect(LiveWatches.state(of: row(second, "b", switchedOff: true)) == .switchedOff)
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
    @Test func anAddedWatchIsNotOfferedEvenWhenFound() {
        let mine = UUID()
        let new = UUID()
        var toAdd = WatchesToAdd()
        toAdd.candidates = [
            .init(id: mine, name: "Pebble Time 2 7B4E"),
            .init(id: new, name: "Pebble Round 2 4C1D", shape: .round, isConnected: true),
        ]
        let known = KnownWatch(
            id: .first, peripheralId: mine, name: "Pebble Time 2 7B4E", hasAccepted: true)
        guard case .found(let found, let needsFirmware) = LiveWatches.look(
            toAdd, fault: nil, known: [known])
        else {
            Issue.record("no list")
            return
        }
        #expect(!needsFirmware)
        let added = LiveWatches.displays(
            of: [row(.first, "Pebble Time 2 7B4E", inUse: true)], active: ActiveWatch(id: .first))
        let rows = FoundWatch.addable(found, added: added)
        #expect(rows.map(\.id) == [new.uuidString])
        #expect(rows.map(\.name) == ["Pebble Round 2"])
        #expect(rows.map(\.shape) == [.round])
        #expect(rows.map(\.reach) == [.connectedToPhone])
    }

    /// Each way of ending keeps its own words.
    @Test func everyWayOfNotBeingAddedIsToldApart() {
        let said = [AddingWatch.Failure.declined, .boundToAnotherPhone, .noAnswer, .lost]
            .map { LiveWatches.stop($0).headline() }
        #expect(
            said == [
                "Declined on your watch", "Authorized to another phone", "No answer on the watch",
                "Lost the connection",
            ])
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
