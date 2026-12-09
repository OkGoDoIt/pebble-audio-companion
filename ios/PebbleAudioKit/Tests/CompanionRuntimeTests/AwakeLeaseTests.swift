import Foundation
import Testing

@testable import CompanionRuntime

@Suite struct AwakeLeaseTests {

    private final class Now: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: Int64 = 1_000
        var value: Int64 { lock.withLock { ms } }
        func advance(_ by: Int64) { lock.withLock { ms += by } }
    }

    @Test func workInFlightHoldsTheLeaseAndLettingGoIsAutomatic() {
        let now = Now()
        let lease = AwakeLease(nowMs: { now.value })
        #expect(!lease.isHeld)

        lease.extend(byMs: 10_000)
        now.advance(9_999)
        #expect(lease.isHeld)

        // Nobody has to remember to release it: work that hangs costs seconds, not the day.
        now.advance(1)
        #expect(!lease.isHeld)
    }

    @Test func aShorterExtensionNeverCutsALongerOneShort() {
        let now = Now()
        let lease = AwakeLease(nowMs: { now.value })
        lease.extend(byMs: 30_000)
        lease.extend(byMs: 10_000)
        now.advance(20_000)
        #expect(lease.isHeld)
    }
}

@Suite struct MuseRetryPaceTests {

    /// 242 links in eight days opened and ended at once. Each was retried five seconds later,
    /// because opening was what reset the wait.
    @Test func aLinkThatKeepsEndingAtOnceIsRetriedMoreAndMoreSlowly() {
        var pace = MuseRetryPace()
        let waits = (0..<6).map { _ in pace.wait(afterLinkLasted: .seconds(2)) }
        #expect(waits == [.seconds(5), .seconds(15), .seconds(45), .seconds(135),
                          .seconds(300), .seconds(300)])
    }

    @Test func aLinkThatHeldIsRetriedPromptly() {
        var pace = MuseRetryPace()
        for _ in 0..<5 { _ = pace.wait(afterLinkLasted: .seconds(2)) }
        #expect(pace.wait(afterLinkLasted: .seconds(3_600)) == .seconds(5))
    }
}
