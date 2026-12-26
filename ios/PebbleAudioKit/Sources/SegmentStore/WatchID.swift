import Foundation

/// Which of the person's watches something belongs to.
///
/// The first watch is `w1`, and everything recorded before a second one could be added is its.
/// It is never written down (`stored` is nil for it), so files made by older builds, and the
/// ones a phone with a single watch goes on making, say the same thing in the same bytes.
public struct WatchID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let first = WatchID(rawValue: "w1")

    /// The watch a stored value names; nil is the first watch.
    public init(stored: String?) { self = stored.map(WatchID.init(rawValue:)) ?? .first }

    /// What to store for this watch: nil for the first.
    public var stored: String? { self == .first ? nil : rawValue }

    public var description: String { rawValue }
}

extension SegmentMeta {
    /// The watch that made this recording.
    public var watch: WatchID { WatchID(stored: watchId) }
}
