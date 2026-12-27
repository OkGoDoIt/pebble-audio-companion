import AppDB
import AudioCodec
import CompanionRuntime
import Foundation
import Intelligence
import LiveAudio
import Receiver
import SearchKit
import SegmentStore
import SpeakerRecognition
import StatusUI
import Transcription
import WireProtocol

// Hermetic fixtures: no Bluetooth, no network, no wall-clock waits. Every clock is the virtual
// `TestClock` (same discipline as ReceiverTests), every store is a temp directory or an
// in-memory database, and every provider is a fake.

// MARK: - Fakes

/// A link that never connects *by itself*: the receiver session idles and never reads or streams
/// until a test drives `connectionState` to `.ready` and pushes notifications in.
/// (Port of `AudioCompanionRuntimeBackgroundTest.IdleGattLink`, plus the scripting half of
/// `ReceiverTests.FakeAudioGattLink` so a runtime test can drive a real stream end to end.)
final class IdleGattLink: AudioGattLink, @unchecked Sendable {
    let connectionState = StateSubject<LinkState>(.disconnected)
    let lastFailure = StateSubject<ConnectFailure?>(nil)

    private let lock = NSLock()
    private var _resyncCount = 0
    private var _disconnectCount = 0
    private var _forgetCount = 0
    private var _controlWrites: [[UInt8]] = []

    private let controlChannel = ByteChannel()
    private let dataChannel = ByteChannel()

    var resyncCount: Int { lock.withLock { _resyncCount } }
    var disconnectCount: Int { lock.withLock { _disconnectCount } }
    var forgetCount: Int { lock.withLock { _forgetCount } }

    /// Raw control writes seen by the "watch".
    var controlWrites: [[UInt8]] { lock.withLock { _controlWrites } }

    /// What the "watch" answers to an Info read; `IdleGattLink.info` unless a test needs more.
    var infoSnapshot: InfoSnapshot {
        get { lock.withLock { _infoSnapshot } }
        set { lock.withLock { _infoSnapshot = newValue } }
    }
    private var _infoSnapshot = IdleGattLink.info

    func readInfo() async throws -> [UInt8] { infoSnapshot.encode() }

    /// ACK every CHECKPOINT the way a live watch does. Without it the first checkpoint's request
    /// token stays in flight forever and every later one is silently skipped — which would hide
    /// exactly the checkpoint behaviour a receive-path test is there to pin down.
    var autoAckCheckpoints = false

    func writeControl(_ message: [UInt8]) async throws {
        lock.withLock { _controlWrites.append(message) }
        guard autoAckCheckpoints,
            case .decoded(let decoded) = AudioCompanionProtocol.decodeControlIn(message),
            let checkpoint = decoded as? Checkpoint
        else { return }
        pushControl(Ack(requestToken: checkpoint.requestToken, statusRaw: 0))
    }

    var controlNotifications: AsyncStream<[UInt8]> { controlChannel.stream() }
    var dataNotifications: AsyncStream<[UInt8]> { dataChannel.stream() }
    func disconnect() { lock.withLock { _disconnectCount += 1 } }
    func resync() { lock.withLock { _resyncCount += 1 } }
    func forgetWatch() { lock.withLock { _forgetCount += 1 } }

    func pushControl(_ message: AudioCompanionMessage) { controlChannel.send(message.encode()) }
    func pushData(_ message: AudioCompanionMessage) { dataChannel.send(message.encode()) }

    /// Decoded control writes, in order.
    var decodedWrites: [AudioCompanionMessage] {
        controlWrites.compactMap {
            if case .decoded(let message) = AudioCompanionProtocol.decodeControlIn($0) {
                return message
            }
            return nil
        }
    }

    var checkpoints: [Checkpoint] { decodedWrites.compactMap { $0 as? Checkpoint } }
    var authRequests: [AuthRequest] { decodedWrites.compactMap { $0 as? AuthRequest } }
    /// The highest sequence any CHECKPOINT has promised the watch is durably received.
    var highestCheckpointedSequence: UInt32? {
        checkpoints.map(\.highestContiguousSequencePersisted).max()
    }

    static let info = InfoSnapshot(
        infoVersion: 1,
        protocolMin: 1,
        protocolMax: ProtocolConstants.protocolVersion,
        serviceStateRaw: ServiceState.streaming.rawValue,
        codecBitmap: ProtocolConstants.codecBitmapSpeexWideband,
        flags: ProtocolConstants.infoFlagReceiverAuthorized | ProtocolConstants.infoFlagEnabled,
        fwVersionPacked: (4 << 24) | (9 << 16) | 2
    )
}

/// Records model release calls. (Port of `RecordingLifecycle`.)
final class RecordingLifecycle: LocalTranscriptionLifecycle, @unchecked Sendable {
    private let lock = NSLock()
    private var _releaseReasons: [String] = []
    private var _idleChecks = 0

    var releaseReasons: [String] { lock.withLock { _releaseReasons } }
    var idleChecks: Int { lock.withLock { _idleChecks } }

    func releaseModel(reason: String) async {
        lock.withLock { _releaseReasons.append(reason) }
    }

    func releaseModelIfIdle(nowMs: Int64, idleTimeoutMs: Int64) async {
        lock.withLock { _idleChecks += 1 }
    }
}

/// Captures Q9 notifications.
final class RecordingLossNotifier: LossNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [LossEvent] = []
    private var _watchOffNotices = 0

    var events: [LossEvent] { lock.withLock { _events } }
    var watchOffNotices: Int { lock.withLock { _watchOffNotices } }

    func notifyAudioMissed(_ event: LossEvent) async {
        lock.withLock { _events.append(event) }
    }

    func notifyCaptureStoppedOnWatch() async {
        lock.withLock { _watchOffNotices += 1 }
    }
}

struct UnlimitedFreeSpace: FreeSpaceProvider {
    func freeBytes() -> Int64 { .max }
}

/// Records everything handed to the suspension-proof upload transport, so a test can prove what
/// did — and, more importantly, what did NOT — leave the device.
final class RecordingBackgroundUploader: BackgroundUploader, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [CloudUploadRequest] = []
    private var inFlight: Set<String> = []
    private var _reconcileCount = 0

    let outcomes: AsyncStream<CloudUploadOutcome>
    private let continuation: AsyncStream<CloudUploadOutcome>.Continuation

    init(inFlight: Set<String> = []) {
        self.inFlight = inFlight
        (outcomes, continuation) = AsyncStream<CloudUploadOutcome>.makeStream(
            bufferingPolicy: .unbounded
        )
    }

    var enqueued: [CloudUploadRequest] { lock.withLock { recorded } }
    var uploadedSegmentIds: [String] { enqueued.map(\.jobId) }
    var reconcileCount: Int { lock.withLock { _reconcileCount } }

    func enqueue(_ request: CloudUploadRequest) async {
        lock.withLock {
            recorded.append(request)
            inFlight.insert(request.jobId)
        }
    }

    func reconcile() async { lock.withLock { _reconcileCount += 1 } }

    func inFlightJobIds() async -> Set<String> { lock.withLock { inFlight } }

    func deliver(_ outcome: CloudUploadOutcome) {
        lock.withLock { _ = inFlight.remove(outcome.jobId) }
        continuation.yield(outcome)
    }
}

/// A cloud backend that can background-upload but never touches the network: the upload response
/// IS the transcript (the OpenAI single-shot shape).
final class FakeCloudUploadBackend: TranscriptionProvider, CloudUploadCapable, @unchecked Sendable {
    let id = "fake-cloud"

    func isAvailable() async -> Bool { true }

    func transcribe(
        pcmChunks: AsyncThrowingStream<Data, Error>, sampleRateHz: Int
    ) async throws -> TranscriptionResult {
        TranscriptionResult(text: "unused", providerId: id, modelUsed: "m")
    }

    let uploadFormat: CloudAudioFormat = CloudUploadFormats.passthrough

    func uploadPlan(audio: CloudAudioBody, sampleRateHz: Int) async -> CloudUploadPlan? {
        CloudUploadPlan(
            url: "https://fake.invalid/transcriptions",
            file: MultipartBody.FilePart(
                name: "file", filename: audio.filename("s"), contentType: audio.contentType,
                bytes: audio.bytes
            )
        )
    }

    func onUploadResponse(httpStatus: Int, body: String) async throws -> CloudUploadStep {
        .done(TranscriptionResult(text: body, providerId: id, modelUsed: "m"))
    }

    func completeControlPlane(controlState: String) async throws -> TranscriptionResult {
        TranscriptionResult(text: controlState, providerId: id, modelUsed: "m")
    }
}

/// In-memory transcript index so donation is observable without SQLite/Spotlight.
final class RecordingIndex: TranscriptIndexing, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: IndexItem] = [:]
    private(set) var removedIds: [String] = []

    var isAvailable: Bool { true }

    func upsert(_ newItems: [IndexItem]) throws {
        lock.withLock { for item in newItems { items[key(item.id, item.kind)] = item } }
    }

    func search(_ query: String, limit: Int) throws -> [IndexHit] { [] }

    func remove(id: String, kind: IndexKind) throws {
        lock.withLock {
            items.removeValue(forKey: key(id, kind))
            removedIds.append(id)
        }
    }

    func remove(id: String) throws {
        lock.withLock {
            for kind in IndexKind.allCases { items.removeValue(forKey: key(id, kind)) }
            removedIds.append(id)
        }
    }

    func removeAll() throws { lock.withLock { items.removeAll() } }

    var ids: Set<String> { lock.withLock { Set(items.values.map(\.id)) } }

    /// The text search holds for one document, for tests that assert what is NOT findable.
    func fullText(id: String, kind: IndexKind) -> String? {
        lock.withLock { items[key(id, kind)]?.fullText }
    }

    func contains(id: String, kind: IndexKind) -> Bool {
        lock.withLock { items[key(id, kind)] != nil }
    }

    private func key(_ id: String, _ kind: IndexKind) -> String { "\(kind.rawValue):\(id)" }
}

/// Spotlight sink that records donations instead of touching CoreSpotlight.
final class RecordingSpotlight: SpotlightIndexing, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var donated: [String] = []
    private(set) var removed: [String] = []

    func donate(_ donations: [SpotlightDonation]) async throws {
        lock.withLock { donated.append(contentsOf: donations.map(\.uniqueIdentifier)) }
    }

    func remove(uniqueIdentifiers: [String]) async throws {
        lock.withLock { removed.append(contentsOf: uniqueIdentifiers) }
    }

    func removeAll() async throws {}
}

// MARK: - Segment helpers

enum Fixture {
    static func temporaryDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("companion-runtime-\(label)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static let receiverId: [UInt8] = (0..<32).map { UInt8($0) }

    static func receiverConfig() -> ReceiverConfig {
        // The 2 s / 500 ms cadence the receive-path tests were written against; production runs
        // slower (`ReceiverConfig.checkpointAudioMs`), which `ReceiverConfigDefaultsTests` pins.
        ReceiverConfig(
            receiverId: receiverId, receiverName: "test",
            checkpointAudioMs: 2_000, checkpointMinIntervalMs: 500
        )
    }

    static func streamStart(
        streamId: UInt32 = 0x5EED_0001, startTimeMs: UInt64 = 1_756_512_000_000
    ) -> StreamStart {
        StreamStart(
            protocolVersion: ProtocolConstants.protocolVersion,
            streamId: streamId,
            codecIdRaw: CodecId.speexWideband.rawValue,
            channels: 1,
            frameSamples: 320,
            sampleRateHz: 16_000,
            bitRateBps: 8_000,
            frameDurationMs: 20,
            startTimeMs: startTimeMs,
            startMonotonicMs: 0,
            flags: 0
        )
    }

    /// `count` consecutive 20 ms frames starting at `firstSequence`, as the watch would send them.
    static func streamData(
        streamId: UInt32 = 0x5EED_0001, firstSequence: UInt32, count: Int
    ) -> StreamData {
        StreamData(
            streamId: streamId,
            firstSequence: firstSequence,
            firstSampleIndex: UInt64(firstSequence) * 320,
            flags: 0,
            frames: Array(repeating: Array(repeating: UInt8(0x11), count: 20), count: count)
        )
    }

    /// A closed segment with `frames` 20 ms frames, so retention/queue tests have real input.
    @discardableResult
    static func writeSegment(
        into store: SegmentStore,
        streamId: UInt32 = 0x5EED_0001,
        startTimeMs: UInt64 = 1_756_512_000_000,
        frames: Int = 10,
        receivedAtMs: Int64 = 1_756_512_000_000,
        close: Bool = true,
        /// Default is `shutdown`, NOT `userDisabled`: a user stop always ends the conversation
        /// (plan Part 3 precedence), which would silently defeat any chaining fixture.
        stopReason: StopReason = .shutdown
    ) async throws -> String {
        try await store.openSegment(
            start: streamStart(streamId: streamId, startTimeMs: startTimeMs),
            receivedAtMs: receivedAtMs,
            provenance: nil
        )
        let payload: [UInt8] = Array(repeating: 0x11, count: 20)
        let batch = (0..<frames).map {
            SegmentFrame(
                sequence: UInt32($0), sampleIndex: UInt64($0) * 320, payload: payload
            )
        }
        _ = try await store.appendFrames(streamId: streamId, frames: batch)
        let id = await store.openSegmentId ?? ""
        if close {
            try await store.closeSegment(
                reason: .stopped(
                    reasonRaw: Int(stopReason.rawValue),
                    finalSequence: UInt32(max(0, frames - 1)),
                    finalSampleIndex: UInt64(frames) * 320
                )
            )
        }
        return id
    }

    /// Segment metadata carrying `gaps`, for the Q9 evaluator (no store needed).
    static func meta(
        segmentId: String = "seg-1",
        frameDurationMs: Int = 20,
        gaps: [GapMeta] = [],
        isOpen: Bool = false
    ) -> SegmentMeta {
        SegmentMeta(
            segmentId: segmentId,
            streamId: 1,
            protocolVersion: 1,
            codecIdRaw: CodecId.speexWideband.rawValue,
            channels: 1,
            frameSamples: 320,
            sampleRateHz: 16_000,
            bitRateBps: 8_000,
            frameDurationMs: frameDurationMs,
            startTimeMs: 1_756_512_000_000,
            startMonotonicMs: 0,
            receivedAtMs: 1_756_512_000_000,
            frameCount: 100,
            logBytes: 2_000,
            gaps: gaps,
            closeReason: isOpen ? nil : CloseReasonMeta(kind: "interrupted"),
            transcriptionState: .pending
        )
    }

    static func watchGap(
        reason: GapReason, missingFrames: UInt32, firstSequence: UInt32 = 100
    ) -> GapMeta {
        GapMeta(
            firstMissingSequence: firstSequence,
            missingFrameCount: missingFrames,
            firstMissingSampleIndex: UInt64(firstSequence) * 320,
            origin: GapMeta.originWatch,
            reasonRaw: Int(reason.rawValue),
            watchDropCounter: 1
        )
    }

    static func sequenceSkipGap(missingFrames: UInt32, firstSequence: UInt32 = 100) -> GapMeta {
        GapMeta(
            firstMissingSequence: firstSequence,
            missingFrameCount: missingFrames,
            firstMissingSampleIndex: UInt64(firstSequence) * 320,
            origin: GapMeta.originSequenceSkip
        )
    }
}

// MARK: - A whole runtime, wired from real services

/// Everything a runtime test needs to reach into, kept alive together.
final class RuntimeFixture: @unchecked Sendable {
    let root: URL
    let snapshotRoot: URL
    let clock: TestClock
    let database: AppDatabase
    let store: SegmentStore
    let retention: RetentionManager
    let settings: RuntimeSettingsBox
    let link: IdleGattLink
    let lifecycle: RecordingLifecycle
    let lossNotifier: RecordingLossNotifier
    let pauseJournal: PauseJournal
    let queue: TranscriptionQueue
    let transcriptStore: FileTranscriptStore
    let annotations: AnnotationStore
    let aiOutputs: AiOutputStore
    let followUps: FollowUpStore
    let recapStore: DailyRecapStore
    let index: RecordingIndex
    let spotlight: RecordingSpotlight
    let snapshotWriter: CoverageSnapshotWriter
    /// Wired exactly as `AppComposition` wires it, so a test that closes a segment exercises the
    /// production path from the receiver's sink to the file on disk.
    let coverageTriggers: CoverageTriggerRelay

    /// Real object, not a fake: on the host it has no audio stack to talk to, so it only moves its
    /// published state. That is exactly the part the wiring tests need to assert.
    let residency = BackgroundResidency()

    let receiver: ReceiverService
    let transcription: TranscriptionService
    /// The live-preview mirror, shared by `live` and `enrichment` exactly as in the app.
    let livePreviews: LivePreviewCache
    let enrichment: EnrichmentService
    let recap: RecapService
    let live: LiveAudioService
    let diagnostics: DiagnosticsService
    let cascade: DeleteCascade
    let deferredDeletes: DeferredDeleteBuffer
    let snapshots: CoverageSnapshotService
    let startup: StartupSequencer
    let runtime: CompanionRuntime
    let stages = StageRecorder()

    /// The background upload transport (only driven when `withBackgroundUploads` is set).
    let uploads = RecordingBackgroundUploader()

    /// Everything the receiver wrote to its log, in order.
    let receiverLog = RecordedLog()

    init(
        settings: RuntimeSettingsSnapshot = RuntimeSettingsSnapshot(captureIntent: .active),
        backgroundWake: BackgroundWake = .bluetooth,
        withLossNotifier: Bool = true,
        /// Wires the real `BackgroundUploadWiring` coordinator onto `uploads`. Off by default so
        /// the rest of the suite keeps its no-cloud runtime.
        withBackgroundUploads: Bool = false,
        localTranscriptionProvider: (any TranscriptionProvider)? = nil,
        withVoiceRecognition: Bool = false,
        observeStage: @escaping @Sendable (PipelineStage) -> Void = { _ in },
        /// Audio the coordinator "reads" for a segment; nil means the segment has no audio.
        segmentAudio: @escaping @Sendable (String, CloudAudioFormat) async -> SegmentAudio? = {
            _, _ in SegmentAudio(wav: Data(repeating: 7, count: 64), sampleRateHz: 16_000)
        }
    ) throws {
        root = Fixture.temporaryDirectory("root")
        snapshotRoot = Fixture.temporaryDirectory("group")
        let clock = TestClock()
        self.clock = clock
        database = try AppDatabase.inMemory()
        store = SegmentStore(root: root, nowMs: { clock.nowMs })
        let settingsBox = RuntimeSettingsBox(settings)
        self.settings = settingsBox
        retention = RetentionManager(
            store: store,
            freeSpace: UnlimitedFreeSpace(),
            nowMs: { clock.nowMs },
            config: retentionConfig(for: settingsBox)
        )
        link = IdleGattLink()
        lifecycle = RecordingLifecycle()
        lossNotifier = RecordingLossNotifier()
        pauseJournal = PauseJournal(db: database)
        queue = TranscriptionQueue(database: database, nowMs: { clock.nowMs })
        transcriptStore = FileTranscriptStore(root: root, nowMs: { clock.nowMs })
        annotations = try AnnotationStore(db: database, nowMs: { clock.nowMs })
        aiOutputs = AiOutputStore(db: database, nowMs: { clock.nowMs })
        followUps = FollowUpStore(db: database)
        recapStore = DailyRecapStore(db: database, nowMs: { clock.nowMs })
        index = RecordingIndex()
        spotlight = RecordingSpotlight()
        snapshotWriter = CoverageSnapshotWriter(directory: snapshotRoot)
        let coverageRelay = CoverageTriggerRelay()
        coverageTriggers = coverageRelay

        let router = TranscriptionModeRouter(
            local: localTranscriptionProvider, remote: nil, mode: { settingsBox.transcriptionMode }
        )
        let store = self.store
        let processor = TranscriptionProcessor(
            queue: queue,
            router: router,
            pcmSource: { _ in AsyncThrowingStream { $0.finish() } },
            transcriptStore: transcriptStore,
            isSegmentOpen: { id in await store.openSegmentIds.contains(id) }
        )
        let evaluator = LossEventEvaluator(
            notifier: lossNotifier,
            captureIsActive: { settingsBox.captureIntent == .active }
        )
        receiver = ReceiverService(
            registry: WatchRegistry(defaults: UserDefaults(suiteName: root.lastPathComponent)!),
            links: OneWatchLink(link),
            store: store,
            retention: retention,
            resumeStore: { [root] in FileReceiverResumeStore(root: root, watch: $0) },
            config: Fixture.receiverConfig(),
            clock: clock,
            initialIntent: settings.captureIntent,
            pauseJournal: pauseJournal,
            lossEvaluator: withLossNotifier ? evaluator : nil,
            residency: residency,
            backgroundWake: backgroundWake,
            onCoverageTrigger: { await coverageRelay.fire($0) },
            log: receiverLog.runtimeLog
        )
        let uploadCoordinator: BackgroundCloudUploadCoordinator? =
            withBackgroundUploads
            ? BackgroundUploadWiring.makeCoordinator(
                uploader: uploads,
                cloudProvider: SelectableCloudTranscriptionProvider(
                    selected: { settingsBox.cloudTranscriptionProvider },
                    openAi: FakeCloudUploadBackend(),
                    soniox: FakeCloudUploadBackend()
                ),
                queue: queue,
                transcripts: transcriptStore,
                store: store,
                files: SegmentFileReader(root: root),
                root: root,
                settings: settingsBox,
                nowMs: { clock.nowMs },
                audioSource: segmentAudio
            )
            : nil
        transcription = TranscriptionService(
            queue: queue,
            processor: processor,
            transcriptStore: transcriptStore,
            store: store,
            database: database,
            settings: settingsBox,
            clock: clock,
            uploader: uploadCoordinator,
            modelLifecycle: lifecycle
        )
        let transcriptStore = self.transcriptStore
        let livePreviews = LivePreviewCache()
        self.livePreviews = livePreviews
        let donator = SpotlightDonator(index: index, spotlight: spotlight)
        enrichment = EnrichmentService(
            worker: EnrichmentWorker(
                annotations: annotations, router: nil, nowMs: { clock.nowMs }
            ),
            followUps: FollowUpWorker(
                candidates: FollowUpCandidateStore(db: database),
                state: try FollowUpExtractionStore(db: database),
                router: nil,
                nowMs: { clock.nowMs }
            ),
            curator: FollowUpCurator(
                candidates: FollowUpCandidateStore(db: database),
                followUps: followUps,
                router: nil,
                nowMs: { clock.nowMs }
            ),
            annotations: annotations,
            store: store,
            database: database,
            pauseJournal: pauseJournal,
            transcriptOf: { transcriptStore.load($0) },
            // Same wiring as the app: the live pass fills the mirror, enrichment reads it.
            liveTextOf: { livePreviews.text(for: $0) },
            donator: donator,
            clock: clock
        )
        recap = RecapService(engine: nil, store: recapStore)
        live = LiveAudioService(
            store: store,
            hasDurableTranscript: { transcriptStore.load($0) != nil },
            automaticWavExportEnabled: { settingsBox.automaticWavExportEnabled },
            previewCache: livePreviews
        )
        let foreground = RuntimeForegroundState()
        self.foreground = foreground
        let queue = self.queue
        diagnostics = DiagnosticsService(
            store: store,
            retention: retention,
            taskCounts: { (try? queue.stateCounts()) ?? [:] },
            isForeground: { foreground.value },
            clock: clock
        )
        cascade = DeleteCascade(
            store: store,
            transcription: transcription,
            annotations: annotations,
            aiOutputs: aiOutputs,
            followUps: followUps,
            candidates: FollowUpCandidateStore(db: database),
            recaps: recap,
            enrichment: enrichment,
            index: index,
            donator: donator,
            lossEvaluator: evaluator,
            boundaryOverrides: BoundaryOverrideStore(db: database)
        )
        deferredDeletes = DeferredDeleteBuffer(cascade: cascade, clock: clock)
        let snapshotService = CoverageSnapshotService(
            store: store,
            writer: snapshotWriter,
            clock: clock,
            statusOf: { StatusModel.transcriptsOff },
            pauseJournal: pauseJournal
        )
        snapshots = snapshotService
        coverageRelay.connect { await snapshotService.refresh($0) }
        let transcription = self.transcription
        let retention = self.retention
        let cascade = self.cascade
        let diagnostics = self.diagnostics
        startup = StartupSequencer(
            steps: StartupSteps(
                recoverStore: { try await store.recover() },
                recoverQueue: { try await transcription.recoverOnStart() },
                enforceRetention: { try await retention.enforce() },
                cascadeDeleted: { _ = await cascade.deleteSegment($0) },
                enqueueClosedSegments: { try await transcription.enqueueClosedSegments() },
                fillFollowUpWallTimes: { [database] in
                    try await runFollowUpWallTimeFill(database: database, store: store)
                },
                refreshDiagnostics: { await diagnostics.refresh() }
            )
        )
        let stages = self.stages
        runtime = CompanionRuntime(
            environment: CompanionRuntimeEnvironment(
                database: database,
                store: store,
                retention: retention,
                settings: settingsBox,
                clock: clock,
                receiver: receiver,
                transcription: transcription,
                enrichment: enrichment,
                recap: recap,
                live: live,
                diagnostics: diagnostics,
                library: LibraryStore(database: database, deferredDeletes: deferredDeletes),
                cascade: cascade,
                deferredDeletes: deferredDeletes,
                startup: startup,
                snapshots: snapshots,
                foreground: foreground,
                voiceRecognition: withVoiceRecognition ? VoiceRecognitionService(database: database,
                    files: SegmentFileReader(root: root),
                    models: SpeakerModelStore(root: root.appendingPathComponent("unused-voice-models"))) : nil
            ),
            onStage: { stages.record($0); observeStage($0) }
        )
    }

    /// Shared with the runtime: the pass and diagnostics read the same object.
    let foreground: RuntimeForegroundState

    /// Drives the whole receive path — link ready, AUTH_RESULT(ok), STREAM_START — so a runtime
    /// test can exercise a live stream instead of only what a test wrote into the store by hand.
    /// Leaves the session `.streaming` with a segment open.
    ///
    /// The handshake crosses several actors and a real file store, so the waits here are
    /// `waitUntil` (bounded real time) rather than `TestClock.settle()`: virtual time only
    /// governs what the session SLEEPS on, not how fast those hops are scheduled.
    func beginStreaming(streamId: UInt32 = 0x5EED_0001) async throws {
        await receiver.start()
        link.connectionState.value = .ready
        guard await waitUntil({ !self.link.authRequests.isEmpty }),
            let auth = link.authRequests.last
        else { throw FixtureError.noAuthRequest }

        link.pushControl(
            AuthResult(
                requestToken: auth.requestToken, statusRaw: 0,
                grantedProtoVersion: ProtocolConstants.protocolVersion
            )
        )
        guard await waitUntil({ self.receiver.state.value == .authorized }) else {
            throw FixtureError.notAuthorized
        }

        link.pushData(Fixture.streamStart(streamId: streamId))
        guard await waitUntil({ await self.store.openSegmentId != nil }) else {
            throw FixtureError.noOpenSegment
        }
    }

    /// Pushes one STREAM_DATA batch and waits for it to be durable.
    func pushFrames(
        streamId: UInt32 = 0x5EED_0001, firstSequence: UInt32, count: Int
    ) async -> Bool {
        link.pushData(
            Fixture.streamData(streamId: streamId, firstSequence: firstSequence, count: count))
        let last = firstSequence + UInt32(count) - 1
        return await waitUntil { await self.storedSequences().contains(last) }
    }

    /// Lets every in-flight continuation run when the thing under test is the ABSENCE of an
    /// effect (nothing appears that a `waitUntil` could wait for).
    func drain() async {
        for _ in 0..<20 {
            await TestClock.settle(yields: 50)
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// Every frame sequence durably on disk, across every segment.
    func storedSequences() async -> [UInt32] {
        var all: [UInt32] = []
        for meta in await store.listSegments() {
            all.append(contentsOf: await store.readFrames(meta.segmentId).map(\.sequence))
        }
        return all.sorted()
    }

    enum FixtureError: Error { case noAuthRequest, notAuthorized, noOpenSegment }

    deinit {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: snapshotRoot)
    }
}

/// Records pipeline stages in execution order.
final class StageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _stages: [PipelineStage] = []

    var stages: [PipelineStage] { lock.withLock { _stages } }
    func record(_ stage: PipelineStage) { lock.withLock { _stages.append(stage) } }
    func reset() { lock.withLock { _stages.removeAll() } }
}

/// Records startup steps in execution order.
final class StepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _steps: [StartupStep] = []

    var steps: [StartupStep] { lock.withLock { _steps } }
    func record(_ step: StartupStep) { lock.withLock { _steps.append(step) } }
}

/// Generic ordered-call recorder for the closure-based seams.
final class CallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []

    var calls: [String] { lock.withLock { _calls } }
    func record(_ name: String) { lock.withLock { _calls.append(name) } }
    func reset() { lock.withLock { _calls.removeAll() } }
}

/// Waits for `condition` to hold. Used only where GRDB's own serial queue does real (not
/// virtual) work — everything the runtime itself sleeps on goes through `TestClock`.
/// Bounded and short so a genuine regression fails fast instead of hanging CI.
func waitUntil(
    timeoutMs: Int = 2_000,
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    var waited = 0
    while waited < timeoutMs {
        if await condition() { return true }
        await TestClock.settle(yields: 20)
        try? await Task.sleep(nanoseconds: 1_000_000)
        waited += 1
    }
    return await condition()
}

/// A `RuntimeLog` that keeps what was written, for tests that assert on the flight recorder.
final class RecordedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var lines: [String] { lock.withLock { stored } }

    var runtimeLog: RuntimeLog {
        RuntimeLog { [self] line in lock.withLock { stored.append(line) } }
    }
}
