import SegmentStore
import WireProtocol

/// What one watch has shown of being used, in this phone's time.
///
/// All of it comes from what the watch says about itself (`WatchPresence`), which it does when it is
/// asked and when something changes. It says how long ago things were, so the watches' own clocks
/// do not matter. What it has not said is unknown, never "no".
struct SignsOfUse: Equatable, Sendable {
    /// Its firmware can say whether it is used.
    var canTell = false
    /// Since when it has been out of reach, or nil while it is in reach.
    var awaySinceMs: Int64?
    /// When it first and last said anything.
    private(set) var firstToldAtMs: Int64?
    private(set) var toldAtMs: Int64?
    private(set) var isOnCharger = false
    /// When it was last put on its charger or taken off it.
    private(set) var chargerAtMs: Int64?
    private(set) var buttonAtMs: Int64?
    /// It is moving and has been for more than a moment. It stays so until it has lain still for
    /// three minutes.
    private(set) var isMoving = false
    /// The last time it moved at all. A single bump counts.
    private(set) var movedAtMs: Int64?
    /// When it began to move the last time it did for more than a moment, and when it last moved
    /// then.
    private(set) var beganMovingAtMs: Int64?
    private(set) var wasMovingAtMs: Int64?
    /// How long it had lain still before that, or nil when that is not known.
    private(set) var layStillMs: Int64?

    /// How often the watch looks whether it moved.
    static let checkMs: Int64 = 60_000
    /// Moving this soon after a button or its charger is part of the same picking up, even when it
    /// was over too soon to count as moving.
    static let handlingMs: Int64 = 10 * 60_000

    mutating func note(_ said: WatchPresence, atMs now: Int64) {
        func when(_ secondsAgo: Int?) -> Int64? { secondsAgo.map { now - Int64($0) * 1_000 } }
        firstToldAtMs = firstToldAtMs ?? now
        toldAtMs = now
        isOnCharger = said.onExternalPower
        chargerAtMs = when(said.secondsSincePowerChange)
        buttonAtMs = when(said.secondsSinceButton)
        let moved = when(said.secondsSinceMotion)
        let moves = said.inMotion ?? false
        if moves, !isMoving, let moved {
            // Two looks in a row had to find it moved.
            let began = moved - Self.checkMs
            layStillMs = (movedAtMs ?? firstToldAtMs).map { max(0, began - $0) }
            beganMovingAtMs = began
        }
        if moves || isMoving { wasMovingAtMs = moved }
        isMoving = moves
        movedAtMs = moved
    }

    /// When it was taken off its charger, unless it is on it.
    var leftChargerAtMs: Int64? { isOnCharger ? nil : chargerAtMs }
    /// The last time a person certainly had it in hand.
    var handledAtMs: Int64? { latest(leftChargerAtMs, buttonAtMs) }
    /// The last sign that it is worn. For a watch that would take over: a bump alone is not one.
    var usedAtMs: Int64? {
        var handling: Int64?
        if let handled = handledAtMs, let moved = movedAtMs,
            moved > handled, moved - handled <= Self.handlingMs
        {
            handling = moved
        }
        return latest(handledAtMs, wasMovingAtMs, handling)
    }
    /// The last sign that it may still be worn. For the watch in use: any movement is one.
    var stirredAtMs: Int64? { latest(handledAtMs, movedAtMs) }
    /// The last time it went from lying somewhere to being used.
    var pickedUpAtMs: Int64? { latest(handledAtMs, beganMovingAtMs) }

    private func latest(_ times: Int64?...) -> Int64? { times.compactMap { $0 }.max() }
}

/// Which watch is worn, as far as the watches can tell.
///
/// The rule: another watch takes over when it shows a sign of use newer than the last one of the
/// watch in use, and that one is on its charger, gone, or has lain still for three minutes. While
/// it is not clear yet, both record.
///
/// It never goes by the watch in use alone. A quiet evening looks the same as a watch on the
/// dresser, and then the watch last worn is still the best guess.
enum WristRule {
    /// Three of the watch's looks in a row found it where it was. A little under three minutes,
    /// because the watch counts in whole seconds.
    static let stillMs: Int64 = 170_000
    static let goneMs: Int64 = 180_000
    /// A link that drops for less than this says nothing about where the watch is.
    static let briefDropMs: Int64 = 45_000
    /// By this long after another watch was picked up, one that is on the wrist has been seen to
    /// move by its own next two looks. Two, because an arm can be back where it was a minute ago.
    static let confirmMs: Int64 = 135_000
    /// Taking one watch off and putting the other on can take this long, in either order.
    static let swapMs: Int64 = 120_000
    /// A watch taken up this long before the other went on its charger was taken up instead of it.
    static let beforeChargerMs: Int64 = 5 * 60_000
    /// After this long on a table, moving means that it was put on, even to someone who asked for
    /// another watch to record.
    static let longRestMs: Int64 = 30 * 60_000
    /// What a watch said longer ago than this may no longer be so.
    static let freshMs: Int64 = 20_000

    struct InUse: Sendable {
        let id: WatchID
        let signs: SignsOfUse
        /// When the person chose it in the app, or nil when it was not chosen.
        var chosenAtMs: Int64?
    }

    enum Action: Equatable, Sendable {
        /// The watch in use records alone.
        case stay
        /// Both record, until it is clear which is worn.
        case both(WatchID)
        /// That one takes over.
        case change(WatchID)
    }

    struct Verdict: Equatable, Sendable {
        var action: Action
        /// For the log.
        var because: String
        /// When to look again even if nothing is said before.
        var lookAgainAtMs: Int64?
    }

    /// Whether this watch could take over at all, as far as is known. When none could, there is
    /// nothing to ask any watch.
    static func isCandidate(_ signs: SignsOfUse, insteadOf inUse: InUse) -> Bool {
        guard signs.canTell, signs.awaySinceMs == nil, !signs.isOnCharger,
            let used = signs.usedAtMs
        else { return false }
        guard let stirred = inUse.signs.stirredAtMs else { return true }
        return signs.isMoving || used > stirred - beforeChargerMs
    }

    static func verdict(
        inUse: InUse, others: [WatchID: SignsOfUse], both: (id: WatchID, sinceMs: Int64)?,
        nowMs now: Int64
    ) -> Verdict {
        let candidates = others.filter {
            isCandidate($0.value, insteadOf: inUse) && isAllowed($0.value, insteadOf: inUse)
        }
        // The one that records already goes on being the one in question while it can be.
        guard let (id, other) = candidates.first(where: { $0.key == both?.id })
            ?? candidates.max(by: { ($0.value.usedAtMs ?? 0) < ($1.value.usedAtMs ?? 0) }),
            let used = other.usedAtMs
        else { return Verdict(action: .stay, because: "no other watch shows a sign of use") }
        let bothSince = both?.id == id ? both?.sinceMs : nil
        let signs = inUse.signs

        if let away = signs.awaySinceMs {
            guard used > away else {
                return Verdict(action: .stay, because: "\(inUse.id) is out of reach, \(id) unused since")
            }
            let gone = now - away
            if gone >= goneMs {
                return Verdict(action: .change(id), because: "\(inUse.id) out of reach for \(s(gone)), \(id) used \(s(now - used)) ago")
            }
            guard gone >= briefDropMs || bothSince != nil else {
                return Verdict(
                    action: .stay, because: "\(inUse.id) only just out of reach",
                    lookAgainAtMs: away + briefDropMs)
            }
            return Verdict(
                action: .both(id), because: "\(inUse.id) out of reach, \(id) used since",
                lookAgainAtMs: away + goneMs)
        }

        guard signs.canTell, let told = signs.toldAtMs else {
            return Verdict(action: .stay, because: "\(inUse.id) cannot say whether it is worn")
        }
        guard now - told <= freshMs else {
            return Verdict(
                action: bothSince == nil ? .stay : .both(id), because: "\(inUse.id) did not answer",
                lookAgainAtMs: now + SignsOfUse.checkMs)
        }

        if signs.isOnCharger {
            // Never seen going on it: then it has been there at least since it was first asked.
            let since = signs.chargerAtMs ?? signs.firstToldAtMs ?? now
            let takenUpInstead = other.handledAtMs.map { $0 >= since - beforeChargerMs } ?? false
            // One on a wrist was last seen to move at its last look, which was before this.
            let isWorn = other.isMoving && now - used <= SignsOfUse.checkMs + 15_000
            guard takenUpInstead || isWorn || used > since else {
                return Verdict(
                    action: .stay, because: "\(inUse.id) on its charger, \(id) unused since",
                    lookAgainAtMs: other.isMoving ? now + SignsOfUse.checkMs : nil)
            }
            return Verdict(action: .change(id), because: "\(inUse.id) on its charger, \(id) used \(s(now - used)) ago")
        }

        // One that has not moved since it was first asked may have done so just before.
        let stirred = signs.stirredAtMs ?? signs.firstToldAtMs ?? now
        guard now - stirred >= stillMs else {
            if let pickedUp = other.pickedUpAtMs, stirred <= pickedUp + swapMs {
                return Verdict(
                    action: .both(id), because: "\(id) picked up \(s(now - pickedUp)) ago, \(inUse.id) moved \(s(now - stirred)) ago",
                    lookAgainAtMs: stirred + stillMs + 5_000)
            }
            return Verdict(
                action: .stay, because: "\(inUse.id) is in use, it moved \(s(now - stirred)) ago",
                // One that is moving says so when it comes to rest. Another has to be asked.
                lookAgainAtMs: other.isMoving && !signs.isMoving ? stirred + stillMs + 5_000 : nil)
        }

        // Both were last moved within one look of each other: they were put down together, or the
        // one on the wrist is just as still. Only what comes next can tell.
        guard used > stirred + SignsOfUse.checkMs else {
            guard other.isMoving else {
                return Verdict(action: .stay, because: "\(inUse.id) and \(id) are both still")
            }
            return Verdict(
                action: .both(id), because: "\(inUse.id) still for \(s(now - stirred)), \(id) moved \(s(now - used)) ago",
                lookAgainAtMs: now + SignsOfUse.checkMs)
        }
        let since = [other.leftChargerAtMs, other.buttonAtMs, other.beganMovingAtMs]
            .compactMap { $0 }.filter { $0 > stirred }.min() ?? stirred
        let confirmed = min(since, bothSince ?? .max) + confirmMs
        guard now >= confirmed else {
            return Verdict(
                action: .both(id), because: "\(id) just picked up, \(inUse.id) still for \(s(now - stirred))",
                lookAgainAtMs: confirmed + 1_000)
        }
        return Verdict(action: .change(id), because: "\(inUse.id) still for \(s(now - stirred)), \(id) used \(s(now - used)) ago")
    }

    /// Someone who chose a watch meant it: it goes on recording from the table while they wear the
    /// other. That ends when it is put on its charger or lost, or when the other one was clearly
    /// put on since.
    private static func isAllowed(_ other: SignsOfUse, insteadOf inUse: InUse) -> Bool {
        guard let chosen = inUse.chosenAtMs else { return true }
        if let away = inUse.signs.awaySinceMs { return away > chosen }
        if inUse.signs.isOnCharger, let since = inUse.signs.chargerAtMs, since > chosen { return true }
        if let left = other.leftChargerAtMs, left > chosen { return true }
        guard let began = other.beganMovingAtMs, let rest = other.layStillMs else { return false }
        return began > chosen && rest >= longRestMs
    }

    private static func s(_ ms: Int64) -> String { "\(ms / 1_000) s" }
}
