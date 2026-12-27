import Foundation

/// The watches around that the person can add.
public struct WatchesToAdd: Equatable, Sendable {
    public struct Candidate: Equatable, Sendable, Identifiable {
        /// This phone's Bluetooth identifier for it.
        public let id: UUID
        public let name: String?
        /// What it has said about which watch it is.
        public let hardware: WatchHardware
        /// The phone already holds a connection to it, rather than having seen it nearby.
        public let isConnected: Bool
        /// It does not have the audio firmware, which has to be put on it before it can be asked.
        public let needsFirmware: Bool

        public init(
            id: UUID, name: String?, hardware: WatchHardware = WatchHardware(),
            isConnected: Bool = false, needsFirmware: Bool = false
        ) {
            self.id = id
            self.name = name
            self.hardware = hardware
            self.isConnected = isConnected
            self.needsFirmware = needsFirmware
        }
    }

    /// In the order they turned up. One that nobody has been able to ask yet is not among them:
    /// what it needs is not known.
    public var candidates: [Candidate] = []

    public init() {}
}

/// A watch this phone can see while the person is adding one.
struct SeenWatch: Equatable, Sendable {
    var peer: WatchPeer
    /// Whether it offers the audio service. Nil until it has been asked: neither its being
    /// connected nor its advertisement says, since every watch of its kind looks the same there.
    var hasAudio: Bool?
    /// What it has said about which watch it is, in passing or when it was asked.
    var hardware = WatchHardware()
    /// Whether the phone was connected to it already.
    var isConnected = false
}

extension WatchesToAdd {
    /// What to offer, out of everything seen. Pure, so the rule can be tested without a radio.
    ///
    /// A watch already on the list is left out whatever it is doing, and by the same rule that
    /// recognizes it when connecting (`WatchPeerChoice.accepts`), so one that was paired again
    /// does not come up as a new watch. One that has only been dialled counts too: a link is
    /// already working on it.
    static func choose(seen: [SeenWatch], known: [KnownWatch]) -> WatchesToAdd {
        var result = WatchesToAdd()
        for watch in seen where !isKnown(watch.peer, known) {
            guard let hasAudio = watch.hasAudio else { continue }
            result.candidates.append(
                Candidate(
                    id: watch.peer.id, name: watch.peer.name, hardware: watch.hardware,
                    isConnected: watch.isConnected, needsFirmware: !hasAudio))
        }
        return result
    }

    /// Whether this is a watch already on the list.
    ///
    /// Two watches the person gave the same name count as one while the serial number of either is
    /// not known, so the second is not offered. The names watches come with differ.
    static func isKnown(_ peer: WatchPeer, _ known: [KnownWatch]) -> Bool {
        known.compactMap(\.peer).contains { WatchPeerChoice.accepts(peer, bound: $0) }
    }
}
