import SegmentStore
import WireProtocol

// Following the wrist: the watch that is put on records, without anyone saying so in the app.
//
// Each watch says what it has seen of being used, and `WristRule` says what that means. This is
// what asks them, and what acts on it.
//
// It costs nothing while there is nothing to decide. The watch in use is not asked to speak up as
// long as no other could take over: worn all day, it would wake the phone each time a hand came to
// rest. The others are, but they lie on a table and have nothing to say until someone picks one up.
extension WatchReceivers {
    struct Wrist {
        var signs: [WatchID: SignsOfUse] = [:]
        /// What each watch was asked on the connection it has now. `.once` stands for "asked, and
        /// not to speak up by itself".
        var asked: [WatchID: PresenceRequest.Mode] = [:]
        /// The watch that records along with the one in use, and since when audio of it is stored.
        var both: (id: WatchID, sinceMs: Int64, storedSinceMs: Int64?)?
        var look: Task<Void, Never>?
        /// Something was said while looking.
        var isLookDue = false
        var alarm: Task<Void, Never>?
        var last: WristRule.Action = .stay
    }

    /// How long a watch may take to answer.
    private static let answerMs: Int64 = 4_000
    private static let shortestWaitMs: Int64 = 5_000

    // --- what the watches say --------------------------------------------------------------------

    func note(_ inbound: AudioReceiverSession.PresenceInbound, of id: WatchID) {
        guard receiver(id) != nil else { return }
        switch inbound {
        case .ready(let canTell):
            wrist.asked[id] = nil
            wrist.signs[id, default: SignsOfUse()].canTell = canTell
            rows.update(id) { $0.tellsWhenWorn = canTell }
        case .said(let said, let atMs):
            guard atMs >= wrist.signs[id]?.toldAtMs ?? 0 else { return }
            wrist.signs[id, default: SignsOfUse()].note(said, atMs: atMs)
            if said.reason != .requested { log("wrist: \(id) \(Self.words(for: said))") }
            showCharging()
        }
        lookAtWrists()
    }

    /// A watch came or went.
    func noteReach(of id: WatchID) {
        guard let receiver = receiver(id) else { return }
        let isUp = Self.isUp(receiver.session.state.value)
        var signs = wrist.signs[id] ?? SignsOfUse()
        guard isUp != (signs.awaySinceMs == nil) || wrist.signs[id] == nil else { return }
        signs.awaySinceMs = isUp ? nil : clock.nowMs
        wrist.signs[id] = signs
        if !isUp {
            wrist.asked[id] = nil
            // It was put on and is gone again. The one in use must not wait for it.
            let active = registry.active.value
            if active.next == id, active.nextReason == .worn { callOffTakeover() }
        }
        lookAtWrists()
    }

    /// Only a watch that is not in use is said to be charging: nothing else keeps up with it.
    func showCharging() {
        for receiver in listed {
            let signs = wrist.signs[receiver.id]
            let isCharging = receiver.role.value == .parked && signs?.toldAtMs != nil
                ? signs?.isOnCharger : nil
            rows.update(receiver.id) { $0.isCharging = isCharging }
        }
    }

    // --- looking ---------------------------------------------------------------------------------

    /// Finds out which watch is worn, and acts on it. Safe to call whenever something changed.
    func lookAtWrists() {
        guard isStarted else { return }
        guard wrist.look == nil else {
            wrist.isLookDue = true
            return
        }
        wrist.look = Task { [weak self] in
            await self?.look()
        }
    }

    private func look() async {
        repeat {
            wrist.isLookDue = false
            await lookOnce()
        } while wrist.isLookDue && isStarted && !Task.isCancelled
        if !Task.isCancelled { wrist.look = nil }
    }

    private func lookOnce() async {
        let active = registry.active.value
        // One that is to take over already is on its way.
        guard active.next == nil, let current = receiver(active.id) else { return }
        // Switched off on the watch is a person's own no, and not for another watch to get around.
        switch current.session.state.value {
        case .denied, .revoked: return await act(on: nil)
        default: break
        }
        // One whose firmware cannot say is not guessed about, and asking the rest would tell nothing.
        // It may still be gone, and then one that can say takes over.
        let mine = wrist.signs[active.id] ?? SignsOfUse()
        let others = listed.map(\.id).filter { $0 != active.id && wrist.signs[$0]?.canTell == true }
        guard !others.isEmpty, mine.canTell || mine.awaySinceMs != nil else {
            for id in listed.map(\.id) where wrist.asked[id] == .changes { await ask(id, .stop) }
            return await act(on: nil)
        }
        if wrist.asked[active.id] == nil { await ask(active.id, .once) }
        for id in others where wrist.asked[id] != .changes { await ask(id, .changes) }

        let possible = others.filter {
            WristRule.isCandidate(wrist.signs[$0] ?? SignsOfUse(), insteadOf: inUse(active))
        }
        if !possible.isEmpty {
            for id in [active.id] + possible where !isFresh(id) { await ask(id, .once) }
        }
        guard !Task.isCancelled, isStarted, registry.active.value == active else {
            wrist.isLookDue = true
            return
        }
        let signs = wrist.signs.filter { others.contains($0.key) }
        let verdict = WristRule.verdict(
            inUse: inUse(active), others: signs,
            both: wrist.both.map { ($0.id, $0.sinceMs) }, nowMs: clock.nowMs)
        await act(on: verdict)
        // The one in use has to say when it comes to rest only while another could take over then.
        guard registry.active.value == active else { return }
        let matters = verdict.action != .stay || verdict.lookAgainAtMs != nil
            || possible.contains { wrist.signs[$0]?.isMoving == true }
        if matters != (wrist.asked[active.id] == .changes) {
            await ask(active.id, matters ? .changes : .stop)
        }
    }

    private func inUse(_ active: ActiveWatch) -> WristRule.InUse {
        WristRule.InUse(
            id: active.id, signs: wrist.signs[active.id] ?? SignsOfUse(),
            chosenAtMs: active.reason == .chosen ? active.sinceMs : nil)
    }

    private func isFresh(_ id: WatchID) -> Bool {
        guard let told = wrist.signs[id]?.toldAtMs else { return false }
        return clock.nowMs - told < WristRule.freshMs / 2
    }

    /// Asks one watch, and waits for what it has to say.
    private func ask(_ id: WatchID, _ mode: PresenceRequest.Mode) async {
        guard let receiver = receiver(id), let signs = wrist.signs[id], signs.canTell,
            signs.awaySinceMs == nil
        else { return }
        let askedAt = clock.nowMs
        guard await receiver.session.askPresence(mode) else { return }
        if mode != .once || wrist.asked[id] == nil { wrist.asked[id] = mode }
        while (wrist.signs[id]?.toldAtMs ?? 0) < askedAt, clock.nowMs - askedAt < Self.answerMs {
            do { try await clock.sleep(ms: 100) } catch { return }
        }
    }

    // --- acting on it ------------------------------------------------------------------------------

    private func act(on verdict: WristRule.Verdict?) async {
        wrist.alarm?.cancel()
        wrist.alarm = nil
        let action = verdict?.action ?? .stay
        if let verdict, action != wrist.last {
            log("wrist: \(Self.words(for: action)): \(verdict.because)")
        }
        wrist.last = action
        switch action {
        case .stay:
            await recordAlone()
        case .both(let id):
            // With recording paused or off there is nothing to miss.
            if captureIntent() == .active { await recordBoth(with: id) } else { await recordAlone() }
        case .change(let id):
            let since = wrist.both?.id == id ? wrist.both?.storedSinceMs : nil
            wrist.last = .stay
            return takeOver(id, because: .worn, sinceMs: since)
        }
        guard let at = verdict?.lookAgainAtMs else { return }
        let wait = max(Self.shortestWaitMs, at - clock.nowMs)
        let clock = clock
        wrist.alarm = Task { [weak self] in
            do { try await clock.sleep(ms: wait) } catch { return }
            await self?.lookAtWrists()
        }
    }

    private func recordBoth(with id: WatchID) async {
        guard wrist.both?.id != id else { return }
        await recordAlone()
        guard let receiver = receiver(id) else { return }
        wrist.both = (id, clock.nowMs, nil)
        alongsideId.value = id
        sync()
        showCharging()
        _ = await receiver.session.requestResume()
    }

    /// The watch in use records alone again.
    func recordAlone() async {
        guard let both = wrist.both else { return }
        wrist.both = nil
        alongsideId.value = nil
        sync()
        showCharging()
        await receiver(both.id)?.session.park()
    }

    /// Audio of the watch that records along is stored. From here on it could be the only one.
    func noteStoredAlongside(_ id: WatchID) {
        guard let both = wrist.both, both.id == id, both.storedSinceMs == nil,
            receiver(id)?.session.watchServiceState.value == Int(ServiceState.streaming.rawValue)
        else { return }
        wrist.both?.storedSinceMs = clock.nowMs
    }

    func forgetWrist(of id: WatchID) async {
        if wrist.both?.id == id { await recordAlone() }
        wrist.signs[id] = nil
        wrist.asked[id] = nil
    }

    func stopFollowingTheWrist() {
        wrist.look?.cancel()
        wrist.look = nil
        wrist.alarm?.cancel()
        wrist.alarm = nil
        wrist.both = nil
        wrist.last = .stay
        alongsideId.value = nil
        sync()
    }

    // --- the log -----------------------------------------------------------------------------------

    private static func words(for action: WristRule.Action) -> String {
        switch action {
        case .stay: "stay"
        case .both(let id): "both record, with \(id)"
        case .change(let id): "change to \(id)"
        }
    }

    private static func words(for said: WatchPresence) -> String {
        let what = switch said.reason {
        case .power: said.onExternalPower ? "put on its charger" : "off its charger"
        case .startedMoving: "moving"
        case .cameToRest: "at rest"
        case .button: "button"
        case .requested, nil: "said"
        }
        func ago(_ seconds: Int?) -> String { seconds.map { "\($0) s" } ?? "never" }
        return "\(what) (charger=\(said.onExternalPower ? 1 : 0) moving=\(said.inMotion.map { $0 ? "1" : "0" } ?? "?")"
            + " moved=\(ago(said.secondsSinceMotion)) button=\(ago(said.secondsSinceButton))"
            + " power=\(ago(said.secondsSincePowerChange)) battery=\(said.batteryPercent)%)"
    }
}
