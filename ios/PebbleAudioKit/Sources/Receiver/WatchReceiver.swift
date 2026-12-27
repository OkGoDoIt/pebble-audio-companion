import Foundation
import SegmentStore
import WireProtocol

/// Everything this phone runs for one watch: its link, its session, and its place in its stream.
///
/// Each watch has all of its own, so nothing one does (a lost link, a failed write, a
/// checkpoint) can touch the other. What decides which of them records is `WatchReceivers`.
final class WatchReceiver: Sendable {
    /// What the watch is here for.
    enum Role: Sendable {
        /// It records, and the app speaks for it.
        case inUse
        /// It has been told to record, and is in use as soon as its first audio is stored.
        case takingOver
        /// It records along with the one in use, because it is not clear which of them is worn.
        case alongside
        /// Connected, its microphone off, waiting to be picked up.
        case parked
        /// It is being asked whether it accepts this phone.
        case asking
    }

    let id: WatchID
    let link: any AudioGattLink
    let session: AudioReceiverSession
    let resumeStore: any ReceiverResumeStore
    let role: Locked<Role>
    /// Allows the session exactly one prompt on the watch to switch background audio on. Only a
    /// person's own tap arms it; reconnecting by itself never does.
    let enablePrompt: OneTimePermission
    /// What to call this watch: the name given in the app, otherwise the link's.
    let name = StateSubject<String?>(nil)

    private let givenName = Locked<String?>(nil)
    private let task = Locked<Task<Void, Never>?>(nil)
    private let observations = Locked<[Observation]>([])

    init(
        id: WatchID, link: any AudioGattLink, session: AudioReceiverSession,
        resumeStore: any ReceiverResumeStore, role: Locked<Role>, enablePrompt: OneTimePermission
    ) {
        self.id = id
        self.link = link
        self.session = session
        self.resumeStore = resumeStore
        self.role = role
        self.enablePrompt = enablePrompt
    }

    /// Tells the list about this watch, for as long as this receiver exists.
    func report(to list: WatchList) {
        let id = id
        observations.value = [
            link.connectionState.observe { state in list.update(id) { $0.isLinked = state == .ready } },
            link.watchBatteryPercent.observe { value in list.update(id) { $0.batteryPercent = value } },
            link.watchFirmwareRevision.observe { value in list.update(id) { $0.firmwareRevision = value } },
            session.state.observe { value in list.update(id) { $0.session = value } },
            session.watchServiceState.observe { value in list.update(id) { $0.serviceState = value } },
            link.deviceName.observe { [name, givenName] value in name.value = givenName.value ?? value },
        ]
    }

    /// Keeps one more observation for as long as this receiver exists.
    func keep(_ observation: Observation) { observations.withLock { $0.append(observation) } }

    func setGivenName(_ given: String?) {
        guard givenName.value != given else { return }
        givenName.value = given
        name.value = given ?? link.deviceName.value
    }

    // --- the session ---------------------------------------------------------------------------

    var isRunning: Bool { task.withLock { $0 != nil } }

    func start() {
        task.withLock { task in
            guard task == nil else { return }
            task = session.start()
        }
    }

    func stop() {
        enablePrompt.disarm()
        task.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// Ends the session and the connection, and waits until its recording is closed and its place
    /// in the stream saved, so that what follows can clear them.
    func close() async {
        let running = task.value
        stop()
        link.disconnect()
        await running?.value
    }
}

/// Permission to do something once, used up by doing it.
final class OneTimePermission: Sendable {
    private let armed = Locked(false)

    var isArmed: Bool { armed.value }
    func arm() { armed.value = true }
    func disarm() { armed.value = false }

    func consume() -> Bool {
        armed.withLock { armed in
            defer { armed = false }
            return armed
        }
    }
}

/// Says when audio of a watch that may be taking over has been stored. Everything else passes through.
struct StoredAudioSink: SegmentSink {
    let downstream: any SegmentSink
    let tells: @Sendable () -> Bool
    let onStored: @Sendable () async -> Void

    @discardableResult
    func openSegment(
        start: StreamStart, receivedAtMs: Int64, provenance: SegmentProvenance?
    ) async throws -> StreamContinuation? {
        try await downstream.openSegment(
            start: start, receivedAtMs: receivedAtMs, provenance: provenance)
    }

    func appendFrames(streamId: UInt32, frames: [SegmentFrame]) async throws -> [SegmentFrame] {
        let accepted = try await downstream.appendFrames(streamId: streamId, frames: frames)
        if !accepted.isEmpty, tells() { await onStored() }
        return accepted
    }

    func recordGap(streamId: UInt32, gap: GapRecord) async throws {
        try await downstream.recordGap(streamId: streamId, gap: gap)
    }

    func noteStreamTime(streamId: UInt32, sampleIndex: UInt64, wallMs: Int64) async throws {
        try await downstream.noteStreamTime(
            streamId: streamId, sampleIndex: sampleIndex, wallMs: wallMs)
    }

    func noteCapturedBy(_ source: CapturedByMeta) async {
        await downstream.noteCapturedBy(source)
    }

    func closeSegment(reason: SegmentCloseReason) async throws {
        try await downstream.closeSegment(reason: reason)
    }

    func flush() async throws { try await downstream.flush() }
}
