#if os(macOS)
import Foundation
import SegmentStore
import Testing

@testable import Receiver

/// A person changing watches, rehearsed: two watches running the firmware's own recording service,
/// and the phone's own receivers, hand-over, and store.
@Suite(.enabled(if: VirtualWatch.program != nil), .serialized, .timeLimit(.minutes(2)))
struct SwapRehearsalTests {
    static let w2 = TwoWatchPhone.w2
    /// 2026-12-26 18:00 UTC.
    static let start: Int64 = 1_798_308_000_000

    final class Rehearsal {
        let phone: TwoWatchPhone
        let one: VirtualWatch
        let two: VirtualWatch
        var both: [VirtualWatch] { [one, two] }
        var now: Int64 { phone.clock.nowMs }
        private var answered: [UInt8: Int] = [:]
        /// What each watch recorded while it was in reach and not in use, by number.
        private(set) var unused: [UInt8: Set<UInt32>] = [:]

        /// Both watches in reach and set up, the first recording and the second parked.
        init() async throws {
            phone = try TwoWatchPhone()
            await phone.clock.advance(by: start)
            one = try VirtualWatch(number: 1, link: phone.links.link(.first), clockMs: start)
            two = try VirtualWatch(number: 2, link: phone.links.link(w2), clockMs: start)
            await phone.watches.start()
            for watch in both { try watch.comesIntoReach() }
            unused[2] = Set(0..<two.state.captured)
            try await pass(6_000)
            try #require(one.state.microphoneOn, "the first is not recording: \(one.log.suffix(5))")
            try #require(!two.state.microphoneOn, "the second is not parked: \(two.log.suffix(5))")
        }

        /// Lets time pass for the phone and both watches together. A question on a watch is
        /// answered with yes.
        func pass(_ ms: Int64, step: Int64 = 500) async throws {
            var left = ms
            while left > 0 {
                let now = min(step, left)
                let parked = both.filter(isParked)
                let captured = both.map(\.state.captured)
                defer {
                    for (watch, before) in zip(both, captured)
                    where before < watch.state.captured && isParked(watch)
                        && parked.contains(where: { $0 === watch })
                    {
                        unused[watch.number, default: []].formUnion(before..<watch.state.captured)
                    }
                }
                for watch in both {
                    try watch.takeWrites()
                    if watch.wantsNewLink {
                        try watch.goesOutOfReach()
                        await phone.clock.settle()
                        try watch.comesIntoReach()
                    }
                    if watch.askedForConsent > answered[watch.number, default: 0] {
                        answered[watch.number] = watch.askedForConsent
                        try watch.say("Y 1")
                    }
                    try watch.say("K \(now)")
                }
                await phone.clock.advance(by: now)
                left -= now
            }
        }

        private func isParked(_ watch: VirtualWatch) -> Bool {
            watch.linked && phone.watches.receiver(watch === one ? .first : w2)?.role.value == .parked
        }

        /// Passes time until this holds. Returns how long it took.
        @discardableResult
        func pass(atMost ms: Int64, until isTrue: () -> Bool) async throws -> Int64 {
            let began = now
            while !isTrue() {
                try #require(now - began < ms, "did not happen within \(ms) ms")
                try await pass(500)
            }
            return now - began
        }

        /// How long the watch in use may hold audio from now on. Not waited for: the watch answers
        /// only as time passes.
        func hold(_ hold: DeliveryHold) {
            phone.hold.value = hold
            let session = phone.watches.session
            Task { await session.refreshDeliveryHold() }
        }

        var inUse: WatchID { phone.registry.active.value.id }

        func audio() async -> HeardAudio { await HeardAudio(in: phone.store) }

        func expectNoHole(_ audio: HeardAudio, from: Int64, to: Int64,
                          sourceLocation: SourceLocation = #_sourceLocation) {
            let holes = audio.holes(from: from, to: to)
            #expect(
                holes.isEmpty,
                "\(holes.count) stretches in no recording, the first \(holes.first.map { "\($0.ms) ms at +\($0.from - from)" } ?? "")",
                sourceLocation: sourceLocation)
        }
    }

    @Test("a change of watch in the middle of a conversation: not a syllable is missing")
    func midConversation() async throws {
        let r = try await Rehearsal()
        let from = r.now
        try await r.pass(60_000)
        await r.phone.watches.record(from: Self.w2)
        let took = try await r.pass(atMost: 15_000) { !r.one.state.microphoneOn && r.two.state.microphoneOn }
        #expect(took <= 10_000, "both recorded for \(took) ms")
        #expect(r.inUse == Self.w2)
        try await r.pass(60_000)
        await r.phone.watches.record(from: .first)
        try await r.pass(atMost: 15_000) { r.one.state.microphoneOn && !r.two.state.microphoneOn }
        try await r.pass(60_000)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        audio.expectBothMicrophones(from: r.both)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }

    @Test("changed while the phone lets the watch hold its audio: what was held still comes")
    func whileHolding() async throws {
        let r = try await Rehearsal()
        let from = r.now
        r.hold(DeliveryHold(seconds: DeliveryHold.savingPowerSeconds, reason: "test"))
        try await r.pass(8 * 60_000)
        await r.phone.watches.record(from: Self.w2)
        try await r.pass(atMost: 15_000) { !r.one.state.microphoneOn && r.two.state.microphoneOn }
        let changedAt = r.now
        try await r.pass(3 * 60_000)
        r.hold(.live)
        try await r.pass(60_000)
        #expect(r.now > changedAt)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        audio.expectBothMicrophones(from: r.both)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }

    @Test("the new watch is out of reach: the old one records until it is back")
    func newWatchAway() async throws {
        let r = try await Rehearsal()
        let from = r.now
        try r.two.goesOutOfReach()
        try await r.pass(5_000)
        await r.phone.watches.record(from: Self.w2)
        try await r.pass(5 * 60_000, step: 1_000)
        #expect(r.one.state.microphoneOn)
        #expect(!r.two.state.microphoneOn)
        #expect(r.inUse == .first)
        try r.two.comesIntoReach()
        try await r.pass(atMost: 20_000) { !r.one.state.microphoneOn && r.two.state.microphoneOn }
        try await r.pass(30_000)
        #expect(r.inUse == Self.w2)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }

    @Test("the old watch is out of reach: it records on by itself, and stops once it is back")
    func oldWatchAway() async throws {
        let r = try await Rehearsal()
        let from = r.now
        try await r.pass(30_000)
        try r.one.goesOutOfReach()
        await r.phone.watches.record(from: Self.w2)
        try await r.pass(atMost: 15_000) { r.two.state.microphoneOn }
        try await r.pass(20 * 60_000, step: 1_000)
        #expect(r.inUse == Self.w2)
        try r.one.comesIntoReach()
        try await r.pass(atMost: 20_000) { !r.one.state.microphoneOn }
        // Twenty minutes come at about five times the speed they were spoken at.
        try await r.pass(8 * 60_000, step: 1_000)
        #expect(r.two.state.microphoneOn)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }

    @Test("the watch in use dies, and the other takes over: only what it had not sent is gone")
    func diesMidConversation() async throws {
        let r = try await Rehearsal()
        let from = r.now
        try await r.pass(60_000)
        let heard = r.one.state.captured
        try r.one.restarts(offForMs: 0)
        let diedAt = r.now
        await r.phone.watches.record(from: Self.w2)
        try await r.pass(atMost: 15_000) { r.two.state.microphoneOn }
        let tookOverAt = r.now
        try await r.pass(60_000)
        #expect(r.inUse == Self.w2)
        let audio = await r.audio()
        let missing = heard - UInt32(audio.numbers(of: 1).filter { $0 < heard }.count)
        #expect(missing <= 100, "\(missing) frames from before it died are missing")
        r.expectNoHole(audio, from: from, to: diedAt - 2_000)
        r.expectNoHole(audio, from: tookOverAt, to: r.now - 2_500)
    }

    @Test("a parked watch records nothing all day, in reach or left at home, and none of it is loss")
    func parkedAllDay() async throws {
        let r = try await Rehearsal()
        try await r.pass(10_000)
        let before = r.two.state.captured
        try await r.pass(60 * 60_000, step: 5_000)
        #expect(r.two.state.captured == before)
        // Left at home: with nobody to tell it, its microphone has to stay off by itself.
        try r.two.goesOutOfReach()
        try await r.pass(2 * 60 * 60_000, step: 5_000)
        #expect(r.two.state.captured == before)
        try r.two.comesIntoReach()
        try await r.pass(60_000)
        #expect(!r.two.state.microphoneOn)
        let stub = r.two.state.captured - before
        #expect(stub <= 150, "it recorded \(stub * 20) ms before it was parked again")
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        // But for the frame it takes the watch in use to start again with both microphones.
        #expect((audio.lostMs[1] ?? 0) <= 20)
    }

    @Test("a watch put away at the edge of reach leaves no recordings, and is itself again once worn")
    func edgeOfReach() async throws {
        let r = try await Rehearsal()
        try await r.pass(30_000)
        await r.phone.watches.record(from: Self.w2)
        try await r.pass(atMost: 15_000) { !r.one.state.microphoneOn && r.two.state.microphoneOn }
        try await r.pass(20_000)
        let before = await r.phone.recordings(.first).map(\.frameCount)
        let capturedBefore = r.one.state.captured
        for visit in 0..<8 {
            try r.one.goesOutOfReach()
            try await r.pass(11 * 60_000, step: 5_000)
            try r.one.comesIntoReach()
            // Some connections are gone again before the app has said a word, and then it records
            // until the next one. A watch that cannot say that nobody touched it would have that kept.
            try await r.pass([20_000, r.one.tellsWhenUsed ? 1_000 : 3_000, 40_000, 6_000][visit % 4])
        }
        #expect(r.one.state.captured > capturedBefore, "nothing was tried")
        #expect(await r.phone.recordings(.first).map(\.frameCount) == before)

        try await r.pass(2_000)
        let from = r.now
        var unused = r.unused
        unused[1, default: []].formUnion(capturedBefore..<r.one.state.captured)
        await r.phone.watches.record(from: .first)
        try await r.pass(atMost: 15_000) { r.one.state.microphoneOn && !r.two.state.microphoneOn }
        try await r.pass(60_000)
        #expect(await r.phone.recordings(.first).count == before.count + 1)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: unused)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
        // From when it was last heard until it was chosen, the other one recorded.
        #expect((audio.lostMs[1] ?? 0) <= 9_000)
        #expect(await r.phone.recordings(.first).last.map { r.now - $0.receivedAtMs <= 75_000 } == true)
    }

    @Test("a change of mind before the new watch has begun leaves the first one recording")
    func changeOfMind() async throws {
        let r = try await Rehearsal()
        let from = r.now
        try await r.pass(20_000)
        for _ in 0..<3 {
            await r.phone.watches.record(from: Self.w2)
            await r.phone.watches.record(from: .first)
            try await r.pass(500)
        }
        try await r.pass(20_000)
        #expect(r.inUse == .first)
        #expect(r.one.state.microphoneOn)
        #expect(!r.two.state.microphoneOn)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }

    @Test("a quiet room does not hold a change up")
    func quietRoom() async throws {
        let r = try await Rehearsal()
        try await r.pass(10_000)
        for watch in r.both { try watch.say("A 0") }
        try await r.pass(20_000)
        await r.phone.watches.record(from: Self.w2)
        try await r.pass(atMost: 25_000) { !r.one.state.microphoneOn && r.two.state.microphoneOn }
        #expect(r.inUse == Self.w2)
        let spokeAt = r.now
        for watch in r.both { try watch.say("A 500") }
        try await r.pass(30_000)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        r.expectNoHole(audio, from: spokeAt, to: r.now - 2_500)
    }

    @Test("links that keep dropping during a change lose nothing")
    func dropsDuringTheChange() async throws {
        let r = try await Rehearsal()
        let from = r.now
        for round in 0..<6 {
            let next: WatchID = round.isMultiple(of: 2) ? Self.w2 : .first
            let (old, new) = round.isMultiple(of: 2) ? (r.one, r.two) : (r.two, r.one)
            try await r.pass(15_000)
            await r.phone.watches.record(from: next)
            try await r.pass(Int64(round) * 500 + 500)
            try new.goesOutOfReach()
            try await r.pass(3_000)
            try old.goesOutOfReach()
            try await r.pass(4_000)
            try new.comesIntoReach()
            try await r.pass(2_000)
            try old.comesIntoReach()
            try await r.pass(atMost: 30_000) { !old.state.microphoneOn && new.state.microphoneOn }
            #expect(r.inUse == next)
        }
        try await r.pass(60_000)
        let audio = await r.audio()
        audio.expectAll(from: r.both, unused: r.unused)
        r.expectNoHole(audio, from: from, to: r.now - 2_500)
    }
}
#endif
