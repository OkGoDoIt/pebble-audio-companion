#if os(macOS)
import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

/// Two watches running the firmware's own recording service, two receiver sessions, one store.
@Suite(.enabled(if: VirtualWatch.program != nil), .serialized)
struct TwoWatchRehearsalTests {
    /// 2026-12-26 18:00 UTC.
    static let start: Int64 = 1_798_308_000_000

    final class Phone {
        let sessions: [StoreBackedSession]
        let watches: [VirtualWatch]
        var clock: TestClock { sessions[0].clock }
        var store: SegmentStore { sessions[0].store }

        /// `clockErrorsMs`: how far each watch's clock is ahead of the phone's.
        init(clockErrorsMs: [Int64] = [0, 0]) async throws {
            let first = try StoreBackedSession()
            await first.clock.advance(by: start)
            sessions = [first, try StoreBackedSession(sharing: first, watch: WatchID(rawValue: "w2"))]
            watches = try zip(sessions, clockErrorsMs).enumerated().map { index, pair in
                try VirtualWatch(number: UInt8(index + 1), link: pair.0.link, clockMs: start + pair.1)
            }
        }

        /// Lets time pass for the phone and both watches together.
        func pass(_ ms: Int64, step: Int64 = 500) async throws {
            var left = ms
            while left > 0 {
                let now = min(step, left)
                for watch in watches {
                    try watch.takeWrites()
                    if watch.wantsNewLink {
                        try watch.goesOutOfReach()
                        await clock.settle()
                        try watch.comesIntoReach()
                    }
                    try watch.say("K \(now)")
                }
                await clock.advance(by: now)
                left -= now
            }
        }

        func meets(_ watch: VirtualWatch) async throws {
            try watch.comesIntoReach()
            try await pass(1_500)
            if watch.askedForConsent > 0, !watch.state.microphoneOn { try watch.say("Y 1") }
            try await pass(1_500)
            try #require(watch.state.microphoneOn, "watch \(watch.number) is not recording: \(watch.log.suffix(6))")
        }

        struct Account {
            var stored: [HeardFrame: Int] = [:]
            /// Frames whose place on the timeline is more than two seconds from when they were heard.
            var misplaced: [(HeardFrame, Int64)] = []
            /// Recordings with another watch's audio in them.
            var mixed: [String] = []
            var lossMs: [UInt8: Int64] = [:]
        }

        func account(clockErrorsMs: [Int64] = [0, 0]) async -> Account {
            var account = Account()
            for meta in await store.listSegments() {
                var watchesHeard = Set<UInt8>()
                for frame in await store.readFrames(meta.segmentId) {
                    guard let heard = HeardFrame(payload: frame.payload) else {
                        Issue.record("a frame no watch sent, in \(meta.segmentId)")
                        continue
                    }
                    watchesHeard.insert(heard.watch)
                    account.stored[heard, default: 0] += 1
                    let placed = meta.sampleClockAnchorMs + Int64(frame.sampleIndex / 16)
                    let off = placed - (heard.capturedAtMs - 20)
                    if abs(off) > 2_000 { account.misplaced.append((heard, off)) }
                }
                if watchesHeard.count > 1 { account.mixed.append(meta.segmentId) }
                if let watch = watchesHeard.first {
                    account.lossMs[watch, default: 0] += meta.gaps.reduce(0) {
                        $0 + Int64($1.missingFrameCount) * 20
                    }
                    let own = watch == 1 ? nil : "w\(watch)"
                    #expect(meta.watchId == own, "\(meta.segmentId) is filed under \(meta.watchId ?? "the first watch")")
                }
            }
            return account
        }

        /// Everything a watch heard is stored once, apart from its newest `tail` frames, which may
        /// still be on their way.
        func expectAllStored(_ account: Account, tail: UInt32 = 100, sourceLocation: SourceLocation = #_sourceLocation) {
            for watch in watches {
                let numbers = Set(account.stored.keys.filter { $0.watch == watch.number }.map(\.number))
                let due = watch.state.captured > tail ? watch.state.captured - tail : 0
                let missing = (0..<due).filter { !numbers.contains($0) }
                #expect(
                    missing.isEmpty,
                    "watch \(watch.number): \(missing.count) of \(due) frames not stored, from \(missing.first ?? 0)",
                    sourceLocation: sourceLocation)
            }
            let twice = account.stored.filter { $0.value > 1 }
            #expect(twice.isEmpty, "\(twice.count) frames stored more than once", sourceLocation: sourceLocation)
            #expect(account.mixed.isEmpty, "mixed: \(account.mixed)", sourceLocation: sourceLocation)
            #expect(
                account.misplaced.isEmpty,
                "\(account.misplaced.count) frames misplaced, the first by \(account.misplaced.first?.1 ?? 0) ms",
                sourceLocation: sourceLocation)
        }
    }

    @Test("both watches record at once, and every frame of each is stored once, in its own recording")
    func bothAtOnce() async throws {
        let phone = try await Phone()
        for watch in phone.watches { try await phone.meets(watch) }
        try await phone.pass(120_000)
        phone.expectAllStored(await phone.account())
    }

    @Test("links that drop at different times lose nothing the watches held")
    func dropsAtDifferentTimes() async throws {
        let phone = try await Phone()
        for watch in phone.watches { try await phone.meets(watch) }
        try await phone.pass(30_000)
        try phone.watches[0].goesOutOfReach()
        try await phone.pass(60_000)
        try phone.watches[1].goesOutOfReach()
        try await phone.pass(20_000)
        try phone.watches[0].comesIntoReach()
        try await phone.pass(60_000)
        try phone.watches[1].comesIntoReach()
        try await phone.pass(90_000)
        phone.expectAllStored(await phone.account())
    }

    @Test("a watch away for forty minutes brings its audio back to the right place")
    func awayForFortyMinutes() async throws {
        let phone = try await Phone()
        for watch in phone.watches { try await phone.meets(watch) }
        try await phone.pass(10_000)
        try phone.watches[1].goesOutOfReach()
        try await phone.pass(40 * 60_000, step: 2_000)
        try phone.watches[1].comesIntoReach()
        try await phone.pass(10 * 60_000, step: 1_000)
        phone.expectAllStored(await phone.account())
    }

    @Test("a watch that restarts loses only what it had not sent, and says so by a new stream")
    func restart() async throws {
        let phone = try await Phone()
        for watch in phone.watches { try await phone.meets(watch) }
        try await phone.pass(60_000)
        let before = phone.watches[1].state.captured
        try phone.watches[1].restarts(offForMs: 20_000)
        try await phone.pass(20_000)
        try await phone.meets(phone.watches[1])
        try await phone.pass(60_000)
        let account = await phone.account()
        #expect(account.mixed.isEmpty)
        #expect(account.misplaced.isEmpty)
        #expect(account.stored.values.allSatisfy { $0 == 1 })
        let first = Set(account.stored.keys.filter { $0.watch == 1 }.map(\.number))
        #expect((0..<(phone.watches[0].state.captured - 100)).allSatisfy(first.contains))
        let lost = (0..<before).filter { n in !account.stored.keys.contains { $0.watch == 2 && $0.number == n } }
        #expect(lost.count <= 100, "\(lost.count) frames sent before the restart are missing")
    }
}
#endif
