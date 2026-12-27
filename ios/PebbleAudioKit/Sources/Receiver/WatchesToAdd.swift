import Foundation

/// The watches around that the person can add, and what to say when there is one they cannot.
public struct WatchesToAdd: Equatable, Sendable {
    public struct Candidate: Equatable, Sendable, Identifiable {
        /// This phone's Bluetooth identifier for it.
        public let id: UUID
        public let name: String?
        /// The shape of its screen, or nil when it has not said enough to tell.
        public let shape: WatchShape?
        /// The phone already holds a connection to it, rather than having seen it nearby.
        public let isConnected: Bool

        public init(id: UUID, name: String?, shape: WatchShape? = nil, isConnected: Bool = false) {
            self.id = id
            self.name = name
            self.shape = shape
            self.isConnected = isConnected
        }
    }

    /// Only watches that can be added right now, in the order they turned up.
    public var candidates: [Candidate] = []
    /// A watch that is not one of theirs yet was seen without the audio firmware, so it needs that
    /// first. False again once it has it.
    public var sawWatchWithoutAudio = false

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
            switch watch.hasAudio {
            case true?:
                result.candidates.append(
                    Candidate(
                        id: watch.peer.id, name: watch.peer.name, shape: watch.hardware.shape,
                        isConnected: watch.isConnected))
            case false?: result.sawWatchWithoutAudio = true
            case nil: break
            }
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
