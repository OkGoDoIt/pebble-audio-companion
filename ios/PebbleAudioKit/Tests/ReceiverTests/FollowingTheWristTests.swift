import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

/// Putting a watch on is enough. `WristRuleTests` has the rule; this is the asking, the time in
/// which both record, and the hand-over. `WristRehearsalTests` runs it against the firmware.
@Suite struct FollowingTheWristTests {
    private let w2 = TwoWatchPhone.w2
    private static let tells =
        ProtocolConstants.capabilityPresence | ProtocolConstants.capabilityReceiverOptions

    /// The first one worn, the second on the table, and an hour like that behind them.
    private func wearing(
        first: UInt32 = tells, second: UInt32 = tells, startingAtMs: Int64 = 100_000_000
    ) async throws -> TwoWatchPhone {
        let phone = try TwoWatchPhone(startingAtMs: startingAtMs)
        for (id, capabilities) in [(WatchID.first, first), (w2, second)] {
            phone.links.link(id).infoBytes =
                FakeAudioGattLink.defaultInfo(watchCapabilities: capabilities).encode()
        }
        phone.watch(.first).isPutOn()
        await phone.wearsTheFirst()
        await phone.pass(60_000, step: 5_000)
        return phone
    }

    private func modes(_ watch: FakeWatch) -> [PresenceRequest.Mode?] {
        watch.requests.compactMap { ($0 as? PresenceRequest).map { .init(rawValue: $0.modeRaw) } }
    }

    @Test("while the other watch lies still, the one worn is asked once and then left alone")
    func costsNothing() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        #expect(modes(first) == [.once])
        #expect(modes(second) == [.changes])
        #expect(!first.speaksUp)
        for _ in 0..<30 {
            first.sends(8)
            first.hasLainStill()
            await phone.pass(30_000, step: 1_000)
            first.isPutOn()
            await phone.pass(30_000, step: 1_000)
        }
        #expect(modes(first) == [.once])
        #expect(modes(second) == [.changes])
        #expect(phone.registry.active.value.id == .first)
        #expect(!second.isRecording)
    }

    @Test("firmware that cannot say is asked nothing, and nothing changes by itself")
    func olderFirmware() async throws {
        for (first, second) in [(0, Self.tells), (Self.tells, 0), (0, 0)] as [(UInt32, UInt32)] {
            let phone = try await wearing(first: first, second: second)
            phone.watch(w2).isPutOn()
            phone.watch(.first).goesOnCharger(true)
            await phone.pass(10 * 60_000, step: 2_000)
            #expect(phone.registry.active.value.id == .first)
            #expect(phone.row(w2)?.recordsWhenWorn == false)
            #expect(modes(phone.watch(.first)).isEmpty)
            #expect(modes(phone.watch(w2)).isEmpty)
        }
    }

    @Test("the battery of the one worn died before the app started: the other is worn, and records")
    func goneBeforeTheAppStarted() async throws {
        let phone = try TwoWatchPhone(startingAtMs: 100_000_000)
        phone.links.link(w2).infoBytes =
            FakeAudioGattLink.defaultInfo(watchCapabilities: Self.tells).encode()
        await phone.watches.start()
        phone.watch(w2).comesIntoReach()
        await phone.pass(5 * 60_000, step: 1_000)
        #expect(phone.registry.active.value.id == .first)
        #expect(!phone.watch(w2).isRecording, "nobody has touched it")
        phone.watch(w2).isPutOn()
        for _ in 0..<8 {
            await phone.pass(30_000, step: 1_000)
            phone.watch(w2).sends(8)
        }
        await phone.pass(5_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(phone.watch(w2).isRecording)
    }

    @Test("a phone with one watch never asks it")
    func oneWatch() async throws {
        let phone = try TwoWatchPhone(watches: 1)
        phone.links.link(.first).infoBytes =
            FakeAudioGattLink.defaultInfo(watchCapabilities: Self.tells).encode()
        await phone.watches.start()
        phone.watch(.first).comesIntoReach()
        await phone.pass(60_000, step: 1_000)
        #expect(modes(phone.watch(.first)).isEmpty)
    }

    @Test("onto the charger, and the other one off its own: it takes over as soon as its audio is stored")
    func chargers() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.goesOnCharger(true)
        await phone.pass(60 * 60_000, step: 10_000)
        #expect(phone.row(w2)?.isCharging == true)
        #expect(phone.row(w2)?.recordsWhenWorn == true)
        #expect(phone.row(.first)?.recordsWhenWorn == false)
        second.goesOnCharger(false)
        await phone.pass(20_000)
        #expect(first.isRecording && second.isRecording, "not clear yet")
        #expect(phone.registry.active.value.id == .first)
        #expect(phone.registry.active.value.next == nil)
        second.sends(8)
        await phone.pass(2_000)
        let since = phone.clock.nowMs
        first.hasLainStill()
        first.goesOnCharger(true)
        await phone.pass(1_000)
        second.sends(8)
        await phone.pass(3_000)
        let active = phone.registry.active.value
        #expect(active.id == w2)
        #expect(active.reason == .worn)
        #expect(!first.isRecording && second.isRecording)
        #expect(phone.row(.first)?.isCharging == true)
        #expect(phone.row(w2)?.isCharging == nil)
        // From when it recorded along, not from when that was settled.
        let from = try #require(active.sinceMs)
        #expect(from < since && from > since - 5_000)
        #expect(phone.onRecord.value.last?.active == active)
    }

    @Test("one put down and the other put on: both record until it is clear, and then one")
    func dresser() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.isPressed()
        await phone.pass(5_000)
        #expect(second.isRecording)
        #expect(first.speaksUp, "it has to say when it comes to rest")
        second.isPutOn()
        for _ in 0..<11 {
            second.sends(8)
            first.sends(8)
            await phone.pass(15_000, step: 1_000)
        }
        #expect(first.isRecording && second.isRecording)
        first.hasLainStill()
        await phone.pass(2_000)
        second.sends(8)
        await phone.pass(5_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(!first.isRecording)
        // And back the same evening.
        first.goesOnCharger(true)
        first.goesOnCharger(false)
        first.isPutOn()
        await phone.pass(5_000)
        #expect(first.isRecording)
        second.goesOnCharger(true)
        await phone.pass(2_000)
        first.sends(8)
        await phone.pass(5_000)
        #expect(phone.registry.active.value.id == .first)
        #expect(!second.isRecording)
    }

    @Test("buttons pressed on the other one: it records along for a while, and nothing else changes")
    func buttons() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.isPressed()
        await phone.pass(5_000)
        #expect(second.isRecording)
        #expect(phone.row(w2)?.isTakingOver == false)
        await phone.pass(8 * 60_000, step: 1_000)
        #expect(!second.isRecording)
        #expect(first.isRecording)
        #expect(phone.registry.active.value == ActiveWatch(id: .first))
        #expect(!first.speaksUp, "and it is left alone again")
    }

    @Test("a pause by the person while both record is for both, and one of them resumes")
    func pausedWhileBothRecord() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.isPutOn()
        await phone.pass(5_000)
        #expect(first.isRecording && second.isRecording)
        phone.intent.value = .paused
        async let paused = phone.watches.pause()
        await phone.pass(3_000)
        #expect(await paused)
        #expect(!first.isRecording && !second.isRecording)
        // Changed meanwhile. The one that is worn is the one that resumes.
        first.goesOnCharger(true)
        await phone.pass(5_000)
        #expect(!first.isRecording && !second.isRecording)
        #expect(phone.registry.active.value.id == w2)
        phone.intent.value = .active
        async let resumed = phone.watches.resume()
        await phone.pass(3_000)
        #expect(await resumed)
        #expect(second.isRecording && !first.isRecording)
    }

    @Test("background audio switched off on the watch in use is not made up for by the other")
    func switchedOffOnTheWatch() async throws {
        let phone = try TwoWatchPhone(startingAtMs: 100_000_000)
        for id in [WatchID.first, w2] {
            phone.links.link(id).infoBytes =
                FakeAudioGattLink.defaultInfo(watchCapabilities: Self.tells).encode()
        }
        phone.watch(.first).verdict = .deniedDisabled
        await phone.wearsTheFirst()
        phone.watch(w2).isPutOn()
        await phone.pass(10 * 60_000, step: 2_000)
        #expect(phone.registry.active.value.id == .first)
        #expect(!phone.watch(w2).isRecording)
    }

    @Test("put on, and gone before it recorded anything: the other one is not left waiting for it")
    func lostWhileTakingOver() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.keptFromRecording = .pausedConflict
        second.isPutOn()
        first.goesOnCharger(true)
        await phone.pass(5_000)
        #expect(phone.registry.active.value.next == w2)
        second.goesOutOfReach()
        await phone.pass(5_000)
        #expect(phone.registry.active.value.next == nil)
        #expect(phone.registry.active.value.id == .first)
        #expect(first.isRecording)
    }

    @Test("a watch chosen in the app stays chosen while the other one is worn")
    func chosen() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        await phone.watches.record(from: w2)
        await phone.pass(1_000)
        second.sends(8)
        await phone.pass(20 * 60_000, step: 2_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(second.isRecording && !first.isRecording)
        second.goesOnCharger(true)
        await phone.pass(2_000)
        first.sends(8)
        await phone.pass(3_000)
        #expect(phone.registry.active.value.id == .first)
        #expect(phone.registry.active.value.reason == .worn)
    }

    @Test("one that was removed while both recorded leaves nothing behind")
    func removedWhileBothRecord() async throws {
        let phone = try await wearing()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.isPutOn()
        await phone.pass(5_000)
        #expect(second.isRecording)
        async let removed: Void = phone.watches.remove(w2)
        await phone.pass(5_000)
        await removed
        await phone.pass(5 * 60_000, step: 2_000)
        #expect(phone.registry.watches.value.map(\.id) == [.first])
        #expect(first.isRecording)
        #expect(!first.speaksUp)
        #expect(phone.watches.sessions.count == 1)
    }

    @Test("what was undecided when the app ended is decided again by what the watches say")
    func relaunch() async throws {
        let phone = try await wearing()
        let root = phone.root
        phone.registry.setNext(w2, because: .worn)
        let again = try TwoWatchPhone(
            relaunching: phone.defaults, root: root, startingAtMs: phone.clock.nowMs + 60_000)
        for id in [WatchID.first, w2] {
            again.links.link(id).infoBytes =
                FakeAudioGattLink.defaultInfo(watchCapabilities: Self.tells).encode()
        }
        again.watch(.first).isPutOn()
        await again.wearsTheFirst()
        #expect(again.registry.active.value == ActiveWatch(id: .first))
        await again.pass(10_000)
        #expect(again.watch(.first).isRecording && !again.watch(w2).isRecording)
        withExtendedLifetime(phone) {}
    }

    @Test("what is decided, and why, is in the log")
    func log() async throws {
        let phone = try await wearing()
        phone.watch(w2).isPutOn()
        await phone.pass(5_000)
        phone.watch(.first).goesOnCharger(true)
        await phone.pass(2_000)
        phone.watch(w2).sends(8)
        await phone.pass(3_000)
        let lines = phone.lines.lines.filter { $0.contains("wrist:") }
        #expect(lines.contains { $0.contains("w2 moving (charger=0") })
        #expect(lines.contains { $0.contains("both record, with w2") })
        #expect(lines.contains { $0.contains("change to w2: w1 on its charger") })
    }
}
