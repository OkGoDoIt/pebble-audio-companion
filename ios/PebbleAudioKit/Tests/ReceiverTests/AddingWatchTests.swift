import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

/// Asking a watch whether it accepts this phone, and everything that can come of it. Whatever does,
/// the watch that records goes on as if nothing had been asked.
@Suite struct AddingWatchTests {
    private let candidate = WatchesToAdd.Candidate(id: UUID(), name: "Oliver's watch")
    private let w2 = TwoWatchPhone.w2

    /// A phone whose one watch records, asking a second one that is in reach and says this.
    private func asking(
        verdict: AuthStatus?, prepare: (TwoWatchPhone) -> Void = { _ in }
    ) async throws -> TwoWatchPhone {
        let phone = try TwoWatchPhone(watches: 1)
        prepare(phone)
        await phone.watches.start()
        phone.watch(.first).comesIntoReach()
        await phone.pass(2_000)
        phone.watch(.first).sends(8)
        await phone.pass(500)
        let new = phone.watch(w2)
        new.verdict = verdict
        await phone.watches.ask(candidate)
        #expect(phone.watches.adding.value == .asking(candidate))
        #expect(phone.watches.list.value.map(\.id) == [.first], "it is not one of theirs yet")
        new.comesIntoReach()
        await phone.pass(2_000)
        return phone
    }

    private func expectNothingLeft(of phone: TwoWatchPhone, _ sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(phone.registry.watches.value.map(\.id) == [.first], sourceLocation: sourceLocation)
        #expect(phone.watches.sessions.count == 1, sourceLocation: sourceLocation)
        #expect(phone.links.removedLinks == [w2], sourceLocation: sourceLocation)
        #expect(phone.watch(.first).isRecording, sourceLocation: sourceLocation)
        #expect(phone.watch(.first).link.resyncCount == 0, sourceLocation: sourceLocation)
        #expect(phone.registry.active.value == ActiveWatch(id: .first), sourceLocation: sourceLocation)
    }

    @Test("a watch that accepts is on the list, parked, and the first goes on recording")
    func accepted() async throws {
        let phone = try await asking(verdict: .pendingUserConsent)
        #expect(phone.watches.adding.value == .asking(candidate))
        phone.watch(w2).decide(.ok)
        await phone.pass(2_000)
        #expect(phone.watches.adding.value == .added(w2))
        #expect(phone.watches.list.value.map(\.id) == [.first, w2])
        #expect(phone.watches.list.value.last?.name == "Oliver's watch")
        #expect(phone.registry.watch(w2)?.hasAccepted == true)
        #expect(!phone.watch(w2).isRecording)
        #expect(phone.watch(.first).isRecording)
        #expect(phone.watch(.first).count(of: PauseRequest.self) == 0)
        await phone.watches.stopLooking()
        #expect(phone.watches.adding.value == .notAdding)
        #expect(phone.watches.list.value.count == 2)
    }

    /// The one in use has the firmware its owner loaded before any of this: it knows nothing of
    /// presence, and does not say which board it is.
    @Test("a watch on older firmware records on while a newer one is added, refused, used, and removed",
        arguments: [AuthStatus.ok, .invalid, .deniedMismatch])
    func besideOlderFirmware(verdict: AuthStatus) async throws {
        let phone = try await asking(verdict: verdict) { phone in
            var older = WatchHardware()
            older.note(revision: "")
            phone.links.link(.first).watchHardware.value = older
            phone.links.link(.first).infoBytes = FakeAudioGattLink.defaultInfo(watchCapabilities: 0x1FF).encode()
            var newer = WatchHardware()
            newer.note(revision: "getafix_dvt2")
            phone.links.link(w2).watchHardware.value = newer
            phone.links.link(w2).infoBytes = FakeAudioGattLink.defaultInfo(watchCapabilities: 0x5FF).encode()
        }
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        #expect(phone.watches.face.watch.value.hardware.revision == "obelix_pvt")
        if verdict == .ok {
            #expect(phone.watches.adding.value == .added(w2))
            await phone.watches.stopLooking()
            await phone.watches.record(from: w2)
            await phone.pass(1_000)
            second.sends(8)
            await phone.pass(20_000)
            #expect(phone.watches.face.watch.value.hardware.revision == "getafix_dvt2")
            #expect(second.isRecording && !first.isRecording)
            await phone.watches.record(from: .first)
            await phone.pass(1_000)
            first.sends(8)
            await phone.pass(20_000)
            #expect(first.isRecording && !second.isRecording)
            async let removed: Void = phone.watches.remove(w2)
            await phone.pass(2_000)
            await removed
            #expect(phone.registry.watches.value.map(\.id) == [.first])
        } else {
            expectNothingLeft(of: phone)
        }
        let before = await phone.stored(.first)
        first.sends(8)
        await phone.pass(2_000)
        #expect(await phone.stored(.first) == before + 8)
        #expect(phone.watches.face.watch.value.hardware.revision == "obelix_pvt")
        #expect(first.link.linkState.value == .ready)
        #expect(first.link.resyncCount == 0)
        #expect(first.count(of: AuthRequest.self) == 1, "never disconnected, never asked again")
        #expect((first.requests + second.requests).allSatisfy { !($0 is PresenceRequest) })
    }

    @Test("a no on the watch ends it")
    func declined() async throws {
        let phone = try await asking(verdict: .pendingUserConsent)
        phone.watch(w2).decide(.invalid)
        await phone.pass(2_000)
        #expect(phone.watches.adding.value == .failed(candidate, .declined))
        expectNothingLeft(of: phone)
    }

    @Test("a watch that belongs to another phone ends it, and says that it does")
    func boundElsewhere() async throws {
        let phone = try await asking(verdict: .deniedMismatch)
        #expect(phone.watches.adding.value == .failed(candidate, .boundToAnotherPhone))
        expectNothingLeft(of: phone)
    }

    @Test("a watch lost while it is asked gets some time to come back, and then it is over")
    func lost() async throws {
        let phone = try await asking(verdict: .pendingUserConsent)
        phone.watch(w2).goesOutOfReach()
        await phone.pass(30_000, step: 1_000)
        #expect(phone.watches.adding.value == .asking(candidate))
        await phone.pass(16_000, step: 1_000)
        #expect(phone.watches.adding.value == .failed(candidate, .lost))
        expectNothingLeft(of: phone)
    }

    @Test("a watch that never answers does not leave the question open")
    func neverAnswers() async throws {
        let phone = try await asking(verdict: nil)
        await phone.pass(WatchReceivers.askingMaxMs, step: 1_000)
        #expect(phone.watches.adding.value == .failed(candidate, .noAnswer))
        expectNothingLeft(of: phone)
    }

    @Test("the question can be taken back")
    func calledOff() async throws {
        let phone = try await asking(verdict: .pendingUserConsent)
        async let ended: Void = phone.watches.cancelAsking()
        await phone.pass(1_000)
        await ended
        #expect(phone.watches.adding.value == .notAdding)
        expectNothingLeft(of: phone)
    }

    @Test("looking shows what turns up, and ends with the screen or with a question")
    func looking() async throws {
        let phone = try TwoWatchPhone(watches: 1)
        phone.watch(.first).comesIntoReach()
        await phone.watches.startLooking()
        await phone.pass(200)
        #expect(phone.links.isLooking)
        #expect(phone.watches.adding.value == .looking(WatchesToAdd()))
        var found = WatchesToAdd()
        found.candidates = [candidate]
        phone.links.watchesToAdd.value = found
        await phone.pass(200)
        #expect(phone.watches.adding.value == .looking(found))
        await phone.watches.stopLooking()
        #expect(!phone.links.isLooking)
        #expect(phone.watches.adding.value == .notAdding)

        await phone.watches.startLooking()
        await phone.watches.ask(candidate)
        #expect(!phone.links.isLooking)
    }

    @Test("on a phone with no watch, the one that accepts is the first and is in use")
    func theFirstOfAll() async throws {
        let phone = try TwoWatchPhone(watches: 0)
        let watch = phone.watch(.first)
        async let asked: Void = phone.watches.ask(candidate)
        await phone.pass(200)
        await asked
        watch.comesIntoReach()
        await phone.pass(2_000)
        #expect(phone.watches.adding.value == .added(.first))
        #expect(phone.watches.list.value.map(\.isInUse) == [true])
        #expect(!phone.watches.isRunning, "recording was not asked for yet")
        await phone.watches.start()
        watch.comesIntoReach()
        await phone.pass(2_000)
        #expect(watch.isRecording)
    }

    @Test("on a phone with no watch, a no leaves it without one, and does not ask again")
    func theFirstOfAllDeclines() async throws {
        let phone = try TwoWatchPhone(watches: 0)
        await phone.watches.start()
        let watch = phone.watch(.first)
        watch.verdict = .invalid
        async let asked: Void = phone.watches.ask(candidate)
        await phone.pass(500)
        await asked
        watch.comesIntoReach()
        await phone.pass(2_000)
        #expect(phone.watches.adding.value == .failed(candidate, .declined))
        #expect(phone.watches.list.value.isEmpty)
        #expect(!phone.watches.isRunning)
        #expect(watch.count(of: AuthRequest.self) == 1)
    }
}
