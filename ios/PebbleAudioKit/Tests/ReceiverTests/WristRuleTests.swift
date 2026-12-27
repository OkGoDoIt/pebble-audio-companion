import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

/// Which watch is worn, by the signs each has shown. Times are minutes ago unless they say
/// otherwise, and the rule is asked at minute 1,000.
@Suite struct WristRuleTests {
    private let w2 = WatchID(rawValue: "w2")
    private let now: Int64 = 1_000 * 60_000

    /// A watch as it describes itself at this moment.
    private func says(
        charger: Bool = false, moving: Bool? = false, moved: Double? = nil, button: Double? = nil,
        power: Double? = nil
    ) -> WatchPresence {
        func age(_ minutes: Double?) -> UInt32 { minutes.map { UInt32($0 * 60) } ?? WatchPresence.never }
        return WatchPresence(
            reasonRaw: 0,
            flags: (charger ? WatchPresence.flagExternalPower : 0)
                | (moving == nil ? 0 : WatchPresence.flagMotionKnown)
                | (moving == true ? WatchPresence.flagInMotion : 0),
            hwPlatform: 0, batteryPercent: 80, motionAge: age(moved), buttonAge: age(button),
            powerChangeAge: age(power))
    }

    /// Everything it said, each at its time (minutes ago).
    private func signs(
        away: Double? = nil, canTell: Bool = true, _ said: (Double, WatchPresence)...
    ) -> SignsOfUse {
        var signs = SignsOfUse()
        signs.canTell = canTell
        for (ago, said) in said { signs.note(said, atMs: now - Int64(ago * 60_000)) }
        signs.awaySinceMs = away.map { now - Int64($0 * 60_000) }
        return signs
    }

    private func action(
        _ first: SignsOfUse, _ second: SignsOfUse, chosen: Double? = nil, both: Double? = nil
    ) -> WristRule.Action {
        verdict(first, second, chosen: chosen, both: both).action
    }

    private func verdict(
        _ first: SignsOfUse, _ second: SignsOfUse, chosen: Double? = nil, both: Double? = nil
    ) -> WristRule.Verdict {
        WristRule.verdict(
            inUse: .init(id: .first, signs: first, chosenAtMs: chosen.map { now - Int64($0 * 60_000) }),
            others: [w2: second], both: both.map { (w2, now - Int64($0 * 60_000)) }, nowMs: now)
    }

    private var worn: SignsOfUse { signs((60, says(moved: 0.5)), (0, says(moving: true, moved: 0.3))) }

    // --- the table ------------------------------------------------------------------------------

    @Test("one onto its charger, the other off its own: at once, in either order")
    func chargers() {
        let off = signs((60, says(charger: true)), (0, says(moved: 0.2, power: 0.5)))
        #expect(action(signs((0, says(charger: true, moved: 0.1, power: 0.1))), off) == .change(w2))
        let since = signs((60, says(charger: true)), (0, says(moved: 0.1, power: 0.1)))
        #expect(action(signs((0, says(charger: true, moved: 2, power: 2))), since) == .change(w2))
        // Off its charger, a few minutes with both in hand, and only then the other one on.
        let slow = signs((60, says(charger: true)), (0, says(moved: 1, power: 4)))
        #expect(action(signs((0, says(charger: true, moved: 0.1, power: 0.1))), slow) == .change(w2))
    }

    @Test("one left on the dresser, the other put on: both, until the first has been still three minutes")
    func dresser() {
        let putOn = signs((60, says()), (0, says(moving: true, moved: 0.2, button: 1.5)))
        #expect(action(signs((0, says(moved: 1.5))), putOn) == .both(w2))
        #expect(action(signs((0, says(moved: 2.5))), putOn, both: 1.4) == .both(w2))
        let later = signs((60, says()), (0, says(moving: true, moved: 0.2, button: 3.5)))
        #expect(action(signs((0, says(moved: 3))), later, both: 3.4) == .change(w2))
    }

    @Test("the other one in a bag moves too: the one worn stays, and both record only briefly")
    func bag() {
        let justMoving = signs((60, says(moved: 90)), (0, says(moving: true, moved: 0.1)))
        #expect(action(worn, justMoving) == .both(w2))
        let forALongTime = signs((60, says(moved: 90)), (10, says(moving: true, moved: 10)), (0, says(moving: true, moved: 0.1)))
        #expect(action(worn, forALongTime, both: 9) == .stay)
        #expect(action(signs((0, says(moved: 2.5))), forALongTime) == .stay)
    }

    @Test("buttons pressed on the other one: the one worn stays")
    func buttons() {
        let pressed = signs((60, says(moved: 90)), (0, says(moved: 4, button: 4)))
        #expect(action(worn, pressed, both: 4) == .stay)
        // In bed, not moving much. The hand that pressed it did move the one on the wrist.
        let still = signs((0, says(moved: 3.2)))
        #expect(action(still, signs((60, says()), (0, says(moved: 3.6, button: 4))), both: 4) == .stay)
    }

    @Test("both off, or both on their chargers: the last one worn")
    func bothOff() {
        let since = signs((60, says(moving: true, moved: 60)), (0, says(moved: 300)))
        #expect(action(since, signs((0, says(moved: 400, button: 500)))) == .stay)
        #expect(
            action(signs((0, says(charger: true, moved: 10, power: 10))),
                   signs((0, says(charger: true, moved: 1, power: 1)))) == .stay)
        #expect(
            action(signs((0, says(charger: true, moved: 10, power: 10))),
                   signs((0, says(moved: 200, button: 200)))) == .stay)
    }

    @Test("asleep and still, with the other one on the dresser: the one worn")
    func asleep() {
        #expect(action(signs((0, says(moved: 47))), signs((0, says(moved: 300)))) == .stay)
        // Someone bumped the dresser once.
        #expect(action(signs((0, says(moved: 47))), signs((60, says(moved: 240)), (0, says(moved: 2)))) == .stay)
    }

    @Test("the one worn is out of reach: the other takes over only on a sign of use since")
    func outOfReach() {
        let lost = signs(away: 20, (20.1, says(moving: true, moved: 20.2)))
        #expect(action(lost, signs((0, says(moved: 300)))) == .stay)
        #expect(action(lost, signs((60, says(moved: 300)), (0, says(moving: true, moved: 0.2)))) == .change(w2))
        #expect(action(lost, signs((0, says(moved: 0.2, button: 1)))) == .change(w2))
        // It was used before, not since.
        #expect(action(lost, signs((0, says(moved: 21, button: 22)))) == .stay)
    }

    @Test("a short drop of the link says nothing, and a longer one lets both record first")
    func shortDrop() {
        let moving = signs((60, says(moved: 90)), (10, says(moving: true, moved: 10)), (0, says(moving: true, moved: 0.1)))
        let dropped = verdict(signs(away: 0.4, (0.5, says(moving: true, moved: 0.6))), moving)
        #expect(dropped.action == .stay)
        #expect(dropped.lookAgainAtMs != nil)
        #expect(action(signs(away: 1, (1.1, says(moving: true, moved: 1.2))), moving) == .both(w2))
        #expect(action(signs(away: 3, (3.1, says(moving: true, moved: 3.2))), moving) == .change(w2))
    }

    @Test("a watch chosen in the app records from the table while the other one is worn")
    func chosen() {
        let table = signs((0, says(moved: 20)))
        // Worn since before the choice, with an ordinary still spell in between.
        let wrist = signs((60, says(moved: 61)), (40, says(moving: true, moved: 40)), (12, says(moved: 15)), (0, says(moving: true, moved: 0.2)))
        #expect(action(table, wrist, chosen: 20) == .stay)
        #expect(action(table, wrist, both: 3) == .change(w2), "without the choice")
        #expect(action(table, signs((0, says(moved: 0.2, button: 5))), chosen: 20) == .stay)
        // On the charger all along: that is where the person wants it to record from.
        #expect(action(signs((0, says(charger: true, moved: 300, power: 300))), wrist, chosen: 20) == .stay)
    }

    @Test("a choice ends when that watch goes on its charger or is lost, or the other is clearly put on")
    func choiceEnds() {
        let wrist = signs((60, says(moved: 61)), (40, says(moving: true, moved: 40)), (0, says(moving: true, moved: 0.2)))
        #expect(action(signs((0, says(charger: true, moved: 2, power: 2))), wrist, chosen: 20) == .change(w2))
        #expect(action(signs(away: 5, (6, says(moved: 20))), wrist, chosen: 20) == .change(w2))
        let table = signs((0, says(moved: 20)))
        #expect(action(table, signs((60, says(charger: true)), (0, says(moving: true, moved: 0.2, power: 4))), chosen: 20) == .change(w2))
        let rested = signs((60, says(moved: 61)), (0, says(moving: true, moved: 0.2)))
        #expect(action(table, rested, chosen: 20, both: 3) == .change(w2))
    }

    // --- what it must not trust -------------------------------------------------------------------

    @Test("firmware that cannot say is never guessed about")
    func olderFirmware() {
        let putOn = signs((60, says()), (0, says(moving: true, moved: 0.2, button: 4)))
        #expect(action(signs(canTell: false), putOn) == .stay)
        #expect(action(signs((0, says(moved: 20))), signs(canTell: false)) == .stay)
        // But when it is gone, it is gone.
        #expect(action(signs(away: 5, canTell: false), putOn) == .change(w2))
    }

    @Test("an answer that did not come changes nothing, and is asked for again")
    func noAnswer() {
        let putOn = signs((60, says()), (0, says(moving: true, moved: 0.2, button: 4)))
        let old = verdict(signs((3, says(moved: 20))), putOn)
        #expect(old.action == .stay)
        #expect(old.lookAgainAtMs != nil)
        #expect(action(signs((3, says(moved: 20))), putOn, both: 2) == .both(w2))
    }

    @Test("a watch that just started looking has not been still since for ever")
    func justStarted() {
        let putOn = signs((0, says(moved: 0.2, button: 0.5)))
        #expect(action(signs((1, says(moving: nil)), (0, says())), putOn) == .both(w2))
        #expect(action(signs((200, says(moving: nil)), (0, says())), putOn, both: 3) == .change(w2))
        #expect(action(signs((200, says(charger: true)), (0, says(charger: true))), signs((0, says(moved: 300, button: 300)))) == .stay)
    }

    @Test("both put down at the same moment: neither takes over from the other")
    func putDownTogether() {
        for (first, second) in [(3.0, 2.9), (3.0, 3.1), (3.5, 2.8)] {
            let other = signs((60, says(moving: true, moved: 60)), (0, says(moved: second)))
            #expect(action(signs((0, says(moved: first))), other) == .stay)
        }
        // The other has not come to rest yet, so it is asked again.
        let stirring = signs((60, says(moving: true, moved: 60)), (0, says(moving: true, moved: 2.4)))
        let verdict = verdict(signs((0, says(moved: 3))), stirring)
        #expect(verdict.action == .both(w2))
        #expect(verdict.lookAgainAtMs == now + 60_000)
    }

    @Test("whoever is asked again has a time to be asked at, in the future")
    func looksAgain() {
        for moved in stride(from: 0.0, through: 6, by: 0.25) {
            for button in stride(from: 0.0, through: 6, by: 0.5) {
                let verdict = verdict(signs((0, says(moved: moved))), signs((60, says()), (0, says(moved: button, button: button))))
                if case .both = verdict.action { #expect(verdict.lookAgainAtMs != nil) }
                if let at = verdict.lookAgainAtMs { #expect(at > now, "\(verdict)") }
            }
        }
    }
}
