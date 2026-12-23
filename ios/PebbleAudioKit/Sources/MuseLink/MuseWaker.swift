import Foundation

/// Wakes the account's Muse, and remembers when it may be asked again.
///
/// Muse runs on a machine of its own that Meta suspends when nothing uses it. A suspended one is
/// still listed by `/fetch_vms`, but the connection to it is refused with a 502 until something
/// asks the API to wake it; the Muse app does that before it connects. This follows the rules of
/// Meta's own gadgets (muse-gadget-sdk #715 and `linux/AGENTS.md`): at most one wake every 30 s,
/// ten minutes' hold after a refusal, and whatever wait the API asks for when it limits us. No
/// answer here says anything about the device token; only `/fetch_vms` does.
public actor MuseWaker {
    static let interval: TimeInterval = 30
    static let refusedHold: TimeInterval = 600
    static let longestHold: TimeInterval = 3600

    private let api: MuseDeviceAPI
    private let now: @Sendable () -> Date
    private var nextWake = Date.distantPast
    /// Set by the API's answer, per VM: until then asking again would change nothing.
    private var holds: [String: Date] = [:]
    private var limitedWait: TimeInterval = 0

    public init(api: MuseDeviceAPI, now: @escaping @Sendable () -> Date = { Date() }) {
        self.api = api
        self.now = now
    }

    /// Asks for `vm` to be woken, unless it was just asked. False when it can't be woken now, so
    /// waiting for it is pointless.
    func wake(
        _ vm: MuseVM, accessToken: String, apiRoot: URL, trace: (@Sendable (String) -> Void)?
    ) async -> Bool {
        let id = vm.linkVMID
        if let until = holds[id], now() < until { return false }
        guard now() >= nextWake else { return true }
        nextWake = now().addingTimeInterval(Self.interval)
        let answer = await api.wakeVM(id: id, accessToken: accessToken, apiRoot: apiRoot)
        trace?("asked Muse to wake: \(answer.status.map { "HTTP \($0)" } ?? "no answer")")
        switch answer.status {
        case 401, 403, 404:
            limitedWait = 0
            holds[id] = now().addingTimeInterval(Self.refusedHold)
            return false
        case 429, 503 where answer.retryAfter != nil:
            limitedWait = answer.retryAfter ?? max(limitedWait, Self.interval) * 2
            limitedWait = min(max(limitedWait, Self.interval), Self.longestHold)
            holds[id] = now().addingTimeInterval(limitedWait)
            return false
        case let status? where (200..<300).contains(status):
            limitedWait = 0
            holds[id] = nil
            return true
        default:
            // No answer, or the API's own trouble: it may have gone through, and the next
            // connection tells.
            return true
        }
    }
}
