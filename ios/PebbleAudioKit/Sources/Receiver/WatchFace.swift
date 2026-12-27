import Foundation
import SegmentStore
import WireProtocol

/// What the app reads about "the watch": the one in use, whichever that is right now.
///
/// Screens, the widget, the heartbeat and the link's fault reader hold on to these subjects for as
/// long as the app runs, so they have to stay the same ones when another watch takes over. Each
/// follows the same subject of the watch in use without a moment in between, so reading one is
/// exactly reading the watch's own.
public final class WatchFace: Sendable {
    public let state = StateSubject<ReceiverSessionState>(.disconnected)
    public let watchServiceState = StateSubject<Int?>(nil)
    public let streamEvidence = StateSubject<StreamEvidence>(.none)
    public let watchInfo = StateSubject<InfoSnapshot?>(nil)
    public let orphanedFrameCount = StateSubject<Int>(0)
    public let lastProtocolError = StateSubject<ErrorMessage?>(nil)
    public let grantedProtoVersion = StateSubject<Int?>(nil)
    public let deviceName = StateSubject<String?>(nil)
    public let watchBatteryPercent = StateSubject<Int?>(nil)
    public let watchFirmwareRevision = StateSubject<String?>(nil)
    public let watchHardware = StateSubject<WatchHardware>(WatchHardware())
    /// Which watch all of this is about. When another watch takes over this changes last, so by
    /// then everything else here is that watch's.
    public let watch = StateSubject<WatchBuild>(WatchBuild(id: .first))

    /// A watch, its board, and the build it runs, as one value: read one by one while another
    /// watch takes over, the build of one could end up beside the board of the other.
    public struct WatchBuild: Equatable, Sendable {
        public var id: WatchID
        public var hardware = WatchHardware()
        /// See `AudioGattLink.watchFirmwareRevision`.
        public var firmwareRevision: String?
        /// Major, minor, and patch from its INFO. Zero is a watch that does not say.
        public var versionPacked: UInt32?

        public init(
            id: WatchID, hardware: WatchHardware = WatchHardware(), firmwareRevision: String? = nil,
            versionPacked: UInt32? = nil
        ) {
            self.id = id
            self.hardware = hardware
            self.firmwareRevision = firmwareRevision
            self.versionPacked = versionPacked
        }
    }

    private let following = Locked<(watch: WatchReceiver, observations: [Observation])?>(nil)

    func follow(_ watch: WatchReceiver) {
        following.withLock { following in
            guard following?.watch !== watch else { return }
            for observation in following?.observations ?? [] { observation.cancel() }
            let build = Locked(
                WatchBuild(
                    id: watch.id, hardware: watch.link.watchHardware.value,
                    firmwareRevision: watch.link.watchFirmwareRevision.value,
                    versionPacked: watch.session.watchInfo.value?.fwVersionPacked))
            let published = self.watch
            following = (watch, [
                mirror(watch.session.state, into: state),
                mirror(watch.session.watchServiceState, into: watchServiceState),
                mirror(watch.session.streamEvidence, into: streamEvidence),
                mirror(watch.session.watchInfo, into: watchInfo),
                mirror(watch.session.orphanedFrameCount, into: orphanedFrameCount),
                mirror(watch.session.lastProtocolError, into: lastProtocolError),
                mirror(watch.session.grantedProtoVersion, into: grantedProtoVersion),
                mirror(watch.name, into: deviceName),
                mirror(watch.link.watchBatteryPercent, into: watchBatteryPercent),
                mirror(watch.link.watchFirmwareRevision, into: watchFirmwareRevision),
                mirror(watch.link.watchHardware, into: watchHardware),
                watch.link.watchHardware.observe { hardware in
                    build.withLock { $0.hardware = hardware; published.value = $0 }
                },
                watch.link.watchFirmwareRevision.observe { revision in
                    build.withLock { $0.firmwareRevision = revision; published.value = $0 }
                },
                watch.session.watchInfo.observe { info in
                    build.withLock { $0.versionPacked = info?.fwVersionPacked; published.value = $0 }
                },
            ])
        }
    }

    private func mirror<Value>(
        _ source: StateSubject<Value>, into subject: StateSubject<Value>
    ) -> Observation {
        source.observe { subject.value = $0 }
    }
}
