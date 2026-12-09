import Foundation

/// "Stay awake a little longer": a deadline that short work in flight keeps pushing forward.
///
/// A backgrounded app runs for about ten seconds after each Bluetooth event and is then
/// suspended, which is what lets the phone sleep beside a quiet watch. A few things must not be
/// cut off that way: a question to Muse whose answer is on its way, a recording being sent. They
/// extend this lease, and while it is held the receiver keeps its five-second ping going, whose
/// acknowledgements are what keep the app running (`AudioReceiverSession.stayAwake`).
///
/// It is a lease and not a switch on purpose: work that hangs or forgets to let go keeps the
/// phone awake for seconds, not for the rest of the day.
public final class AwakeLease: @unchecked Sendable {
    private let lock = NSLock()
    private let nowMs: @Sendable () -> Int64
    private var untilMs: Int64 = 0

    public init(
        nowMs: @escaping @Sendable () -> Int64 = {
            Int64(ProcessInfo.processInfo.systemUptime * 1000)
        }
    ) {
        self.nowMs = nowMs
    }

    /// Holds the lease for at least `ms` from now. Never shortens it.
    public func extend(byMs ms: Int64 = 10_000) {
        let until = nowMs() + ms
        lock.withLock { untilMs = max(untilMs, until) }
    }

    public var isHeld: Bool {
        let now = nowMs()
        return lock.withLock { now < untilMs }
    }
}
