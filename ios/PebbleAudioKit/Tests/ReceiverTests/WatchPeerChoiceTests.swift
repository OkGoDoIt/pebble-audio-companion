import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

// With two watches paired to one phone, a drop of the first used to move the link to the second:
// the connect path took the first connected watch it found and remembered THAT one from then on.
// These pin the rule that replaced it: a link belongs to the watch that accepted this phone.
@Suite struct WatchPeerChoiceTests {
    private let first = WatchPeer(id: UUID(), name: "Pebble 4F21")
    private let second = WatchPeer(id: UUID(), name: "Pebble 9C03")
    private let headphones = WatchPeer(id: UUID(), name: "Dana's Headphones")

    /// `stored` defaults to the bound watch's own handle, which is the usual case.
    private func choose(
        bound: WatchPeer?, stored: UUID?? = nil,
        connected: [WatchPeer] = [], other: [WatchPeer] = []
    ) -> WatchPeerChoice {
        WatchPeerChoice.choose(
            bound: bound, stored: stored ?? bound?.id,
            connected: connected, otherConnected: { other }
        )
    }

    @Test("a dropped watch is waited for, whatever other watch is connected")
    func aDroppedWatchIsWaitedFor() {
        #expect(choose(bound: first, connected: [second]) == .stored(first.id))
        #expect(choose(bound: first, other: [second]) == .stored(first.id))
        #expect(choose(bound: first) == .stored(first.id))
    }

    @Test("the bound watch is taken from the connected ones, in whatever order they come")
    func theConnectedHandleWins() {
        #expect(choose(bound: first, connected: [second, first]) == .connected(first.id))
        #expect(choose(bound: first, connected: [first, second]) == .connected(first.id))
    }

    @Test("a watch paired again under a new identifier is still the same watch")
    func aRenumberedWatchIsRecognized() {
        let renumbered = WatchPeer(id: UUID(), name: first.name)
        #expect(choose(bound: first, connected: [second, renumbered]) == .connected(renumbered.id))
        #expect(
            choose(bound: first, stored: .some(nil), other: [second, renumbered])
                == .connected(renumbered.id)
        )
    }

    @Test("an identifier this phone does not know leads to a scan, not to the other watch")
    func anUnknownIdentifierScans() {
        #expect(
            choose(bound: first, stored: .some(nil), connected: [second], other: [second]) == .scan
        )
        #expect(!WatchPeerChoice.accepts(second, bound: first))
        #expect(WatchPeerChoice.accepts(WatchPeer(id: UUID(), name: first.name), bound: first))
        #expect(!WatchPeerChoice.accepts(WatchPeer(id: UUID()), bound: first))
    }

    @Test("without a name, only the identifier counts")
    func aNamelessMemoryMatchesOnlyItsIdentifier() {
        let nameless = WatchPeer(id: first.id, name: "  ")
        #expect(nameless.name == nil)
        #expect(!WatchPeerChoice.accepts(WatchPeer(id: UUID()), bound: nameless))
        #expect(choose(bound: nameless, connected: [second, first]) == .connected(first.id))
        #expect(choose(bound: nameless, connected: [second]) == .stored(first.id))
    }

    @Test("until a watch has accepted this phone, any watch will do, and nothing that is not one")
    func setupTakesAnyWatch() {
        let unnamed = WatchPeer(id: UUID())
        #expect(choose(bound: nil, connected: [unnamed, second]) == .connected(second.id))
        #expect(choose(bound: nil, connected: [unnamed]) == .connected(unnamed.id))
        #expect(choose(bound: nil, other: [headphones, first]) == .connected(first.id))
        #expect(choose(bound: nil, other: [headphones]) == .scan)
        #expect(choose(bound: nil) == .scan)
        // A watch that was only tried does not hold the link when another one is there.
        #expect(choose(bound: nil, stored: first.id, connected: [second]) == .connected(second.id))
        #expect(choose(bound: nil, stored: first.id, other: [second]) == .stored(first.id))
        #expect(WatchPeerChoice.accepts(second, bound: nil))
    }

    @Test("the link is told the moment the watch accepts this phone, and not before")
    func theSessionReportsTheWatchsYes() async throws {
        let fx = FakeSinkSession()
        fx.link.linkState.value = .ready
        await fx.waitUntil { fx.session.state.value == .authorizing && !fx.link.controlWrites.isEmpty }
        let request = try #require(
            fx.link.controlWrites.compactMap { bytes -> AuthRequest? in
                guard case .decoded(let message) = AudioCompanionProtocol.decodeControlIn(bytes)
                else { return nil }
                return message as? AuthRequest
            }.last
        )
        func answer(_ status: AuthStatus) {
            fx.link.pushControl(AuthResult(
                requestToken: request.requestToken, statusRaw: status.rawValue,
                grantedProtoVersion: 1
            ))
        }

        // The watch is asking its wearer. Nobody has said yes.
        answer(.pendingUserConsent)
        #expect(await fx.waitUntil { fx.session.state.value == .pendingConsent })
        #expect(fx.link.acceptedCount == 0)

        answer(.ok)
        #expect(await fx.waitUntil { fx.session.state.value == .authorized })
        #expect(fx.link.acceptedCount == 1)
    }

    /// With two links on one phone, a watch that is connected and has the service is still not
    /// free for the taking.
    @Test("a link never takes a watch another link is for")
    func anotherLinksWatchIsNotTaken() {
        let w2 = WatchID(rawValue: "w2")
        let both = [
            KnownWatch(id: .first, peripheralId: first.id, name: first.name, hasAccepted: true),
            KnownWatch(id: w2, peripheralId: second.id, name: second.name, hasAccepted: true),
        ]
        #expect(!WatchPeerChoice.belongsToAnother(first, than: .first, among: both))
        #expect(WatchPeerChoice.belongsToAnother(second, than: .first, among: both))
        #expect(WatchPeerChoice.belongsToAnother(first, than: w2, among: both))
        // Paired again: known by its name, to both sides.
        let renumbered = WatchPeer(id: UUID(), name: second.name)
        #expect(WatchPeerChoice.belongsToAnother(renumbered, than: .first, among: both))
        #expect(!WatchPeerChoice.belongsToAnother(renumbered, than: w2, among: both))
        // The first place, empty since its watch was removed, would take any watch but that one.
        let oneLeft = [KnownWatch(id: .first), both[1]]
        #expect(WatchPeerChoice.belongsToAnother(second, than: .first, among: oneLeft))
        #expect(!WatchPeerChoice.belongsToAnother(first, than: .first, among: oneLeft))
    }

    @Test("two watches given the same name each keep their own link")
    func twoWatchesWithOneName() {
        let w2 = WatchID(rawValue: "w2")
        let one = WatchPeer(id: UUID(), name: "Dana's Watch")
        let other = WatchPeer(id: UUID(), name: "Dana's Watch")
        let both = [
            KnownWatch(id: .first, peripheralId: one.id, name: one.name, hasAccepted: true),
            KnownWatch(id: w2, peripheralId: other.id, name: other.name, hasAccepted: true),
        ]
        #expect(!WatchPeerChoice.belongsToAnother(one, than: .first, among: both))
        #expect(!WatchPeerChoice.belongsToAnother(other, than: w2, among: both))
        #expect(WatchPeerChoice.belongsToAnother(other, than: .first, among: both))
        #expect(WatchPeerChoice.belongsToAnother(one, than: w2, among: both))
    }

    #if canImport(CoreBluetooth)
    @Test("forgetting the watch frees the link to take another one")
    func forgettingClearsTheMemory() async throws {
        let suite = "watch-peer-choice-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = ["identifier", "name", "unconfirmed"].map { "ios_audio_companion_peripheral_\($0)" }
        defaults.set(first.id.uuidString, forKey: keys[0])
        defaults.set(first.name, forKey: keys[1])
        defaults.set(true, forKey: keys[2])
        let central = WatchCentral(registry: WatchRegistry(defaults: defaults), restoreIdentifier: nil)
        let link = central.link(for: .first)
        #expect(link.deviceName.value == first.name)

        var names = link.deviceName.stream().makeAsyncIterator()
        _ = await names.next()
        link.forgetWatch()
        #expect(await names.next() == .some(nil))

        for key in keys { #expect(defaults.object(forKey: key) == nil) }
    }
    #endif
}
