import SegmentStore

/// Where the receivers get a link to each watch, and what looks for watches to add. The phone's is
/// `WatchCentral`; a test hands in links of its own.
public protocol WatchLinks: AnyObject, Sendable {
    /// The link for one watch, made on first use and the same one from then on.
    func gattLink(for watch: WatchID) -> any AudioGattLink
    /// Lets go of a watch that was removed: its connection, and its link.
    func removeLink(for watch: WatchID)

    /// What looking has turned up. Empty until `startLooking()`.
    var watchesToAdd: StateSubject<WatchesToAdd> { get }
    /// Why the radio cannot be used, or nil when it can or has not said yet.
    var radioFault: StateSubject<ConnectFailureKind?> { get }
    func startLooking()
    func stopLooking()
}

/// One link that is always for the one watch, for a setup that can have no other.
public final class OneWatchLink: WatchLinks {
    private let link: any AudioGattLink
    public let watchesToAdd = StateSubject(WatchesToAdd())
    public let radioFault = StateSubject<ConnectFailureKind?>(nil)

    public init(_ link: any AudioGattLink) { self.link = link }

    public func gattLink(for watch: WatchID) -> any AudioGattLink { link }
    public func removeLink(for watch: WatchID) {}
    public func startLooking() {}
    public func stopLooking() {}
}

#if canImport(CoreBluetooth)
extension WatchCentral: WatchLinks {
    public func gattLink(for watch: WatchID) -> any AudioGattLink { link(for: watch) }
}
#endif
