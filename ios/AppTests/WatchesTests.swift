import Foundation
import Testing

/// Two watches: what may be added, which one is in use, and the words each state gets
/// (docs/two-watches-design.md).
@Suite("two watches") @MainActor
struct WatchesTests {
    private func added(
        _ id: String, _ state: WatchDisplay.State = .ready, battery: Int? = 64, since: Date? = nil
    ) -> WatchDisplay {
        WatchDisplay(
            id: id, name: "Pebble \(id)", shape: .round, state: state, battery: battery,
            since: since)
    }

    private func found(
        _ id: String, reach: FoundWatch.Reach? = .nearby
    ) -> FoundWatch {
        FoundWatch(id: id, name: "Pebble \(id)", shape: .round, reach: reach)
    }

    // MARK: The list of watches to add

    /// "It should only show watches you can actually add." An added watch is never a row, whatever
    /// it is doing and however it was found.
    @Test func anAddedWatchIsNeverARow() {
        for state in WatchDisplay.State.allCases {
            for reach in [FoundWatch.Reach.connectedToPhone, .nearby] {
                let rows = FoundWatch.addable(
                    [found("mine", reach: reach), found("new")], added: [added("mine", state)])
                #expect(rows.map(\.id) == ["new"], "\(state), \(reach)")
            }
        }
    }

    @Test func aRemovedWatchCanBeARowAgain() {
        let around = [found("mine"), found("other")]
        #expect(FoundWatch.addable(around, added: [added("mine"), added("other")]).isEmpty)
        #expect(FoundWatch.addable(around, added: [added("mine")]).map(\.id) == ["other"])
    }

    /// A watch that needs the firmware first is not a row. It is why the guide is offered, and at
    /// once: there is nothing to wait for.
    @Test func aWatchWithoutTheFirmwareBringsUpTheGuide() async {
        let source = FakeWatches([added("mine")])
        let model = AddWatchModel(source: source, settles: .seconds(3600))
        let look = Task { await model.look() }
        source.send(.found([found("mine")], needsFirmware: true))
        await until { model.nothingToAdd }
        #expect(model.rows.isEmpty)
        source.send(.found([found("mine"), found("new")], needsFirmware: true))
        await until { !model.rows.isEmpty }
        #expect(!model.nothingToAdd)
        look.cancel()
    }

    /// Every watch around already added is the same as finding nothing, and it goes on looking. A
    /// watch that turns up later is a row, and one row is still a choice.
    @Test func nothingToAddIsNotTheEndOfTheLook() async {
        let source = FakeWatches([added("mine", .recording)])
        let model = AddWatchModel(source: source, settles: .milliseconds(1))
        let look = Task { await model.look() }
        source.send(.found([found("mine")]))
        await until { model.nothingToAdd }
        #expect(model.rows.isEmpty)
        #expect(!source.lookEnded)

        source.send(.found([found("mine"), found("new")]))
        await until { !model.rows.isEmpty }
        #expect(model.rows.map(\.id) == ["new"])
        #expect(!model.nothingToAdd)
        #expect(model.step == .choosing)

        look.cancel()
        await until { source.lookEnded }
    }

    /// With Bluetooth off there is no look, so nothing may say that no watch was found.
    @Test func bluetoothOffIsSaidInsteadOfNothingFound() async {
        let source = FakeWatches([added("mine")])
        let model = AddWatchModel(source: source, settles: .milliseconds(1))
        let look = Task { await model.look() }
        source.send(.blocked(.bluetoothOff))
        await until { model.blocked == .bluetoothOff && model.lookedAWhile }
        #expect(!model.nothingToAdd)
        look.cancel()
    }

    // MARK: Asking

    @Test func aDeclineAndALostLinkCanBothBeTriedAgain() async {
        let source = FakeWatches([added("mine", .recording)])
        let model = AddWatchModel(source: source)
        let watch = found("new")
        for stop in [AddWatchStop.refused(.declined), .lost] {
            model.choose(watch)
            #expect(model.step == .asking(watch))
            await until { source.isAsking }
            source.answer(.stopped(stop))
            await until { model.step == .stopped(watch, stop) }
        }
        model.tryAgain()
        #expect(model.step == .asking(watch))
        await until { source.isAsking }
        source.answer(.added)
        await until { model.step == .added(watch) }
        #expect(source.asked == ["new", "new", "new"])
        // The first watch was recording all along.
        #expect(model.recording?.id == "mine")
    }

    @Test func closingTheSheetTakesTheQuestionBack() async {
        let source = FakeWatches([added("mine")])
        let model = AddWatchModel(source: source)
        model.choose(found("new"))
        await until { source.isAsking }
        model.close()
        await until { !source.isAsking }
    }

    // MARK: Which one is in use

    @Test func oneWatchIsNotTwo() {
        #expect(WatchesInUse([]) == nil)
        #expect(WatchesInUse([added("mine", .recording)]) == nil)
    }

    /// The first is the one in use, whatever the others are doing: while a watch takes over, both
    /// have their microphones on, and the first still is the one that records.
    @Test func theWatchInUseIsTheSubject() {
        let inUse = WatchesInUse([added("a"), added("b", .starting), added("c", .charging)])
        #expect(inUse?.lead.id == "a")
        #expect(inUse?.others.map(\.id) == ["b", "c"])
    }

    // MARK: Words

    @Test func aWatchOutOfReachHasNoBattery() {
        #expect(added("a", .notConnected).facts == ["Not connected"])
        #expect(added("a", .charging, battery: 41).facts == ["Charging", "41%"])
        #expect(added("a", .starting, battery: 64).facts == ["Starting…"])
        #expect(added("a", .ready, battery: nil).facts == ["Ready"])
    }

    @Test func voiceOverHearsTheWholeRow() {
        var watch = added("a", .recording, battery: 78)
        watch.name = "Pebble Time 2"
        #expect(watch.spoken == "Pebble Time 2, recording, battery 78 percent")
        watch.state = .notConnected
        #expect(watch.spoken == "Pebble Time 2, not connected")
    }

    @Test func aModelsNumberStaysWithItsName() {
        #expect(WatchDisplay.keepingNumberAttached("Pebble Time 2") == "Pebble Time\u{00A0}2")
        #expect(
            WatchDisplay.keepingNumberAttached("Pebble Round 2 4C1D")
                == "Pebble Round\u{00A0}2 4C1D")
    }

    /// "Since" is about today, and the app's day turns over at 5 AM.
    @Test func sinceGoesWhenTheDayTurnsOver() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try #require(
                calendar.date(
                    from: DateComponents(year: 2026, month: 3, day: day, hour: hour, minute: minute)))
        }
        let watch = added("a", .recording, since: try at(10, 14, 14))
        #expect(watch.sinceToday(now: try at(10, 15), zone: zone) != nil)
        #expect(watch.sinceToday(now: try at(11, 4, 59), zone: zone) != nil)
        #expect(watch.sinceToday(now: try at(11, 5), zone: zone) == nil)
        #expect(watch.todayFacts(now: try at(11, 5), zone: zone) == ["64%"])
        #expect(added("a", .recording).todayFacts(now: try at(10, 15), zone: zone) == ["64%"])
    }

    /// While a person has recording paused or off, the watch in use says so in the app's words.
    @Test func aPauseIsSaidInsteadOfTheState() {
        #expect(WatchStateWords(CaptureStatus(intent: .active, schedule: .none)) == nil)
        #expect(
            WatchStateWords(CaptureStatus(intent: .paused, schedule: .none))?.text
                == Copy.Capture.pausedLine)
        #expect(
            WatchStateWords(CaptureStatus(intent: .off, schedule: .none))?.text
                == Copy.Status.notRecording)
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }
}

@MainActor
private final class FakeWatches: WatchesSource {
    var watches: [WatchDisplay]
    private(set) var asked: [String] = []
    private(set) var lookEnded = false
    private var looking: AsyncStream<WatchLook>.Continuation?
    private var asking: AsyncStream<WatchAnswer>.Continuation?
    private var unsent: [WatchLook] = []

    init(_ watches: [WatchDisplay]) { self.watches = watches }

    var isAsking: Bool { asking != nil }

    func send(_ look: WatchLook) {
        if let looking { looking.yield(look) } else { unsent.append(look) }
    }

    func answer(_ answer: WatchAnswer) {
        asking?.yield(answer)
        asking?.finish()
        asking = nil
    }

    func look() -> AsyncStream<WatchLook> {
        let (stream, continuation) = AsyncStream.makeStream(of: WatchLook.self)
        continuation.onTermination = { _ in Task { @MainActor in self.lookEnded = true } }
        unsent.forEach { continuation.yield($0) }
        unsent = []
        looking = continuation
        return stream
    }

    func ask(_ watch: FoundWatch) -> AsyncStream<WatchAnswer> {
        asked.append(watch.id)
        let (stream, continuation) = AsyncStream.makeStream(of: WatchAnswer.self)
        continuation.onTermination = { reason in
            guard case .cancelled = reason else { return }
            Task { @MainActor in self.asking = nil }
        }
        asking = continuation
        return stream
    }

    func firmware(of id: String) -> String? { nil }
    func record(from id: String) {}
    func rename(_ id: String, to name: String) {}
    func reconnect(_ id: String) async -> Bool { false }
    func remove(_ id: String) { watches.removeAll { $0.id == id } }
}
