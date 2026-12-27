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

    private let following = Locked<(watch: WatchReceiver, observations: [Observation])?>(nil)

    func follow(_ watch: WatchReceiver) {
        following.withLock { following in
            guard following?.watch !== watch else { return }
            for observation in following?.observations ?? [] { observation.cancel() }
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
            ])
        }
    }

    private func mirror<Value>(
        _ source: StateSubject<Value>, into subject: StateSubject<Value>
    ) -> Observation {
        source.observe { subject.value = $0 }
    }
}
