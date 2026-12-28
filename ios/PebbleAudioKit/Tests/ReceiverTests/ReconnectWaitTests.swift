import Testing

@testable import Receiver

@Suite
struct ReconnectWaitTests {
    private func waits(_ wait: inout ReconnectWait, _ count: Int, connected: Bool = false) -> [Int64] {
        (0..<count).map { _ in wait.next(connected: connected) / 1_000 }
    }

    /// iOS stops the app about ten seconds after the last thing it heard, and the timer with it.
    @Test("the watch in use is asked for again before iOS stops the app, however often it fails")
    func inUse() {
        var wait = ReconnectWait()
        #expect(waits(&wait, 6) == [2, 4, 8, 8, 8, 8])
        #expect((0..<1_000).allSatisfy { _ in wait.next(connected: false) < 10_000 })
    }

    @Test("one that is not in use is asked for less and less")
    func notInUse() {
        var wait = ReconnectWait()
        wait.isIdle = true
        #expect(waits(&wait, 8) == [2, 4, 8, 16, 32, 64, 120, 120])
    }

    @Test("a watch that connects and then fails is asked for less and less")
    func connectedAndFailed() {
        var wait = ReconnectWait()
        #expect(waits(&wait, 8, connected: true) == [2, 4, 8, 16, 32, 64, 120, 120])
        #expect(waits(&wait, 2) == [8, 8])
    }

    @Test("a connection that worked starts it over")
    func startsOver() {
        var wait = ReconnectWait()
        wait.isIdle = true
        _ = waits(&wait, 8)
        wait.startOver()
        #expect(waits(&wait, 3) == [2, 4, 8])
    }
}
