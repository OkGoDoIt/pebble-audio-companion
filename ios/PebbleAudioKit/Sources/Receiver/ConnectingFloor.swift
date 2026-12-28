/// A floor under `.connecting`: while a link is on its way, this asks for the connect again every
/// so often, so that connecting can never be where it stays for good.
///
/// Core Bluetooth never lets a pending connect expire, so asking again is not what brings a watch
/// back. It is there for the one that got stuck. For the watch in use that is worth trying every
/// half minute. One that is not in use can be at the edge of reach for days, so for that one the
/// wait doubles each time, up to ten minutes.
///
/// Used only on the queue its link lives on, which is also where `after` has to call back.
final class ConnectingFloor: @unchecked Sendable {
    enum Outcome { case askedAgain, notYet, over }

    /// Comfortably longer than a healthy connect, discovery, and subscription, so it never fires in
    /// normal use. It was 90 s, which was far too long to wait for a pending connect that is stuck.
    static let shortestMs: Int64 = 30_000
    static let longestMs: Int64 = 600_000

    private let after: (Int64, @escaping @Sendable () -> Void) -> Void
    /// Asks again, given how long it has waited since the last time.
    private let askAgain: (Int64) -> Outcome
    private var isIdle = false
    private var waitMs = ConnectingFloor.shortestMs
    /// Counts up with each timer, so that only the last one does anything.
    private var timer = 0
    private var isRunning = false

    init(
        after: @escaping (Int64, @escaping @Sendable () -> Void) -> Void,
        askAgain: @escaping (Int64) -> Outcome
    ) {
        self.after = after
        self.askAgain = askAgain
    }

    /// An attempt begins, or got a step further.
    func start() {
        isRunning = true
        waitMs = Self.shortestMs
        arm()
    }

    /// Whether the watch is one that is not in use. One that comes to be used is not kept waiting
    /// for what is left of ten minutes.
    func setIdle(_ isIdle: Bool) {
        guard isIdle != self.isIdle else { return }
        self.isIdle = isIdle
        guard !isIdle, isRunning, waitMs > Self.shortestMs else { return }
        waitMs = Self.shortestMs
        due()
    }

    private func arm() {
        timer += 1
        let armed = timer
        after(waitMs) { [weak self] in
            guard let self, self.isRunning, armed == self.timer else { return }
            self.due()
        }
    }

    private func due() {
        switch askAgain(waitMs) {
        case .askedAgain: waitMs = isIdle ? min(waitMs * 2, Self.longestMs) : Self.shortestMs
        case .notYet: break
        case .over:
            isRunning = false
            return
        }
        arm()
    }
}
