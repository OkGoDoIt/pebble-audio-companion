#if os(macOS)
import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

/// Days with two watches, rehearsed: the firmware's own recording service and its own sense of
/// being used on both, and the phone's own receivers, rule, hand-over, and store. Nobody touches
/// the app.
@Suite(.enabled(if: VirtualWatch.program != nil), .timeLimit(.minutes(4)))
struct WristRehearsalTests {
    private static let w2 = TwoWatchPhone.w2
    private static let minute: Int64 = 60_000

    /// The first on the wrist and the second on the table, for ten minutes.
    private func day() async throws -> SwapRehearsalTests.Rehearsal {
        let r = try await SwapRehearsalTests.Rehearsal()
        try r.one.say("M 1")
        try await r.pass(10 * Self.minute, step: 1_000)
        #expect(r.inUse == .first, said(r))
        #expect(!r.two.state.microphoneOn)
        return r
    }

    /// The minutes in which both recorded, while this happens.
    private func bothRecorded(
        _ r: SwapRehearsalTests.Rehearsal, for ms: Int64, step: Int64 = 1_000
    ) async throws -> Int64 {
        var both: Int64 = 0
        var left = ms
        while left > 0 {
            try await r.pass(step, step: step)
            if r.one.state.microphoneOn, r.two.state.microphoneOn { both += step }
            left -= step
        }
        return both
    }

    /// What was decided, for a failure to be understood by.
    private func said(_ r: SwapRehearsalTests.Rehearsal) -> Comment {
        Comment(rawValue: r.phone.lines.lines.filter { $0.contains("wrist:") }.suffix(12).joined(separator: "\n"))
    }

    private func finish(_ r: SwapRehearsalTests.Rehearsal, from: Int64) async throws {
        try await r.pass(20_000)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }

    @Test("from one charger to the other")
    func chargers() async throws {
        let r = try await day()
        try r.two.say("U 1")
        try await r.pass(30 * Self.minute, step: 2_000)
        let from = r.now
        try r.two.say("U 0")
        try r.two.say("M 1")
        try await r.pass(20_000)
        try r.one.say("M 0")
        try r.one.say("U 1")
        try await r.pass(atMost: 15_000) { r.inUse == Self.w2 && !r.one.state.microphoneOn }
        let both = try await bothRecorded(r, for: 30 * Self.minute, step: 2_000)
        #expect(both == 0)
        #expect(r.inUse == Self.w2, said(r))
        #expect(r.phone.registry.active.value.reason == .worn)
        try await finish(r, from: from)
    }

    @Test("one left on the dresser and the other put on, and back in the evening")
    func dresser() async throws {
        let r = try await day()
        let from = r.now
        try r.one.say("M 0")
        try await r.pass(15_000)
        try r.two.say("M 1")
        try await r.pass(atMost: 6 * Self.minute) { r.inUse == Self.w2 && !r.one.state.microphoneOn }
        try await r.pass(20 * Self.minute, step: 2_000)
        #expect(r.inUse == Self.w2, said(r))
        #expect(!r.one.state.microphoneOn)
        try r.two.say("M 0")
        try r.one.say("B")
        try r.one.say("M 1")
        try await r.pass(5_000)
        #expect(r.one.state.microphoneOn, "a button is enough for it to record along")
        try await r.pass(atMost: 6 * Self.minute) { r.inUse == .first && !r.two.state.microphoneOn }
        try await finish(r, from: from)
    }

    @Test("a walk with the other one in a bag: the one worn stays, and both record only at first")
    func bag() async throws {
        let r = try await day()
        let from = r.now
        try r.two.say("M 1")
        let both = try await bothRecorded(r, for: 40 * Self.minute, step: 2_000)
        #expect(r.inUse == .first, said(r))
        #expect(both <= 6 * Self.minute, "both recorded for \(both / 1_000) s of forty minutes")
        try r.two.say("M 0")
        try await r.pass(10 * Self.minute, step: 2_000)
        #expect(r.inUse == .first, said(r))
        try await finish(r, from: from)
    }

    @Test("a night beside the bed, with notifications that shake both watches")
    func night() async throws {
        let r = try await day()
        try r.one.say("M 0")
        let from = r.now
        for _ in 0..<20 {
            for watch in r.both { try watch.say("V") }
            try await r.pass(12 * Self.minute, step: 4_000)
        }
        #expect(r.inUse == .first, said(r))
        #expect(!r.two.state.microphoneOn)
        #expect(r.phone.watch(Self.w2).id == Self.w2)
        try await finish(r, from: from)
    }

    @Test("buttons pressed on the other one while reading in bed: the one worn stays")
    func buttonsInBed() async throws {
        let r = try await day()
        try r.one.say("M 0")
        try await r.pass(10 * Self.minute, step: 2_000)
        let from = r.now
        try r.two.say("B")
        // The hand that reached over moved the one on the wrist.
        try r.one.say("M 1")
        try await r.pass(130_000)
        try r.one.say("M 0")
        try await r.pass(15 * Self.minute, step: 2_000)
        #expect(r.inUse == .first, said(r))
        #expect(!r.two.state.microphoneOn)
        try await finish(r, from: from)
    }

    @Test("the battery of the one worn dies, and the other is put on")
    func batteryDies() async throws {
        let r = try await day()
        let from = r.now
        try r.one.goesOutOfReach()
        try await r.pass(2 * Self.minute, step: 1_000)
        #expect(r.inUse == .first, said(r))
        #expect(!r.two.state.microphoneOn, "nobody has touched it")
        try r.two.say("B")
        try r.two.say("M 1")
        try await r.pass(atMost: 4 * Self.minute) { r.inUse == Self.w2 }
        try await r.pass(10 * Self.minute, step: 2_000)
        // It was only out of reach after all, and lies where it was. What it heard comes in.
        try r.one.say("M 0")
        try r.one.comesIntoReach()
        try await r.pass(6 * Self.minute, step: 1_000)
        #expect(r.inUse == Self.w2, said(r))
        #expect(!r.one.state.microphoneOn)
        try await finish(r, from: from)
    }

    @Test("changed while the phone lets the watch hold its audio, with the phone in a pocket")
    func whileHolding() async throws {
        let r = try await day()
        let from = r.now
        r.hold(DeliveryHold(seconds: DeliveryHold.backgroundOnBatterySeconds, reason: "test"))
        try await r.pass(12 * Self.minute, step: 1_000)
        try r.one.say("M 0")
        try r.two.say("B")
        try r.two.say("M 1")
        try await r.pass(atMost: 7 * Self.minute) { r.inUse == Self.w2 && !r.one.state.microphoneOn }
        try await r.pass(15 * Self.minute, step: 1_000)
        r.hold(.live)
        try await r.pass(Self.minute)
        try await finish(r, from: from)
    }

    @Test("a watch that kept an hour of audio sends it all at once when it is back, hold or not")
    func longAbsence() async throws {
        let r = try await day()
        let from = r.now
        r.hold(DeliveryHold(seconds: DeliveryHold.backgroundOnBatterySeconds, reason: "test"))
        try await r.pass(Self.minute)
        try r.one.goesOutOfReach()
        try await r.pass(60 * Self.minute, step: 4_000)
        let before = await r.audio().stored.count
        try r.one.comesIntoReach()
        try await r.pass(4 * Self.minute, step: 250)
        let after = await r.audio().stored.count
        // Nothing waited for the five minutes the watch may hold what it hears from here on.
        #expect(after - before > 60_000, "only \(after - before) frames came")
        r.hold(.live)
        try await r.pass(16 * Self.minute, step: 1_000)
        #expect(r.inUse == .first, said(r))
        try await finish(r, from: from)
    }
}
#endif
