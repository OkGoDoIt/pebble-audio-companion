import Foundation
import SegmentStore

/// One of the person's watches, as this phone knows it.
public struct KnownWatch: Codable, Equatable, Sendable, Identifiable {
    /// What recordings are filed under. Never reused for another watch, except the first one's,
    /// which stands for "the watch" on a phone that only ever has one at a time.
    public let id: WatchID
    /// This phone's Bluetooth identifier for it, or nil while none has been dialled.
    public var peripheralId: UUID?
    /// The name it goes by. Not unique, and the person can change it, so never identity.
    public var name: String?
    /// Whether it has accepted this phone. See `AudioGattLink.watchAcceptedPhone`.
    public var hasAccepted: Bool
    /// The person picked this very watch from a list, so its link is for it from the start and
    /// never tries another. A link that finds its own first watch is free until one accepts.
    public var isChosen: Bool
    /// What it has said about which watch it is, or nil before it has said anything.
    public var hardware: WatchHardware?

    public init(
        id: WatchID, peripheralId: UUID? = nil, name: String? = nil, hasAccepted: Bool = false,
        isChosen: Bool = false, hardware: WatchHardware? = nil
    ) {
        self.id = id
        self.peripheralId = peripheralId
        self.name = name
        self.hasAccepted = hasAccepted
        self.isChosen = isChosen
        self.hardware = hardware
    }

    /// The watch as Bluetooth would show it, or nil while none has been dialled.
    var peer: WatchPeer? {
        peripheralId.map { WatchPeer(id: $0, name: name, serialHash: hardware?.serialHash) }
    }

    /// The one watch its link may use, or nil while the link may take any.
    var boundPeer: WatchPeer? { hasAccepted || isChosen ? peer : nil }
}

/// Which watch is in use, and since when.
public struct ActiveWatch: Codable, Equatable, Sendable {
    public var id: WatchID
    /// When it took over (epoch ms), or nil when no other watch was ever in use before it.
    public var sinceMs: Int64?

    public init(id: WatchID, sinceMs: Int64? = nil) {
        self.id = id
        self.sinceMs = sinceMs
    }
}

/// The watches this phone receives from.
///
/// Read synchronously at launch, because Core Bluetooth hands back a relaunched app's connections
/// before anything asynchronous (the database included) can have run. There is always a first
/// watch, blank on a phone that has not met one yet.
///
/// Publishes and writes only when something changed.
public final class WatchRegistry: @unchecked Sendable {
    public let watches: StateSubject<[KnownWatch]>
    /// The watch in use: the one that records, and the one the app speaks for.
    public let active: StateSubject<ActiveWatch>

    private struct Stored: Codable, Equatable {
        var watches: [KnownWatch]
        /// The number the next added watch gets. Kept, not derived: a removed watch's recordings
        /// still carry its id.
        var nextNumber: Int
        var active: ActiveWatch
    }

    private let defaults: UserDefaults
    private let nowMs: @Sendable () -> Int64
    private let lock = NSLock()
    private var stored: Stored

    private static let key = "watch_registry"
    /// The first watch's identifier and name stay where every build before this one kept them,
    /// and stay the truth about it: going back to an older build finds the same watch, and what
    /// that build changed is picked up on the way forward again.
    private static let firstIdentifierKey = "ios_audio_companion_peripheral_identifier"
    private static let firstNameKey = "ios_audio_companion_peripheral_name"
    /// Set from dialling a new watch until it accepts this phone. Absent on every phone set up
    /// before it existed, whose watch did.
    private static let firstUnconfirmedKey = "ios_audio_companion_peripheral_unconfirmed"

    public init(
        defaults: UserDefaults = .standard,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.nowMs = nowMs
        var stored = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
            ?? Stored(watches: [], nextNumber: 2, active: ActiveWatch(id: .first))
        let known = stored.watches.first { $0.id == .first }
        // One that was still being asked when the app ended was never added.
        stored.watches.removeAll { $0.id == .first || !$0.hasAccepted }
        stored.watches.insert(Self.firstWatch(known, in: defaults), at: 0)
        if !stored.watches.contains(where: { $0.id == stored.active.id }) {
            stored.active = ActiveWatch(id: .first)
        }
        self.stored = stored
        self.watches = StateSubject(stored.watches)
        self.active = StateSubject(stored.active)
    }

    private static func firstWatch(_ known: KnownWatch?, in defaults: UserDefaults) -> KnownWatch {
        let peripheralId = defaults.string(forKey: firstIdentifierKey).flatMap(UUID.init(uuidString:))
        // What was learned about the watch holds only for that watch.
        var watch = known?.peripheralId == peripheralId ? known ?? KnownWatch(id: .first)
            : KnownWatch(id: .first)
        watch.peripheralId = peripheralId
        watch.name = defaults.string(forKey: firstNameKey)
        watch.hasAccepted = peripheralId != nil && !defaults.bool(forKey: firstUnconfirmedKey)
        return watch
    }

    public func watch(_ id: WatchID) -> KnownWatch? {
        lock.withLock { stored.watches.first { $0.id == id } }
    }

    /// Changes what is known about one watch. An id that is not here (it was just removed) is left
    /// out rather than brought back.
    func update(_ id: WatchID, _ change: (inout KnownWatch) -> Void) {
        mutate { stored in
            guard let index = stored.watches.firstIndex(where: { $0.id == id }) else { return }
            change(&stored.watches[index])
        }
    }

    /// Files a watch the person picked. On a phone with none it takes the first place, as a watch
    /// set up any other way does; otherwise it gets an id no watch has had. Until it accepts this
    /// phone it is only being asked, and the next launch leaves it out.
    @discardableResult
    public func add(peripheralId: UUID, name: String?) -> WatchID {
        var id = WatchID.first
        mutate { stored in
            if stored.watches.count == 1, stored.watches[0].peripheralId == nil {
                stored.watches[0] = KnownWatch(
                    id: .first, peripheralId: peripheralId, name: name, isChosen: true)
                return
            }
            id = WatchID(rawValue: "w\(stored.nextNumber)")
            stored.nextNumber += 1
            stored.watches.append(
                KnownWatch(id: id, peripheralId: peripheralId, name: name, isChosen: true))
        }
        return id
    }

    /// Forgets which watch this was. Its recordings stay. The first watch leaves its place empty
    /// for the next one; any other leaves the list. If it was in use, a watch that is left is now.
    public func forget(_ id: WatchID) {
        let now = nowMs()
        mutate { stored in
            if id == .first {
                stored.watches[0] = KnownWatch(id: .first)
            } else {
                stored.watches.removeAll { $0.id == id }
            }
            guard stored.active.id == id,
                let left = stored.watches.first(where: { $0.peripheralId != nil })?.id
                    ?? (id == .first ? nil : .first)
            else { return }
            stored.active = ActiveWatch(id: left, sinceMs: now)
        }
    }

    /// Puts another watch in use. One already in use keeps its time, and one that is not here is
    /// refused.
    func activate(_ id: WatchID) {
        let now = nowMs()
        mutate { stored in
            guard stored.active.id != id, stored.watches.contains(where: { $0.id == id }) else { return }
            stored.active = ActiveWatch(id: id, sinceMs: now)
        }
    }

    private func mutate(_ change: (inout Stored) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let before = stored
        change(&stored)
        guard stored != before else { return }
        save(stored, firstChanged: stored.watches[0] != before.watches[0])
        // Inside the lock: two changes racing must not publish in the other order.
        watches.value = stored.watches
        active.value = stored.active
    }

    private func save(_ value: Stored, firstChanged: Bool) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: Self.key) }
        guard firstChanged else { return }
        let first = value.watches[0]
        set(first.peripheralId?.uuidString, forKey: Self.firstIdentifierKey)
        set(first.name, forKey: Self.firstNameKey)
        set(first.peripheralId != nil && !first.hasAccepted ? true : nil, forKey: Self.firstUnconfirmedKey)
    }

    private func set(_ value: Any?, forKey key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}
