import Firmware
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
        battery: Int? = nil, inUse: Bool = false, takingOver: Bool = false, whenWorn: Bool = false
    ) -> WatchSummary {
        WatchSummary(
            id: id, name: name, hardware: WatchHardware(revision: revision),
            firmwareRevision: nil, isConnected: connected, isRecording: recording,
            isSwitchedOff: switchedOff, isCharging: charging, batteryPercent: battery,
            isInUse: inUse, isTakingOver: takingOver, recordsWhenWorn: whenWorn)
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

    /// While it is not clear which one is worn, both record, and both rows say so. The one in use
    /// stays first, and nothing has changed hands yet.
    @Test func bothMayRecord() {
        let shown = LiveWatches.displays(
            of: [
                row(second, "Pebble Round 2", recording: true, whenWorn: true),
                row(.first, "Pebble Time 2", recording: true, inUse: true),
            ],
            active: ActiveWatch(id: .first))
        #expect(shown.map(\.id) == ["w1", "w2"])
        #expect(shown.map(\.state) == [.recording, .recording])
        #expect(shown.map(\.recordsWhenWorn) == [false, true])
        #expect(shown.allSatisfy { $0.since == nil })
    }

    /// The words that say wearing one is enough appear once it is true of every other watch.
    @Test func onlyWatchesThatCanTellAreSaidToFollowTheWrist() {
        for (second, third, says) in [(true, true, true), (true, false, false), (false, false, false)] {
            let watches = [
                row(.first, "a", recording: true, inUse: true), row(self.second, "b", whenWorn: second),
                row(WatchID(rawValue: "w3"), "c", whenWorn: third),
            ]
            let source = DemoWatches()
            source.show(LiveWatches.displays(of: watches, active: ActiveWatch(id: .first)))
            #expect(AddWatchModel(source: source).followsTheWrist == says)
        }
        let alone = DemoWatches()
        alone.show([DemoWatches.time2])
        #expect(!AddWatchModel(source: alone).followsTheWrist)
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
            .init(
                id: new, name: "Pebble 4C1D", hardware: WatchHardware(revision: "getafix_dvt2"),
                isConnected: true),
        ]
        let known = KnownWatch(
            id: .first, peripheralId: mine, name: "Pebble Time 2 7B4E", hasAccepted: true)
        guard case .found(let found) = LiveWatches.look(toAdd, fault: nil, known: [known]) else {
            Issue.record("no list")
            return
        }
        let added = LiveWatches.displays(
            of: [row(.first, "Pebble Time 2 7B4E", inUse: true)], active: ActiveWatch(id: .first))
        let rows = FoundWatch.addable(found, added: added)
        #expect(rows.map(\.id) == [new.uuidString])
        #expect(rows.map(\.name) == ["Pebble Round 2"])
        #expect(rows.map(\.shape) == [.round])
        #expect(rows.map(\.reach) == [.connectedToPhone])
        #expect(rows.map(\.needsFirmware) == [false])
    }

    /// Every watch calls itself "Pebble 4C1D" over Bluetooth, so its model has to come from what it
    /// says about its hardware, and so does the build it is offered.
    @Test func aWatchOnOfficialFirmwareIsNamedByItsModel() {
        func found(_ watches: [(String?, WatchHardware)], known: [KnownWatch] = []) -> [FoundWatch] {
            var toAdd = WatchesToAdd()
            toAdd.candidates = watches.map {
                .init(id: UUID(), name: $0.0, hardware: $0.1, isConnected: true, needsFirmware: true)
            }
            guard case .found(let found) = LiveWatches.look(toAdd, fault: nil, known: known)
            else { return [] }
            return found
        }
        let round = WatchHardware(modelNumber: "getafix")
        let rows = found([
            ("Pebble 4C1D", round), ("Pebble 9A07", WatchHardware()), ("Dana's watch", round),
            (nil, WatchHardware(modelNumber: "obelix")),
        ])
        #expect(rows.map(\.name) == ["Pebble Round 2", "Pebble 9A07", "Dana's watch", "Pebble Time 2"])
        #expect(rows.map(\.hardware) == [.getafixDVT2, nil, .getafixDVT2, .obelixPVT])
        #expect(rows.map(\.shape) == [.round, nil, .round, .rectangular])
        #expect(rows.map(\.needsFirmware) == [true, true, true, true])

        // Beside one of the same kind that is added already, the last four tell them apart.
        let mine = KnownWatch(
            id: .first, peripheralId: UUID(), name: "Pebble 7B4E", hasAccepted: true,
            hardware: WatchHardware(revision: "getafix_dvt2"))
        #expect(found([("Pebble 4C1D", round)], known: [mine]).map(\.name) == ["Pebble Round 2 4C1D"])
    }

    /// Once added it goes by the same name as when it was chosen.
    @Test func anAddedWatchKeepsTheNameItWasChosenBy() {
        let shown = LiveWatches.displays(
            of: [
                row(.first, "Pebble 7B4E", revision: "obelix_pvt", inUse: true),
                row(second, "Pebble 4C1D", revision: "getafix_dvt2"),
            ],
            active: ActiveWatch(id: .first))
        #expect(shown.map(\.name) == ["Pebble Time 2", "Pebble Round 2"])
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
        #expect(LiveWatches.look(WatchesToAdd(), fault: nil, known: []) == .found([]))
    }
}
