import Foundation
import Testing

@testable import SearchKit

#if canImport(CoreSpotlight)
    import CoreSpotlight
#endif

// After the phone restarted on 2026-11-27 and 11-28, Core Spotlight did not answer for half an
// hour, and the pipeline sat in `donate` and `recap` until the watchdog gave up on each pass.
// These pin the bound: an answer comes back, silence ends at the limit without waiting for the
// call, a cancelled caller returns at once, and the indexer stops asking for a while after a
// timeout. Judged by order (what had finished when the call returned), not by a stopwatch.

/// A flag set when a simulated Spotlight call finally returns.
private final class Finished: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Suite struct SpotlightCallBoundTests {
    @Test func anAnswerComesBack() async throws {
        let value = try await SpotlightCallBound.run("a test", seconds: 30) { 42 }
        #expect(value == 42)
    }

    @Test func anErrorComesBack() async {
        struct Refused: Error {}
        await #expect(throws: Refused.self) {
            try await SpotlightCallBound.run("a test", seconds: 30) { throw Refused() }
        }
    }

    /// The call ignores cancellation, as a completion handler that never fires does.
    @Test func silenceEndsAtTheLimitWithoutWaitingForTheCall() async {
        let finished = Finished()
        await #expect(throws: SpotlightCallBound.TimedOut.self) {
            try await SpotlightCallBound.run("a test", seconds: 0.2) {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                finished.set()
            }
        }
        #expect(!finished.isSet, "returned while the call was still out")
    }

    /// The watchdog cancels a wedged pass; the pass must actually stop, not linger beside the new
    /// loop (11-28: "the old pass has not stopped; starting a new loop beside it", three times).
    @Test func aCancelledCallerReturnsAtOnce() async {
        let finished = Finished()
        let caller = Task {
            try await SpotlightCallBound.run("a test", seconds: 60) {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                finished.set()
            }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        caller.cancel()
        let result = await caller.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(!finished.isSet)
    }

    #if canImport(CoreSpotlight)
        /// An index whose completion handlers never fire.
        private final class SilentIndex: CSSearchableIndex, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var calls: Int { lock.withLock { count } }
            override func indexSearchableItems(
                _ items: [CSSearchableItem], completionHandler: ((Error?) -> Void)? = nil
            ) {
                lock.withLock { count += 1 }
            }
        }

        private static func donation(_ id: String) -> SpotlightDonation {
            SpotlightDonation(
                entityId: id, kind: .conversation, title: "Coffee with Dana",
                contentDescription: "Talked about the roadmap.", textContent: "the transcript",
                keywords: [], deepLinkURL: SpotlightDonator.deepLink(kind: .conversation, entityId: id),
                contentCreationDateMs: 1_000, startDateMs: 900)
        }

        /// One timeout, then the indexer fails at once for a while instead of each batch waiting
        /// out its own limit; the donation stays owed.
        @Test(.enabled(if: CSSearchableIndex.isIndexingAvailable()))
        func afterATimeoutTheIndexerRestsInsteadOfWaitingAgain() async {
            let index = SilentIndex(name: "spotlight-bound-test")
            let lines = LockedLines()
            let indexer = CoreSpotlightIndexer(
                index: index, callSeconds: 0.2, log: { lines.append($0) })
            await #expect(throws: SpotlightCallBound.TimedOut.self) {
                try await indexer.donate([Self.donation("conv-1")])
            }
            await #expect(throws: CoreSpotlightIndexer.Resting.self) {
                try await indexer.donate([Self.donation("conv-1"), Self.donation("conv-2")])
            }
            #expect(index.calls == 1, "the second donation never reached Spotlight")
            #expect(lines.all.contains { $0.contains("did not answer an index batch") })
        }
    #endif
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func append(_ line: String) { lock.withLock { lines.append(line) } }
}
