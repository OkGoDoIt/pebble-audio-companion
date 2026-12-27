import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

/// The two-watch screens' side of the receiver, driven as the screens drive it: real receivers, a
/// real registry and a real store, with only the radio and the watches made up (`TwoWatchPhone`).
@Suite("live watches on real receivers") @MainActor
struct LiveWatchesOnReceiversTests {
    private let w2 = TwoWatchPhone.w2

    /// Lets the phone and the screens work until this holds, and fails when it never does.
    private func until(
        _ phone: TwoWatchPhone, _ comment: Comment, _ holds: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        for _ in 0..<200 {
            if holds() { return }
            await phone.pass(100)
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(holds(), comment, sourceLocation: sourceLocation)
    }

    /// The tap on "Record from This Watch", to the end.
    @Test func recordingFromTheOtherWatch() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let live = LiveWatches(phone.watches)
        #expect(live.watches.map(\.name) == ["Watch 1", "Watch 2"])
        #expect(live.watches.map(\.state) == [.recording, .ready])
        #expect(live.watches.allSatisfy { $0.since == nil })

        live.record(from: w2.rawValue)
        await until(phone, "it says so while the other one takes over") {
            live.watches.map(\.state) == [.recording, .starting]
        }
        #expect(live.watches.first?.id == WatchID.first.rawValue, "the first still records")

        phone.watch(w2).sends(8)
        await until(phone, "the other one is in use once its audio is here") {
            live.watches.map(\.id) == [w2.rawValue, WatchID.first.rawValue]
                && live.watches.map(\.state) == [.recording, .ready]
        }
        #expect(live.watches[0].since != nil)
        #expect(live.watches[1].since == nil)

        phone.watch(.first).goesOutOfReach()
        await until(phone, "the one that is not in use can be out of reach") {
            live.watches.map(\.state) == [.recording, .notConnected]
        }
    }

    /// A phone with its one watch recording, the Add a Watch sheet open over it, and both that
    /// watch and a new one around.
    private func adding() async throws -> (TwoWatchPhone, LiveWatches, AddWatchModel, Task<Void, Never>) {
        let phone = try TwoWatchPhone(watches: 1)
        await phone.watches.start()
        phone.watch(.first).comesIntoReach()
        await phone.pass(2_000)
        phone.watch(.first).sends(8)
        await phone.pass(500)
        let live = LiveWatches(phone.watches)
        let model = AddWatchModel(source: live, settles: .seconds(600))
        let looking = Task { await model.look() }
        await until(phone, "opening the list starts the look") { phone.links.isLooking }
        #expect(model.rows.isEmpty)

        var around = WatchesToAdd()
        let mine = try #require(phone.registry.watches.value.first?.peripheralId)
        around.candidates = [
            .init(
                id: mine, name: "Watch 1", hardware: WatchHardware(revision: "obelix_pvt"),
                isConnected: true),
            .init(
                id: UUID(), name: "Pebble Round 2 4C1D",
                hardware: WatchHardware(revision: "getafix_dvt2"), isConnected: true),
        ]
        phone.links.watchesToAdd.value = around
        await until(phone, "the new one is a row") { !model.rows.isEmpty }
        #expect(model.rows.map(\.name) == ["Pebble Round 2"], "and the one in use is not")
        #expect(model.rows.first?.shape == .round)
        return (phone, live, model, looking)
    }

    @Test func addingAndRemoving() async throws {
        let (phone, live, model, looking) = try await adding()
        let row = try #require(model.rows.first)
        phone.watch(w2).verdict = .pendingUserConsent
        model.choose(row)
        looking.cancel()
        await until(phone, "the question is on the watch") {
            if case .asking = phone.watches.adding.value { true } else { false }
        }
        phone.watch(w2).comesIntoReach()
        await phone.pass(2_000)
        #expect(model.step == .asking(row))
        #expect(live.watches.count == 1, "not one of theirs before it says yes")

        phone.watch(w2).decide(.ok)
        await until(phone, "it is added") {
            model.step == .added(row) && live.watches.map(\.state) == [.recording, .ready]
        }
        #expect(live.watches.first?.id == WatchID.first.rawValue)

        live.rename(w2.rawValue, to: "Desk watch")
        await until(phone, "it has the name it was given") { live.watches.last?.name == "Desk watch" }
        live.rename(w2.rawValue, to: "")
        await until(phone, "and its own again") { live.watches.last?.name == "Pebble Round 2" }

        live.remove(w2.rawValue)
        await until(phone, "one watch is left, and it still records") {
            live.watches.map(\.state) == [.recording]
        }
    }

    @Test func aWatchThatSaysNoCanBeAskedAgain() async throws {
        let (phone, live, model, looking) = try await adding()
        let row = try #require(model.rows.first)
        phone.watch(w2).verdict = .invalid
        model.choose(row)
        looking.cancel()
        await until(phone, "the question is on the watch") {
            if case .asking = phone.watches.adding.value { true } else { false }
        }
        phone.watch(w2).comesIntoReach()
        await until(phone, "it said no") { model.step == .stopped(row, .refused(.declined)) }
        #expect(live.watches.map(\.state) == [.recording])

        model.tryAgain()
        await until(phone, "it is asked again") {
            if case .asking = phone.watches.adding.value { true } else { false }
        }
        #expect(model.step == .asking(row), "the first answer is not taken for the second")

        // Closing the sheet takes the question back.
        model.close()
        await until(phone, "nothing is left of it") { phone.watches.adding.value == .notAdding }
        #expect(phone.registry.watches.value.map(\.id) == [.first])
        #expect(live.watches.map(\.state) == [.recording])
    }
}
