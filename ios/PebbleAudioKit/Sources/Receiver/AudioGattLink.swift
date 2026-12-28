import Foundation
import SegmentStore

// Port of `core/transport/.../AudioGattLink.kt` — the platform seam (implementation plan 6.1).
// Implemented by `CoreBluetoothAudioGattLink`; the receiver session never touches BLE APIs
// directly, which keeps it testable with scripted byte streams.

/// BLE link connection state as seen by the receiver session.
public enum LinkState: Sendable, Equatable {
    case disconnected
    case connecting

    /// Connected, services discovered, characteristics resolved, notifications subscribable.
    case ready
}

/// Why a connection attempt failed, classified from the platform's own error codes (CoreBluetooth
/// `CBError`/`CBATTError` domains) — never from a localized message string. The UI copy layer maps
/// each kind to plain, actionable language; the raw `ConnectFailure.detail` is kept only for logs
/// and support reports, never shown as primary status text.
public enum ConnectFailureKind: Sendable, Equatable {
    /// Bluetooth is switched off on the phone.
    case bluetoothOff

    /// The app lacks Bluetooth permission.
    case bluetoothUnauthorized

    /// Bluetooth LE is unavailable on this device / in this state.
    case bluetoothUnavailable

    /// Couldn't reach the watch (connect failed or the handshake stalled).
    case watchUnreachable

    /// The watch's GATT server rejected an ATT operation (write/read not permitted, insufficient
    /// encryption/authentication). In practice this is almost always a **stale iOS GATT cache**
    /// after a firmware update — the phone wrote to a handle that moved — and clears when the OS
    /// re-discovers (Bluetooth off/on or re-pair). It does not self-heal by retrying the same
    /// cached handles.
    case linkRejected

    /// The watch answered, but it does not offer the audio-companion service (or its
    /// characteristics): stock PebbleOS, or an official update that replaced the audio firmware.
    /// Retrying keeps its usual backoff, so a watch that has just been flashed is picked up again
    /// on its own; the fix the person can make is installing the audio firmware.
    case audioServiceMissing

    /// Anything not otherwise classified.
    case unknown
}

/// A classified connection failure plus the raw platform detail (diagnostics only).
public struct ConnectFailure: Sendable, Equatable {
    public let kind: ConnectFailureKind
    public let detail: String?

    public init(kind: ConnectFailureKind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }
}

/// The platform seam. All BLE specifics live behind this protocol so the whole receiver is
/// testable with fakes on any platform.
public protocol AudioGattLink: Sendable {
    var connectionState: StateSubject<LinkState> { get }

    /// Last platform BLE failure, if the current disconnected state followed an error.
    var lastFailure: StateSubject<ConnectFailure?> { get }

    /// The advertised name of the watch this link is bound to ("Pebble 4F21"), or nil
    /// when no watch has ever been seen. Published rather than fetched: the name arrives with
    /// discovery, long after the settings screen has drawn itself. Links that cannot name their
    /// peer (fakes, command-line tools) keep the default and never publish one.
    var deviceName: StateSubject<String?> { get }

    /// The watch's own battery level, 0-100, from the standard Battery Service it hosts
    /// alongside the companion service; nil until one has been read. Published because it is
    /// the one instrument this app has for judging the WATCH'S battery: logged at every change
    /// and in every heartbeat, it turns a night of flight-recorder lines into a percent-per-hour
    /// figure against whatever the watch was doing at the time. Links that cannot read it
    /// (fakes, command-line tools) keep the default and never publish one.
    var watchBatteryPercent: StateSubject<Int?> { get }

    /// The watch's exact firmware build ("v4.41.0-678-g49b06928d"), from the Firmware Revision
    /// String of the standard Device Information Service; nil until one has been read. The
    /// companion Info characteristic carries only major.minor.patch, which every build on the
    /// branch shares, so this is the one value that can say whether a published build is newer.
    /// Links that cannot read it (fakes, command-line tools) keep the default.
    var watchFirmwareRevision: StateSubject<String?> { get }

    /// Which watch this is, from what it has said about itself: its board above all, which is what
    /// a firmware update has to match. Kept between launches where the link remembers its watch.
    /// Links that cannot tell (fakes, command-line tools) keep the default, with nothing known.
    var watchHardware: StateSubject<WatchHardware> { get }

    /// Which watch and firmware are at the other end now, for the recordings made from it. Unlike
    /// `watchFirmwareRevision`, which goes on saying what was last read, the firmware is nil until
    /// it has been read on this connection: the last one may have ended with an update.
    var capturedBy: CapturedByMeta { get }

    /// Reads the Info characteristic (raw 20-byte snapshot).
    func readInfo() async throws -> [UInt8]

    /// Writes one complete control request message to the Control characteristic.
    func writeControl(_ message: [UInt8]) async throws

    /// One emission per Control notification (one complete message each).
    var controlNotifications: AsyncStream<[UInt8]> { get }

    /// One emission per Data notification (one complete message each).
    var dataNotifications: AsyncStream<[UInt8]> { get }

    /// Expresses the intent to hold a GATT connection, and starts working towards one.
    ///
    /// Idempotent and non-destructive: a live or in-progress link is left alone, so it is safe on
    /// every launch and foreground entry. It never asks the watch to enable Background Audio —
    /// that prompt has its own one-shot arming (plan 4.2). Default no-op for links that cannot
    /// dial (fakes, command-line tools).
    func connect()

    /// Drops the GATT connection (the platform may keep the underlying ACL link for other
    /// apps). No-op when already disconnected; `connectionState` moves to Disconnected.
    func disconnect()

    /// Forces a fresh GATT connection without giving up the intent to stay connected: drop the
    /// current (possibly stale) connection and immediately reconnect, re-running discovery,
    /// subscription and authorization. The receiver session calls this when keepalive pings go
    /// unanswered — a half-dead connection the platform still reports as connected. Default
    /// no-op for links that cannot self-heal.
    func resync()

    /// `resync()` for a rebuild the APP decided on rather than one a person asked for.
    ///
    /// The difference is the stale-cache latch. `resync()` is "Reconnect": it deliberately clears
    /// `awaitingUserRecovery` because the user has asked for this attempt and is watching it. An
    /// automatic retry must not, or the one failure that latch exists for — a stale iOS GATT cache
    /// that can only re-fail the identical handshake — becomes a permanent radio-spinning loop.
    /// Defaults to `resync()` for links with no such latch (fakes, command-line tools).
    func resyncAutomatically()

    /// The watch at the other end has authorized this phone. From here on the link belongs to that
    /// watch and never moves to another one the phone is also connected to. Default no-op for
    /// links that only ever have one peer.
    func watchAcceptedPhone()

    /// Forgets which watch this link belongs to, so the next `connect()` may take another one:
    /// the person has said they are done with it. Default no-op, as above.
    func forgetWatch()

    /// Whether this watch is paired but not in use, so that nothing is lost while it is away. The
    /// link still connects whenever the watch is in reach, and only does less in between. Default
    /// no-op for links that do nothing in between.
    func setIdle(_ isIdle: Bool)
}

/// One shared, permanently-nil subject for links that never learn a peer name. Shared on
/// purpose: a computed property that minted a new subject per access would hand every
/// subscriber its own stream and silently drop the (correct) nil.
private let unnamedDevice = StateSubject<String?>(nil)
/// Same reasoning, for links that never read the watch's battery.
private let unknownWatchBattery = StateSubject<Int?>(nil)
/// Same reasoning, for links that never read the watch's firmware revision.
private let unknownFirmwareRevision = StateSubject<String?>(nil)
/// Same reasoning, for links that never learn which watch they have.
private let unknownHardware = StateSubject<WatchHardware>(WatchHardware())

public extension AudioGattLink {
    var deviceName: StateSubject<String?> { unnamedDevice }
    var watchBatteryPercent: StateSubject<Int?> { unknownWatchBattery }
    var watchFirmwareRevision: StateSubject<String?> { unknownFirmwareRevision }
    var watchHardware: StateSubject<WatchHardware> { unknownHardware }
    var capturedBy: CapturedByMeta {
        CapturedByMeta(hardware: watchHardware.value.revision, firmware: watchFirmwareRevision.value)
    }
    func connect() {}
    func disconnect() {}
    func resync() {}
    func resyncAutomatically() { resync() }
    func watchAcceptedPhone() {}
    func forgetWatch() {}
    func setIdle(_: Bool) {}
}
