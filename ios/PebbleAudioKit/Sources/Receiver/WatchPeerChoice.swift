import Foundation
import SegmentStore

/// A watch as the link knows it before talking to it: this phone's identifier for it, the name it
/// goes by, and its serial number's stand-in where something has said it.
struct WatchPeer: Equatable, Sendable {
    let id: UUID
    let name: String?
    /// See `WatchHardware.serialHash`. Often unknown: a connected watch does not advertise it.
    let serialHash: String?

    init(id: UUID, name: String? = nil, serialHash: String? = nil) {
        self.id = id
        self.serialHash = serialHash
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed?.isEmpty == false ? trimmed : nil
    }

    var isLikelyWatch: Bool { name?.range(of: "Pebble", options: .caseInsensitive) != nil }
}

/// Which watch the link may use. Pure, so the rule can be tested without a radio.
///
/// Once a watch has accepted this phone, the link belongs to THAT watch. It used to take whichever
/// watch the phone happened to be connected to, which was harmless while there was only one: with
/// a second watch paired to the phone, an ordinary drop of the first moved the link to the other
/// one, overwrote the remembered identifier, and left the app asking a watch nobody had set up
/// for consent, while the first stayed unrecorded with no way back except switching the second
/// one's Bluetooth off.
enum WatchPeerChoice: Equatable {
    /// The phone already holds a connection to this one, so a connect completes at once.
    case connected(UUID)
    /// Known by its stored identifier only. The connect stays pending until the watch returns.
    case stored(UUID)
    /// No handle to dial. Look for one that `accepts` allows.
    case scan

    /// - Parameters:
    ///   - bound: the watch the link belongs to, or nil while none has accepted this phone.
    ///   - stored: the last watch dialled, if this phone still has a handle for it.
    ///   - connected: connected watches that offer the companion or pairing service.
    ///   - otherConnected: connected devices found through services anything may offer (Battery,
    ///     Device Information). Asked only when needed.
    static func choose(
        bound: WatchPeer?,
        stored: UUID?,
        connected: [WatchPeer],
        otherConnected: () -> [WatchPeer]
    ) -> WatchPeerChoice {
        // A connected handle first in both cases, because a stored one resolves even when the
        // watch is out of reach and then pends with no error: a permanent "Connecting".
        guard let bound else {
            if let any = connected.first(where: \.isLikelyWatch) ?? connected.first {
                return .connected(any.id)
            }
            if let stored { return .stored(stored) }
            // Headphones and keyboards offer these services too, so a watch's name is required.
            return otherConnected().first(where: \.isLikelyWatch).map { .connected($0.id) } ?? .scan
        }
        if connected.contains(where: { $0.id == bound.id }) { return .connected(bound.id) }
        if let renumbered = connected.first(where: { accepts($0, bound: bound) }) {
            return .connected(renumbered.id)
        }
        if let stored { return .stored(stored) }
        return otherConnected().first { accepts($0, bound: bound) }
            .map { .connected($0.id) } ?? .scan
    }

    /// Whether `peer` is a watch some other link is for. Such a one is never taken, even by a link
    /// that has no watch yet and would take any. Where only a name tells and both have it, whoever
    /// dials first keeps it.
    static func belongsToAnother(
        _ peer: WatchPeer, than watch: WatchID, among known: [KnownWatch]
    ) -> Bool {
        let own = known.first { $0.id == watch }
        if own?.peripheralId == peer.id { return false }
        let others = known.filter { $0.id != watch }.compactMap(\.peer)
        if others.contains(where: { $0.id == peer.id }) { return true }
        if let mine = own?.boundPeer, accepts(peer, bound: mine) { return false }
        return others.contains { accepts(peer, bound: $0) }
    }

    /// Whether `peer` may be used while the link belongs to `bound`.
    ///
    /// The identifier is this phone's own number for the watch, not the watch's: another phone
    /// (a restored backup) has a different one, and pairing the watch again may assign a new one.
    /// The name covers both, because a watch's default name ends in its own address. A name the
    /// person chose can be on two watches, so where both serial numbers are known, they decide.
    static func accepts(_ peer: WatchPeer, bound: WatchPeer?) -> Bool {
        guard let bound else { return true }
        if peer.id == bound.id { return true }
        if let serial = peer.serialHash, let known = bound.serialHash { return serial == known }
        guard let name = bound.name else { return false }
        return peer.name == name
    }
}
