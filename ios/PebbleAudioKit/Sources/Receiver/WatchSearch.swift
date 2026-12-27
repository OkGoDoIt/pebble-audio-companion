import Foundation

/// The rules of looking for a watch to add: what to check, when, and when to give up on it. The
/// radio half is `WatchFinder`; this half is a value, so it can be tested without one.
///
/// A watch is checked by connecting and asking for the audio service, one at a time, and let go
/// again whatever the answer. A "no" is asked again for as long as the person is looking, because
/// it is the answer that changes: they may be installing the firmware right now, and iOS can go on
/// answering from what it saved before a flash until the watch tells it otherwise.
struct WatchSearch {
    private struct Entry {
        var watch: SeenWatch
        /// When it may be checked next, or nil once it has been found to have the service.
        var checkAtMs: Int64?
    }

    private var entries: [Entry] = []
    /// The watch being checked, and when to stop waiting for it.
    private(set) var checking: (id: UUID, untilMs: Int64)?

    var seen: [SeenWatch] { entries.map(\.watch) }

    /// A connect has no timeout of its own, and one watch out of reach must not hold up the rest.
    static let checkTimeoutMs: Int64 = 10_000
    static let recheckMs: Int64 = 10_000

    /// A watch turned up, or turned up again with more to say about itself. What it said before
    /// is kept where it says nothing now.
    mutating func saw(_ peer: WatchPeer, hardware: WatchHardware? = nil, atMs: Int64) {
        let index = entries.firstIndex { $0.watch.peer.id == peer.id } ?? {
            entries.append(Entry(watch: SeenWatch(peer: peer), checkAtMs: atMs))
            return entries.count - 1
        }()
        let known = entries[index].watch.peer
        entries[index].watch.peer = WatchPeer(
            id: peer.id, name: peer.name ?? known.name, serialHash: peer.serialHash ?? known.serialHash)
        if let platform = hardware?.platform { entries[index].watch.hardware.platform = platform }
        if let revision = hardware?.revision { entries[index].watch.hardware.revision = revision }
        if let model = hardware?.modelNumber { entries[index].watch.hardware.modelNumber = model }
    }

    /// Which watches the phone holds a connection to now. `busy` are the ones this search is, or
    /// was just, connected to itself: they say nothing about how things were before.
    mutating func connected(_ ids: Set<UUID>, busy: Set<UUID>) {
        for index in entries.indices where !busy.contains(entries[index].watch.peer.id) {
            entries[index].watch.isConnected = ids.contains(entries[index].watch.peer.id)
        }
    }

    /// The watch to connect to now, if it is time for one. Never one that is already on the list:
    /// a link owns that connection.
    mutating func next(atMs: Int64, known: [KnownWatch]) -> UUID? {
        guard checking == nil else { return nil }
        let due = entries.filter {
            guard let at = $0.checkAtMs, at <= atMs else { return false }
            return !WatchesToAdd.isKnown($0.watch.peer, known)
        }
        // The one that has waited longest, so one that keeps failing cannot starve the others.
        guard let entry = due.min(by: { ($0.checkAtMs ?? 0) < ($1.checkAtMs ?? 0) }) else { return nil }
        checking = (entry.watch.peer.id, atMs + Self.checkTimeoutMs)
        return entry.watch.peer.id
    }

    /// The check is over. `hasAudio` is nil when the watch could not be asked, which leaves what
    /// was known about it as it was.
    mutating func checked(_ id: UUID, hasAudio: Bool?, atMs: Int64) {
        if checking?.id == id { checking = nil }
        guard let index = entries.firstIndex(where: { $0.watch.peer.id == id }) else { return }
        if let hasAudio { entries[index].watch.hasAudio = hasAudio }
        entries[index].checkAtMs = entries[index].watch.hasAudio == true ? nil : atMs + Self.recheckMs
    }

    /// The watch whose check has run out of time.
    func expired(atMs: Int64) -> UUID? {
        checking.flatMap { $0.untilMs <= atMs ? $0.id : nil }
    }
}
