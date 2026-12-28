/// How long to wait before asking for a watch again after a connection to it failed.
///
/// The wait is kept by a timer in this app, and iOS stops the app about ten seconds after the last
/// thing it heard over Bluetooth. A watch at the edge of reach answers and then fails to connect, and
/// after a failed attempt nothing is left with iOS that could wake the app: a wait that outlasts
/// those ten seconds lasts until something else does. On 2026-12-27 one of 16 s took twenty minutes,
/// with the watch's store of audio nearly full. So the watch in use never waits longer than
/// `longestInUseMs`; once it is asked for, iOS keeps asking, whether the app runs or not.
///
/// Where the watch is still connected and something after that failed, its disconnect wakes the app,
/// and each attempt costs the watch far more. That wait goes on doubling, as does the one for a watch that
/// is not in use, which can lie at the edge of reach for days.
struct ReconnectWait {
    static let shortestMs: Int64 = 2_000
    static let longestInUseMs: Int64 = 8_000
    static let longestMs: Int64 = 120_000

    var isIdle = false
    private var nextMs = ReconnectWait.shortestMs

    /// The wait after one more failure. `connected` is whether the watch still is.
    mutating func next(connected: Bool) -> Int64 {
        let longest = connected || isIdle ? Self.longestMs : Self.longestInUseMs
        let wait = min(nextMs, longest)
        nextMs = min(wait * 2, Self.longestMs)
        return wait
    }

    mutating func startOver() {
        nextMs = Self.shortestMs
    }
}
