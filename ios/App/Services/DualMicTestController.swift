import CompanionRuntime
import Foundation
import Observation
import Receiver
import UIKit
import WireProtocol

/// Diagnostics · Two-microphone test: what the screen shows, over the recorder that does the work
/// and the folder the clips are in. It runs nothing of its own; it follows values that others
/// publish when they change.
@MainActor @Observable
final class DualMicTestController {
    static let shared = DualMicTestController()

    /// The connected watch can do the test, or there are clips to look at. Once true it stays
    /// true until the app is relaunched, so a dropped link cannot take the row, and with it the
    /// screen, away in the middle of a copy.
    private(set) var isAvailable = false
    private(set) var connected = false
    private(set) var supported = false
    private(set) var phase: DualMicTestRecorder.Phase = .idle
    private(set) var clips: [DualMicClip] = []
    /// Stop was pressed; the clip under way is still being finished.
    private(set) var finishing = false
    private(set) var condition: DualMicCondition = .quietRoom
    var keepRecording = false

    @ObservationIgnored private var store: DualMicClipStore?
    @ObservationIgnored private var recorder: DualMicTestRecorder?
    @ObservationIgnored private var followers: [Task<Void, Never>] = []
    @ObservationIgnored private var keepsScreenOn = false

    /// Recording goes on, clip after clip, until Stop.
    var repeats: Bool { condition.canRepeat && keepRecording }
    var canRecord: Bool { connected && supported && !phase.isActive }
    /// Up next, or being read now: it moves on when the clip of it is saved.
    var passage: DualMicPassage? { condition.nextPassage(after: clips) }
    /// Every passage has been read under this condition, and they are coming round again.
    var allRead: Bool {
        guard let passage else { return false }
        return clips.contains {
            $0.info.condition == condition.rawValue && $0.info.passageId == passage.id
        }
    }

    func count(of condition: DualMicCondition) -> Int {
        clips.count { $0.info.condition == condition.rawValue }
    }

    // MARK: - Wiring

    /// `keepAwake` is called while a test is under way, and at no other time.
    func start(
        receiver: ReceiverService, clock: any ReceiverClock,
        keepAwake: @escaping @Sendable () -> Void
    ) {
        guard followers.isEmpty else { return }
        #if DEBUG
        if startPreview() { return }
        #endif
        let store = DualMicClipStore(directory: DualMicClipStore.defaultDirectory())
        follow(
            store: store,
            recorder: DualMicTestRecorder(
                link: receiver, store: store, clock: clock,
                watchFirmware: {
                    receiver.watchFirmwareRevision.value ?? receiver.watchInfo.value?.fwVersionText
                },
                appBuild: "\(BuildInfo.gitRevision) \(BuildInfo.builtAtISO8601)",
                keepAwake: keepAwake,
                log: { AppRuntimeLog.shared.record("mictest  \($0)") }))
        followers.append(Task { [weak self] in
            for await state in receiver.state.stream() {
                self?.update(\.connected, to: state == .authorized || state.isStreaming)
            }
        })
        followers.append(Task { [weak self] in
            for await info in receiver.watchInfo.stream() {
                // Nil between connections says nothing about the watch.
                guard let info else { continue }
                self?.setSupported(
                    info.watchCapabilities & ProtocolConstants.capabilityDualMicTest != 0)
            }
        })
    }

    private func follow(store: DualMicClipStore, recorder: DualMicTestRecorder) {
        self.store = store
        self.recorder = recorder
        followers.append(Task { [weak self] in
            for await clips in store.clips.stream() {
                self?.update(\.clips, to: clips)
                if !clips.isEmpty { self?.update(\.isAvailable, to: true) }
            }
        })
        followers.append(Task { [weak self] in
            for await phase in recorder.phase.stream() { self?.show(phase) }
        })
        Task.detached(priority: .utility) { store.reload() }
    }

    private func setSupported(_ value: Bool) {
        update(\.supported, to: value)
        if value { update(\.isAvailable, to: true) }
    }

    private func show(_ phase: DualMicTestRecorder.Phase) {
        // A recording is up to 48 seconds of reading without a touch, and the copy after it needs
        // the app running: the screen stays on for exactly that long.
        if phase.isActive != keepsScreenOn {
            keepsScreenOn = phase.isActive
            UIApplication.shared.isIdleTimerDisabled = phase.isActive
        }
        // Felt when the reading can stop. Not when it starts: that would be in the recording.
        if case .recording = self.phase, case .copying = phase, condition.hasPassage {
            Haptics.captureEnded()
        }
        update(\.phase, to: phase)
        if !phase.isActive { update(\.finishing, to: false) }
    }

    /// Observation publishes every write, so only a change is written.
    private func update<Value: Equatable>(
        _ path: ReferenceWritableKeyPath<DualMicTestController, Value>, to value: Value
    ) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    // MARK: - Actions

    func choose(_ condition: DualMicCondition) {
        guard !phase.isActive, condition != self.condition else { return }
        self.condition = condition
        // How the last test ended belongs to the condition it was made under.
        phase = .idle
    }

    func record() {
        guard canRecord, let recorder else { return }
        phase = .starting
        let request = DualMicTestRecorder.Request(
            condition: condition, passage: passage,
            keepRecording: repeats)
        Task { await recorder.record(request) }
    }

    /// Ends the recording now and keeps it; recording on and on ends with it.
    func finish() {
        guard let recorder else { return }
        finishing = true
        Task { await recorder.finish() }
    }

    func cancel() {
        guard let recorder else { return }
        Task { await recorder.cancel() }
    }

    func delete(_ clip: DualMicClip) { store?.delete(clip) }
    func deleteAll() { store?.deleteAll() }
}

#if DEBUG
// MARK: - Preview

/// `-dualmic.preview <state>` opens the screen in one state without a watch, for reviewing it in
/// the Simulator: ready, noisy, unavailable, recording, copying, waiting, saved, savedlost,
/// failed, conversation, speaker, stopping, find, or empty. `live` runs the real recorder against
/// a stand-in watch.
enum DualMicPreview {
    static var state: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-dualmic.preview"), index + 1 < args.count else {
            return nil
        }
        return args[index + 1]
    }
}

extension DualMicTestController {
    fileprivate func startPreview() -> Bool {
        guard let state = DualMicPreview.state else { return false }
        let store = DualMicClipStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("MicTestsPreview", isDirectory: true))
        store.deleteAll()
        isAvailable = true
        connected = state != "unavailable"
        supported = true
        if state != "empty" { Self.addSampleClips(to: store) }
        if state == "live" {
            follow(
                store: store,
                recorder: DualMicTestRecorder(
                    link: DualMicPreviewLink(), store: store, watchFirmware: { "v4.48.0-preview" },
                    appBuild: "preview"))
            return true
        }
        // One published state and no recorder: the buttons do nothing.
        store.reload()
        self.store = store
        clips = store.clips.value
        let soon = Int64(Date().addingTimeInterval(27.5).timeIntervalSince1970 * 1_000)
        switch state {
        case "noisy": condition = .noisyRoom
        case "recording": phase = .recording(endsAtMs: soon)
        case "copying": phase = .copying(percent: 43, waiting: false)
        case "waiting": phase = .copying(percent: 43, waiting: true)
        case "saved": if let newest = clips.first { phase = .saved(newest) }
        case "savedlost": if let lost = clips.first(where: \.lostAudio) { phase = .saved(lost) }
        case "failed": phase = .failed(.refused)
        case "conversation": condition = .conversation
        case "speaker":
            condition = .speakerPlayback
            keepRecording = true
        case "stopping":
            condition = .speakerPlayback
            keepRecording = true
            finishing = true
            phase = .copying(percent: 68, waiting: false)
        case "find": condition = .findMicrophones
        default: break
        }
        return true
    }

    private static func addSampleClips(to store: DualMicClipStore) {
        let made: [(DualMicCondition, Int?, Double, Int, Bool)] = [
            (.findMicrophones, nil, 15, 0, true), (.walking, 0, 40, 120, true),
            (.quietRoom, 0, 38, 0, true), (.quietRoom, 1, 40, 0, true),
            (.speakerPlayback, nil, 48, 0, false), (.quietRoom, 2, 36, 0, true),
        ]
        for (index, clip) in made.enumerated() {
            let frames = Int(clip.2 * 16_000)
            _ = try? store.save(
                pcm: Data(count: 64),
                info: DualMicClipInfo(
                    clipId: UInt32(0x51A0_0000 + index), condition: clip.0,
                    passage: clip.1.map { DualMicPassage.all[$0] }, channels: 2,
                    sampleRateHz: 16_000, frames: frames, gainMdb: 0, droppedMs: clip.3,
                    overruns: 0, endDetail: 0, crc32: 0, crcOk: clip.4, startWallMs: 0,
                    watchFirmware: nil, appBuild: "preview"),
                recordedAt: Date().addingTimeInterval(Double(index - made.count) * 170))
        }
    }
}

/// A stand-in watch for `-dualmic.preview live`: six seconds of two tones, sent at about the
/// speed Bluetooth manages, with a piece lost now and then.
private actor DualMicPreviewLink: DualMicLink {
    private var handler: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    private var clipId: UInt32 = 0
    private var ready = false
    private var ending: Task<Void, Never>?
    private let clip: [UInt8] = (0..<96_000).flatMap { frame -> [UInt8] in
        [330.0, 440.0].flatMap { hertz in
            let sample = Int16(6_000 * sin(2 * .pi * hertz * Double(frame) / 16_000))
            return withUnsafeBytes(of: sample.littleEndian, Array.init)
        }
    }

    func setDualMicHandler(
        _ handler: (@Sendable (AudioReceiverSession.DualMicInbound) -> Void)?
    ) { self.handler = handler }

    func sendControlRequest(
        _ build: @escaping @Sendable (Int) -> [UInt8]
    ) async -> AudioReceiverSession.MuseSetupReply {
        try? await Task.sleep(for: .milliseconds(60))
        guard case .decoded(let decoded) = AudioCompanionProtocol.decodeControlIn(build(1)),
            let message = decoded as? DualMicTest
        else { return .rejected }
        switch DualMicOperation(rawValue: message.operationRaw) {
        case .start?:
            clipId = message.clipId
            ready = false
            sendState()
            ending = Task {
                try? await Task.sleep(for: .seconds(6))
                if !Task.isCancelled { self.end() }
            }
        case .stop?:
            ending?.cancel()
            end()
        case .query?: sendState()
        case .read?:
            let end = min(Int(message.offset) + Int(message.length), clip.count)
            Task { await self.serve(Int(message.offset)..<end) }
        case .discard?, nil: break
        }
        return .ok
    }

    private func end() {
        ready = true
        sendState()
    }

    private func sendState() {
        handler?(.state(DualMicState(
            phaseRaw: ready ? 2 : 1, detail: 0, channels: 2, clipId: clipId, sampleRateHz: 16_000,
            totalBytes: ready ? UInt32(clip.count) : 0, crc32: DualMicTestRecorder.crc32(Data(clip)),
            droppedMs: 0, overruns: 0, gainMdb: 0, startWallMs: 0)))
    }

    private func serve(_ range: Range<Int>) async {
        for lower in stride(from: range.lowerBound, to: range.upperBound, by: 480) {
            if lower % 9_600 == 0 { try? await Task.sleep(for: .milliseconds(100)) }
            if range.count > 480 && Int.random(in: 0..<150) == 0 { continue }
            let piece = Array(clip[lower..<min(lower + 480, range.upperBound)])
            handler?(.audio(DualMicAudio(clipId: clipId, offset: UInt32(lower), data: piece)))
        }
    }
}
#endif
