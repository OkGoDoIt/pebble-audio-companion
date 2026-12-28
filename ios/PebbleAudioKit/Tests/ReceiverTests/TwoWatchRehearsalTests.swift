#if os(macOS)
import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

/// Two watches running the firmware's own recording service, two receiver sessions, one store.
@Suite(.enabled(if: VirtualWatch.program != nil), .serialized, .timeLimit(.minutes(2)))
struct TwoWatchRehearsalTests {
    /// 2026-12-26 18:00 UTC.
    static let start: Int64 = 1_798_308_000_000

    final class Phone {
        let sessions: [StoreBackedSession]
        let watches: [VirtualWatch]
        /// What the phone logged about each watch.
        let said = [LineBox(), LineBox()]
        var clock: TestClock { sessions[0].clock }
        var store: SegmentStore { sessions[0].store }

        /// `clockErrorsMs`: how far each watch's clock is ahead of the phone's.
        init(clockErrorsMs: [Int64] = [0, 0]) async throws {
            let first = try StoreBackedSession(log: ReceiverLog { [said] in said[0].append($0) })
            await first.clock.advance(by: start)
            let second = try StoreBackedSession(
                sharing: first, watch: WatchID(rawValue: "w2"),
                log: ReceiverLog { [said] in said[1].append($0) })
            sessions = [first, second]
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

        func account() async -> HeardAudio { await HeardAudio(in: store) }

        func expectAllStored(_ audio: HeardAudio, sourceLocation: SourceLocation = #_sourceLocation) {
            audio.expectAll(from: watches, sourceLocation: sourceLocation)
        }
    }

    @Test("both watches record at once, and every frame of each is stored once, in its own recording")
    func bothAtOnce() async throws {
        let phone = try await Phone()
        for watch in phone.watches { try await phone.meets(watch) }
        try await phone.pass(120_000)
        let account = await phone.account()
        phone.expectAllStored(account)
        account.expectBothMicrophones(from: phone.watches)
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

    /// What tells the watch it may use its large memory is one of the phone's last words after a
    /// connection. Under load it comes behind the first audio, and firmware before dc6dd6c9a then
    /// stayed in 128 KB of heap: an absence kept its last minute and lost the rest.
    @Test("audio that is there before the phone's options does not cost an absence its room")
    func optionsAfterTheFirstAudio() async throws {
        let phone = try await Phone()
        let watch = phone.watches[1]
        watch.optionsAreLate = true
        for watch in phone.watches { try await phone.meets(watch) }
        try #require(watch.state.captured > 0)
        watch.optionsAreLate = false
        try await phone.pass(10_000)
        try watch.goesOutOfReach()
        try await phone.pass(20 * 60_000, step: 2_000)
        try watch.comesIntoReach()
        try await phone.pass(5 * 60_000, step: 1_000)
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
