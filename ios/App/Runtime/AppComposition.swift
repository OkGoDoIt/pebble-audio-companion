import AppDB
import BackgroundTasks
import CompanionRuntime
import Foundation
import Intelligence
import LiveAudio
import Migration
import Receiver
import SearchKit
import SegmentStore
import SpeakerRecognition
import StatusUI
import SwiftUI
import Transcription
import UIKit
import WireProtocol
import os

// The app's composition root. Built exactly once, at launch, from `PebbleAudioApp`.
//
// Everything real lives here: the App Group database, the segment spool, the transcription
// queue and its providers, the AI layer, the receiver, the runtime actor, and the lifecycle
// plumbing. The screens never construct any of it — they read the three `*.current` data-source
// holders, which this file flips from the mock world to the live one at the end of `bootstrap`.
//
// The mock holders are left in place for `#Preview` blocks: a preview never runs `bootstrap`,
// so it still renders the approved artboard content.

@MainActor
final class AppComposition {
    /// The one graph. Nil in previews and until `bootstrap` runs.
    private(set) static var shared: AppComposition?

    // --- infrastructure ---------------------------------------------------------------------

    let settings: AppSettings
    let clock: RuntimeClock
    let containerRoot: URL
    let database: AppDatabase
    let store: SegmentStore
    /// Synchronous, actor-free view of the spool (the kit's sync reader seams need one).
    let files: SegmentFileReader
    let retention: RetentionManager
    let coldStorage: ColdAudioTier
    let transcripts: FileTranscriptStore
    let voiceModels: SpeakerModelStore
    let voiceRecognition: VoiceRecognitionService

    // --- stores -----------------------------------------------------------------------------

    let tags: TagStore
    let followUps: FollowUpStore
    let followUpCandidates: FollowUpCandidateStore
    let askHistory: AskHistoryStore
    let notes: NotesStore
    let people: PeopleStore
    let pauseJournal: PauseJournal
    let customTemplates: CustomTemplateStore
    let annotations: AnnotationStore
    let aiOutputs: AiOutputStore
    let recapStore: DailyRecapStore
    /// What recorded audio holds (conversation or not) — the History screens' `AudioContentSource`.
    let audioContentStore: AudioContentStore
    /// Classifies it, keeps the model-input masks, and records a person's corrections.
    let audioContent: AudioContentService
    let personalContext: FilePersonalContextStore
    /// Produces `PersonalContext.derivedTerms` — the keyword list the OpenAI STT prompt is
    /// built from. Held so a surface that edits "About you" can ask for an immediate refresh
    /// instead of waiting for the next transcription to notice.
    let personalContextTerms: PersonalContextTermRefresher

    // --- pipeline ---------------------------------------------------------------------------

    /// The receive half, held so the status/diagnostics layer can read the watch's own refusal
    /// (`lastProtocolError`, `watchInfo`) synchronously — `runtime.environment` is actor-isolated
    /// and the status card is derived on the main actor without an await.
    let receiver: ReceiverService
    /// Held so Diagnostics can say whether the process is actually resident — the difference
    /// between recording in the background and only recording while the app is on screen.
    let residency: BackgroundResidency
    /// Held so foreground entry can drop it: in the foreground nothing can suspend us, and a
    /// leaked background task is a 0x8badf00d kill.
    let backgroundActivity: BackgroundActivityAssertion
    /// Short work that must not be cut off by a suspension (a question to Muse, a recording
    /// being sent) extends this; while it is held the receiver keeps the app awake.
    let workInFlight = AwakeLease()
    /// Held so the lifecycle observers can tell it whether anyone is watching — that decides
    /// whether a connect attempt gets the give-up watchdog.
    let watchCentral: WatchCentral
    /// Charger / Low Power / thermal, feeding `BackgroundWorkPolicy`.
    let devicePower = DevicePowerMonitor()
    /// The shared foreground+device-power object the pipeline pass closures read synchronously.
    private(set) var foregroundState: RuntimeForegroundState
    let queue: TranscriptionQueue
    let cloudHealth: CloudHealthMonitor
    /// The cloud account hold (see `CloudAccountHold`), held for the lift handler wired once the
    /// runtime exists.
    let cloudHold: CloudAccountHold
    /// The OpenAI side of the AI router, held so a refused account can be asked again on demand.
    let openAiChat: OpenAiChatAiProvider
    let localModel: LocalModelManager
    let aiRouter: AiModeRouter
    /// The DURABLE transcription router (not the live-preview one). Held so Settings can read
    /// `lastFallback` and disclose that a "first" mode is being served by its fallback; nothing
    /// else needs it, because `TranscriptionProcessor` already owns the transcribing.
    let transcriptionRouter: TranscriptionModeRouter
    let index: TranscriptIndex
    let donator: SpotlightDonator
    let askRetriever: AskRetriever
    let monitor: LiveAudioMonitor
    let liveTap: LiveAudioTap
    let openSegment: OpenSegmentTracker
    /// Live preview producers, held so the Live screen can read their rolling text (the
    /// `LiveAudioService` facade only drives their passes).
    let localLive: LiveTranscriber
    let cloudLive: CloudLiveTranscriber
    /// The WAV exporter the live service runs its automatic pass through. Held here as well
    /// because a conversation exports its PIECES — a range of each member segment — and the
    /// service's own seam only knows whole segments.
    let audioExporter: AudioExportManager
    let runtime: CompanionRuntime
    /// The watches this phone records from, and which of them is in use.
    let watches: WatchRegistry
    /// The Pebble Audio archive sync. Does nothing at all until a server is linked.
    let archiveSync: ArchiveSyncService
    /// What the archive server is told about the watch (is it recording, the link, both
    /// batteries, today's minutes), for the Pebble plugin's watchfaces. Written only when it
    /// changed, or a quarter hour on, at moments the app is awake anyway.
    let deviceStatus: ArchiveDeviceStatusReporter
    /// The two-microphone test. The runtime holds it too, for "Delete All Recordings".
    let micTests: DualMicTestRecorder
    /// The phone's battery as last read on the main actor (where UIKit wants it): at install,
    /// then by the minute heartbeat, which is already there. The device status reads it here.
    private let phoneBatteryPercent: OSAllocatedUnfairLock<Int?>
    /// "Is startup recovery still running?", for the screens. See `StartupActivity`.
    let startup: StartupActivity
    /// The background `URLSession` transport, held so `handleEventsForBackgroundURLSession` can
    /// hand it the system completion handler.
    private let backgroundUploader: URLSessionBackgroundUploader

    // --- lifecycle --------------------------------------------------------------------------

    private let lifecycle: AppLifecycleCoordinator
    private let lifecycleObserver: UIApplicationLifecycleObserver
    /// Set at install; owns the Spotlight donation watermark the index rebuild has to clear.
    private(set) weak var nativeSurfaces: NativeSurfaceCoordinator?
    private var didRegisterBackgroundTask = false
    /// Set once a scene has actually come up — see `noteSceneActive()`. Latches true: a process
    /// that has ever shown a window is not one iOS started headless, and nothing after that point
    /// may apply receive-only to it.
    private(set) static var sceneHasBeenActive = false
    private var todaySource: LiveTodayDataSource?
    /// History's live source; `LiveWorld` tells it when a delete's undo window opens or closes.
    private(set) var history: LiveHistory?
    /// The flight recorder's liveness pulse — see `startHeartbeat`.
    private var heartbeatTask: Task<Void, Never>?
    /// Per-heartbeat counters for the battery telemetry: how many Bluetooth notifications woke
    /// us and how much CPU we spent since the last line.
    private let telemetry = HeartbeatTelemetry()

    /// The CPU watchdog's verdict for the Diagnostics screen (see `HeartbeatTelemetry`).
    var powerWatchdogAlert: DiagnosticNotice? { telemetry.alert }
    private var foregroundReleaseToken: NSObjectProtocol?
    private var backgroundMarkToken: NSObjectProtocol?

    // MARK: - Bootstrap

    /// Builds the graph, installs the live data sources, and starts the runtime. Safe to call
    /// more than once — the second call returns the existing graph.
    @discardableResult
    static func bootstrap(
        settings: AppSettings,
        nativeSurfaces: NativeSurfaceCoordinator
    ) -> AppComposition? {
        if let shared { return shared }
        do {
            let composition = try AppComposition(settings: settings)
            shared = composition
            composition.install(nativeSurfaces: nativeSurfaces)
            return composition
        } catch {
            // A database that will not open is fatal to everything downstream, but the app must
            // still launch and say something calm rather than crash on the splash screen. The
            // mock holders stay in place; the failure goes to the diagnostics log.
            AppRuntimeLog.shared.record("composition failed: \(error)")
            scheduleBootstrapRetry(settings: settings, nativeSurfaces: nativeSurfaces)
            return nil
        }
    }

    /// A failed graph must never become permanent.
    ///
    /// EVERYTHING that keeps the receiver alive lives on the success path: the lifecycle
    /// observers, the BGTask registration, the cross-process listeners, and — worst — the
    /// `CoreBluetoothAudioGattLink` itself, which is constructed inside `init` and is what calls
    /// `prepareForRestoration()`. So a throw here left the process with no central manager at all,
    /// meaning no state restoration and no radio for its entire life, with nothing anywhere that
    /// would try again: `didBecomeActive` had no observer to fire, and `handleRestorationRelaunch`
    /// reaches `AppComposition.shared?` and silently no-ops on nil. The app looked launched and
    /// recorded nothing, forever, until it was killed and reopened.
    ///
    /// The most likely cause is also the most recoverable one: a background relaunch before the
    /// device's first unlock, where the database file is not readable yet. So retry on the two
    /// signals that say the reason may have passed — protected data becoming available, and the
    /// user bringing the app forward. Registered on the notification centre, which needs no graph.
    private static var bootstrapRetryTokens: [NSObjectProtocol] = []

    private static func scheduleBootstrapRetry(
        settings: AppSettings,
        nativeSurfaces: NativeSurfaceCoordinator
    ) {
        guard bootstrapRetryTokens.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            UIApplication.protectedDataDidBecomeAvailableNotification,
            UIApplication.didBecomeActiveNotification,
        ] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard shared == nil else { return }
                    AppRuntimeLog.shared.record("retrying composition after \(name.rawValue)")
                    // Before first unlock the settings read as unset too, and an unset Keep
                    // recordings is a month. Nothing may be deleted on that answer.
                    settings.reloadFromDefaults()
                    _ = bootstrap(settings: settings, nativeSurfaces: nativeSurfaces)
                    if shared != nil {
                        bootstrapRetryTokens.forEach(center.removeObserver)
                        bootstrapRetryTokens = []
                    }
                }
            }
            bootstrapRetryTokens.append(token)
        }
    }

    private init(settings: AppSettings) throws {
        self.settings = settings
        let clock = SystemClock()
        self.clock = clock
        let nowMs: @Sendable () -> Int64 = { clock.nowMs }
        let settingsBox = settings.runtimeSettings
        let keychain = settings.keychain

        // The container root is the OLD app's root on purpose: `LegacyImporter` indexes the
        // migrated spool in place, so the new store has to read the same directory.
        let containerRoot = try LegacyImporter.defaultContainerRoot()
        try FileManager.default.createDirectory(
            at: containerRoot, withIntermediateDirectories: true
        )
        self.containerRoot = containerRoot

        // FIRST, before the database or anything else that can fail: a composition that throws
        // half way through used to leave no trace at all, and "the app records nothing and the
        // diagnostics screen is empty" is indistinguishable from a dozen other faults.
        let recorder = FlightRecorder(
            directory: containerRoot.appendingPathComponent("diagnostics")
        )
        AppRuntimeLog.shared.attach(recorder: recorder)
        recorder.recordLaunch(
            cause: Self.launchCause(),
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "?"
        )

        // The database moved out of the App Group on 2026-09-19 (0xDEAD10CC — see
        // `AppDatabase`). An existing one is brought across before `open` could create an empty
        // one in its place. If the move itself fails the old location is used for this launch,
        // said out loud, and tried again next time: a launch that cannot open its database
        // records nothing, and that is the worse outcome.
        let databaseURL = try AppDatabase.defaultDatabaseURL()
        let legacyDatabaseURL = AppDatabase.legacyAppGroupDatabaseURL()
        let database: AppDatabase
        do {
            switch try AppDatabase.relocateLegacyDatabaseIfNeeded(
                from: legacyDatabaseURL, to: databaseURL)
            {
            case .notNeeded:
                break
            case .moved(let walFrames):
                AppRuntimeLog.shared.record(
                    "database moved from the App Group into the app container "
                        + "(\(walFrames) WAL frames folded in first)")
            }
            database = try AppDatabase.open(at: databaseURL)
        } catch let error {
            // Only while the old file is still where it was: a move that completed and then
            // failed to open is a real failure, not something to paper over with a fresh,
            // empty database in the old place.
            guard let legacyDatabaseURL,
                FileManager.default.fileExists(atPath: legacyDatabaseURL.path)
            else { throw error }
            AppRuntimeLog.shared.record(
                "database move failed, opening it where it was: \(error)")
            database = try AppDatabase.open(at: legacyDatabaseURL)
        }
        self.database = database
        // The store's log is the ONLY explanation of why a RESUME reattach failed and a
        // recording was split into a new Library row. Without it the segment-churn question is
        // unanswerable from a support report.
        let watchUse = WatchUseRecorder(
            journal: WatchUseJournal(db: database), nowMs: nowMs, log: AppRuntimeLog.runtimeLog)
        let store = SegmentStore(
            root: containerRoot, nowMs: nowMs,
            watchUse: { watchUse.timeline },
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.store = store
        #if DEBUG
            // Simulator staging: `-storage.seed` fills an empty spool with a season of synthetic
            // recordings so the Storage screen can be looked at with real proportions.
            StorageSeed.seedIfRequested(root: containerRoot, nowMs: nowMs())
        #endif
        // The iCloud Drive cold tier. The locator is what the store and the file reader resolve
        // moved audio through; the tier itself is built below, once the settings box exists.
        let ubiquity = FileManagerUbiquity()
        let coldLocator = ColdAudioLocator(files: ubiquity, nowMs: nowMs)
        let files = SegmentFileReader(root: containerRoot, coldAudio: coldLocator)
        self.files = files
        let voiceModels = SpeakerModelStore()
        self.voiceModels = voiceModels
        let transcripts = FileTranscriptStore(root: containerRoot, nowMs: nowMs)
        self.transcripts = transcripts
        let voiceRecognition = VoiceRecognitionService(database: database, files: files, models: voiceModels,
            transcriptTurns: { segmentId in
                transcripts.loadSpeechTimings(segmentId)?.compactMap {
                    $0.endMs > $0.startMs ? $0.startMs..<$0.endMs : nil
                }
            },
            watchInUse: { watchUse.timeline.watch(atMs: nowMs()) })
        self.voiceRecognition = voiceRecognition

        let coldStorage = ColdAudioTier(
            store: store,
            files: ubiquity,
            locator: coldLocator,
            policy: { settingsBox.coldStoragePolicy },
            nowMs: nowMs,
            log: AppRuntimeLog.runtimeLog
        )
        self.coldStorage = coldStorage
        Task { await store.setColdAudioLocator(coldLocator) }

        let retention = RetentionManager(
            store: store,
            freeSpace: VolumeFreeSpace(),
            nowMs: nowMs,
            config: { retentionConfig(for: settingsBox) },
            // Retention is the one thing in the app that deletes a person's recordings without
            // being asked to. Both caps say what they took, so "where did my conversations go?"
            // has an answer in Detailed Logs and in a support report.
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.retention = retention

        tags = TagStore(db: database)
        let followUps = FollowUpStore(db: database)
        self.followUps = followUps
        let followUpCandidates = FollowUpCandidateStore(db: database)
        self.followUpCandidates = followUpCandidates
        askHistory = AskHistoryStore(db: database)
        notes = NotesStore(db: database)
        people = PeopleStore(db: database)
        let pauseJournal = PauseJournal(db: database)
        self.pauseJournal = pauseJournal
        customTemplates = CustomTemplateStore(db: database)
        let annotations = try AnnotationStore(db: database, nowMs: nowMs)
        self.annotations = annotations
        let aiOutputs = AiOutputStore(db: database, nowMs: nowMs)
        self.aiOutputs = aiOutputs
        // "Notify me when my recap is ready" listens where recaps are written, never on a timer.
        // Its own store has no hook, so reading a recap cannot set it off again.
        let recapReader = DailyRecapStore(db: database, nowMs: nowMs)
        let recapNotifier = RecapReadyNotifier(
            isEnabled: { UserDefaults.standard.bool(forKey: AppSettings.recapNotificationsKey) },
            recap: { try? await recapReader.load(dateKey: $0) },
            nowMs: nowMs)
        let recapStore = DailyRecapStore(
            db: database, nowMs: nowMs,
            didWrite: { await recapNotifier.recapWritten(dateKey: $0) })
        self.recapStore = recapStore
        let personalContext = FilePersonalContextStore(root: containerRoot)
        self.personalContext = personalContext

        let index = TranscriptIndex(database: database)
        self.index = index
        // The system index remembers what it already holds, so re-donating unchanged content
        // writes nothing. Kept in the app's OWN Application Support, not the App Group: the
        // side-by-side build shares the group but has a Spotlight index of its own.
        let gateStore: any SpotlightIndexGateStore =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map {
                FileSpotlightIndexGateStore(
                    url: $0.appendingPathComponent("spotlight-index-gate.json"))
            } ?? EphemeralSpotlightIndexGateStore()
        let donator = SpotlightDonator(
            index: index,
            spotlight: CoreSpotlightIndexer(
                gateStore: gateStore, log: { AppRuntimeLog.shared.record($0) }))
        self.donator = donator
        // Ask's index lookup is a QUESTION, not a search-box query: `.any` so its content words
        // recall on their own instead of every word having to appear in one transcript, and
        // conversations only, because a note or a recap id can never resolve to a recording.
        // The semantic pass ranks the same donations through Core Spotlight; the planner may
        // only ever rescue a batch with it (`AskRecallPolicy.keywordFirst`), and it is capped so
        // the OS ranks a shortlist rather than the archive.
        let semanticRecall = CoreSpotlightSemanticRecall(log: { AppRuntimeLog.shared.record($0) })
        askRetriever = AskRetriever(
            search: { query, limit in
                let hits =
                    (try? index.search(
                        query, limit: limit, kinds: [.conversation], mode: .any)) ?? []
                return hits.map { AskIndexHit(id: $0.id, score: Float($0.score)) }
            },
            semantic: { query, limit in
                await semanticRecall.rank(query: query, limit: min(limit, 200))
                    .map { AskIndexHit(id: $0.id, score: Float($0.score)) }
            })

        let queue = TranscriptionQueue(database: database, nowMs: nowMs)
        self.queue = queue
        let cloudHealth = CloudHealthMonitor(nowMs: nowMs)
        self.cloudHealth = cloudHealth
        // Wi-Fi-only is a promise Settings makes in writing, so it is enforced where we can:
        // at download START. (The system asset transfer itself exposes no network constraint.)
        localModel = LocalModelManager(
            inventory: SystemSpeechAssetInventory(),
            wifiOnly: { true },
            isOnWiFi: { NetworkReachability.shared.isUnmetered }
        )

        // --- transcription providers ---------------------------------------------------------

        // Audio-carrying requests are held to the user's "Upload Audio" choice here too — the
        // foreground path used to ignore it (see `URLSessionHttpTransport.audioNetwork`).
        let transport = URLSessionHttpTransport(audioNetwork: { settingsBox.cloudUploadNetwork })
        // Whether audio may be SENT right now: the choice, applied to the network the phone is on.
        let uploadAllowedNow: @Sendable () -> Bool = {
            settingsBox.cloudUploadNetwork == .anyNetwork
                || NetworkReachability.shared.allowsWifiOnlyUploads
        }
        let openAiKey: @Sendable () -> String? = { keychain.string(for: .openAiApiKey) }
        let sonioxKey: @Sendable () -> String? = { keychain.string(for: .sonioxApiKey) }
        let cloudConsent: @Sendable () -> Bool = { settingsBox.cloudTranscriptionEnabled }
        let diarize: @Sendable () -> Bool = { settingsBox.speakerLabelsEnabled }
        // "About You" feeds transcription bias and AI grounding — budgeted by the kit, never
        // dumped whole into a prompt.
        //
        // The OpenAI keyword bias needs `derivedTerms`, which an AI extraction produces from the
        // pasted bio. That extractor needs `aiRouter`, built further down, so the read sites
        // reach the refresher through a handle: every transcription asks "are the terms still
        // in step with the bio?", and the refresher answers from a hash without a model call
        // unless the text actually changed.
        let termRefresh = PersonalContextTermRefreshHandle()
        let sonioxContext: @Sendable () -> String? = {
            PersonalContextFormatting.transcriptionText(personalContext.load())
        }
        let sttPrompt: @Sendable () -> String? = {
            termRefresh.nudge()
            return PersonalContextFormatting.openAiSttPrompt(personalContext.load())
        }
        let contextTerms: @Sendable () -> [String] = {
            termRefresh.nudge()
            return PersonalContextFormatting.transcriptionTerms(personalContext.load())
        }
        let aiGrounding: @Sendable () -> String? = {
            PersonalContextFormatting.aiGroundingBlock(personalContext.load())
        }

        // One hold for every door audio leaves by — batch, background upload, live socket — so a
        // provider that refused the ACCOUNT (402/401/403) is sent nothing more, by any path,
        // until a check says it takes work again. Persisted: iOS relaunches this process many
        // times a day, and each relaunch would otherwise rediscover the refusal with a full
        // upload. See `CloudAccountHold` for the 09-29 incident it answers.
        let cloudHold = CloudAccountHold(
            fileURL: containerRoot.appendingPathComponent("cloud_account_hold.json"),
            apiKey: { keychain.string(for: $0.keychainKey) },
            nowMs: nowMs,
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.cloudHold = cloudHold
        // Where work goes right now: the choice, or its backup while the chosen account is held.
        // One set of closures for every path, so no path can disagree about where audio goes.
        let accountHeld: @Sendable (CloudProvider) -> Bool = { cloudHold.active(for: $0) != nil }
        let routedCloudProvider: @Sendable () -> CloudProvider = {
            TranscriptionRouting.provider(
                selected: settingsBox.cloudTranscriptionProvider,
                backup: settingsBox.transcriptionBackup, isHeld: accountHeld,
                hasKey: { keychain.string(for: $0.keychainKey)?.isEmpty == false })
        }
        let routedTranscriptionMode: @Sendable () -> TranscriptionMode = {
            TranscriptionRouting.mode(
                settingsBox.transcriptionMode, selected: settingsBox.cloudTranscriptionProvider,
                backup: settingsBox.transcriptionBackup, isHeld: accountHeld)
        }
        let routedRemoteAi: @Sendable () -> RemoteAiProvider = {
            let chosen = settingsBox.remoteAiProvider
            guard settingsBox.aiBackup != .none else { return chosen }
            return AiRouting.provider(
                selected: chosen, backup: settingsBox.aiBackup,
                openAiHeld: AiRouting.openAiHold(in: cloudHold) != nil)
        }
        let routedAiMode: @Sendable () -> AiProcessingMode = {
            let chosen = settingsBox.aiMode
            guard settingsBox.aiBackup != .none else { return chosen }
            return AiRouting.mode(
                chosen, selected: settingsBox.remoteAiProvider, backup: settingsBox.aiBackup,
                openAiHeld: AiRouting.openAiHold(in: cloudHold) != nil)
        }
        let batchCloud = SelectableCloudTranscriptionProvider(
            selected: routedCloudProvider,
            openAi: OpenAiTranscriptionProvider(
                transport: transport,
                apiKey: openAiKey,
                cloudConsent: cloudConsent,
                diarizationEnabled: diarize,
                sttPrompt: sttPrompt
            ),
            soniox: SonioxTranscriptionProvider(
                transport: transport,
                apiKey: sonioxKey,
                cloudConsent: cloudConsent,
                diarizationEnabled: diarize,
                contextText: sonioxContext,
                contextTerms: contextTerms
            ),
            hold: cloudHold,
            uploadAllowedNow: uploadAllowedNow
        )
        // The local engine resolves per call from the persisted local-model selection: Apple
        // SpeechAnalyzer (the default, with the id read as its language) or a downloaded
        // Parakeet model — on Cactus, or (iOS 27) on Core AI.
        //
        // `isForeground` is UIKit's application state (`AppForegroundProbe`), not
        // `RuntimeForegroundState`: that object is created further down this initializer, and
        // the question here is only whether a cold Core AI specialization may start now.
        AppForegroundProbe.shared.install()
        let localBatch = SelectableLocalTranscriptionProvider(
            selected: { settingsBox.localTranscriptionModelId },
            // Hand Apple's engine the same About You terms the two cloud providers already get.
            // `appleContextualStrings` shapes them to that API's contract (≤100 phrases, short);
            // the provider re-applies the ceiling itself. `termRefresh.nudge()` rides along the
            // way it does for the cloud paths, so the derived terms stay in step with the bio
            // without a timer — see `contextTerms` above.
            makeAppleSpeech: { locale in
                SpeechAnalyzerProvider(
                    locale: locale,
                    contextualStrings: {
                        termRefresh.nudge()
                        return PersonalContextFormatting.appleContextualStrings(
                            personalContext.load())
                    }
                )
            },
            isForeground: { AppForegroundProbe.shared.isForeground },
            log: { AppRuntimeLog.shared.record($0) }
        )
        let router = TranscriptionModeRouter(
            local: localBatch,
            remote: batchCloud,
            transcribeStoredInCloud: BackgroundUploadWiring.storedCloudAttempt(
                cloud: batchCloud, files: files, transport: transport),
            onRemoteOutcome: classifiedCloudOutcomeSink(cloudHealth),
            mode: routedTranscriptionMode,
            // The durable router only: a fallback on a live 5 s chunk is too weak a signal to
            // put on the record, and the durable path reports the same engine anyway.
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.transcriptionRouter = router
        let processor = TranscriptionProcessor(
            queue: queue,
            router: router,
            pcmSource: TranscriptionProcessor.segmentPcmSource(store: store),
            // Mirrors the task state onto the segment's own metadata. Without it
            // `enqueueClosedSegments` (which selects on `isFullyTranscribed`) sees every finished
            // segment as untranscribed and requeues it on every pass — an endless
            // re-transcription loop, and for a cloud user an endless re-upload of the same audio.
            // Detached because the seam is synchronous; the next pass is a pipeline sleep away,
            // so the write always lands first.
            onStateChanged: { segmentId, state in
                Task {
                    try? await store.updateTranscriptionState(
                        segmentId, segmentTranscriptionState(for: state)
                    )
                }
            },
            transcriptStore: transcripts,
            isSegmentOpen: { id in await store.openSegmentIds.contains(id) }
        )

        // The suspension-proof cloud path (plan 4.4). Cloud-PRIMARY modes only: the coordinator
        // re-checks `cloudIsPrimaryTranscription` on every hand-off, so LocalOnly/LocalFirst audio
        // is never uploaded from the background.
        let backgroundUploader = URLSessionBackgroundUploader.shared
        self.backgroundUploader = backgroundUploader
        backgroundUploader.setLog { AppRuntimeLog.runtimeLog.write($0) }
        // A recording going out now is a few seconds of radio. Suspended part-way, it is handed
        // to iOS instead, which on battery has meant hours.
        backgroundUploader.setImmediateStarted { [workInFlight] in
            workInFlight.extend(byMs: 30_000)
        }
        let uploadCoordinator = BackgroundUploadWiring.makeCoordinator(
            uploader: backgroundUploader,
            cloudProvider: batchCloud,
            queue: queue,
            transcripts: transcripts,
            store: store,
            files: files,
            root: containerRoot,
            settings: settingsBox,
            nowMs: nowMs,
            log: AppRuntimeLog.runtimeLog
        )

        let transcription = TranscriptionService(
            queue: queue,
            processor: processor,
            transcriptStore: transcripts,
            store: store,
            database: database,
            settings: settingsBox,
            clock: clock,
            cloudHealth: cloudHealth,
            // Without this the explicit Test Connection silently no-ops and the row spins
            // forever; the selectable provider forwards the probe to whichever cloud backend
            // the user picked.
            connectivityCheck: batchCloud,
            // Without this the background upload path is dead code: cloud-primary segments stop
            // transcribing the moment the app leaves the foreground and sit Pending until the
            // user opens it again.
            uploader: uploadCoordinator,
            // Real now that Parakeet can be the local engine: a resident multi-hundred-MB
            // model must be dropped on backgrounding, memory pressure and idle.
            modelLifecycle: localBatch,
            cloudAccounts: batchCloud,
            cloudFailureText: { TranscriptionFailureKind.classify($0).reason },
            rehearing: StandInRehearing(
                queue: queue, transcripts: transcripts, store: store, database: database,
                cloud: batchCloud, settings: settingsBox, clock: clock,
                log: AppRuntimeLog.runtimeLog,
                send: BackgroundUploadWiring.rehear(
                    cloud: batchCloud, files: files, transport: transport,
                    log: AppRuntimeLog.runtimeLog)),
            log: AppRuntimeLog.runtimeLog
        )

        // --- live audio ----------------------------------------------------------------------

        let liveTap = LiveAudioTap()
        self.liveTap = liveTap
        // The bridge between the live transcribers (actors) and the enrichment pass's synchronous
        // `liveTextOf` seam. The live pass fills it; `EnrichmentService` reads it.
        let livePreviews = LivePreviewCache()
        let monitor = LiveAudioMonitor(decoder: SpeexLiveFrameDecoder(), nowMs: nowMs)
        self.monitor = monitor
        let openSegment = OpenSegmentTracker()
        self.openSegment = openSegment

        let streamingCloud = SelectableStreamingTranscriptionProvider(
            selected: routedCloudProvider,
            openAi: OpenAiRealtimeProvider(apiKey: openAiKey, cloudConsent: cloudConsent),
            soniox: SonioxRealtimeProvider(
                apiKey: sonioxKey,
                cloudConsent: cloudConsent,
                diarizationEnabled: diarize,
                contextText: sonioxContext,
                contextTerms: contextTerms
            ),
            hold: cloudHold,
            uploadAllowedNow: uploadAllowedNow
        )
        // The kit's live/export/playback seams take SYNCHRONOUS readers (they decode on their
        // own executors), so they read the spool through `files` rather than awaiting the actor.
        //
        // The chunk-based preview goes through a router on the SAME mode as everything else, so
        // "Remote first" is remote here too. It is the fallback path: `LiveAudioService` stands
        // it down while the realtime socket below is delivering, so a remote mode does not pay
        // for the same audio twice. Its own router instance (not the durable one) keeps live
        // failures out of the durable path's cloud-health signal — a chunk boundary is a much
        // weaker signal than a whole segment.
        let liveRouter = TranscriptionModeRouter(
            local: localBatch,
            remote: batchCloud,
            mode: routedTranscriptionMode
        )
        let localLive = LiveTranscriber(
            openSegmentId: { openSegment.value },
            readMeta: { files.readMeta($0) },
            readFrames: { files.readFrames($0) },
            router: liveRouter,
            nowMs: nowMs
        )
        self.localLive = localLive
        // The realtime socket is the PREFERRED live path in any remote mode. Its outcomes reach
        // cloud health like every other cloud attempt — without this a live socket that never
        // connects is invisible: the screen quietly shows the on-device fallback and nothing
        // anywhere says the cloud was even tried.
        let liveCloudOutcome = cloudOutcomeSink(cloudHealth)
        // `CloudHealth.message` is rendered verbatim on the Transcription & AI row, so the words
        // are chosen HERE and nowhere deeper.
        let cloudLive = CloudLiveTranscriber(
            tap: liveTap,
            provider: streamingCloud,
            // Not while the account is on hold: this is what stops the socket reconnecting into
            // the same 402 every time the app is opened.
            enabled: { settingsBox.liveCloudEnabled && !batchCloud.isSendingHeld },
            nowMs: nowMs,
            onOutcome: { outcome in
                switch outcome {
                case .ok(let detail): liveCloudOutcome(.ok(detail: detail))
                case .failed(let kind):
                    liveCloudOutcome(.failed(message: kind.reason))
                    streamingCloud.noteFailureKind(kind)
                }
            },
            logFailure: { label, error in
                AppRuntimeLog.shared.record("\(label): \(error)")
            },
            logNote: { note in
                AppRuntimeLog.shared.record(note)
            },
            // Every preview is timed from the segment's first sample. The socket can open in the
            // middle of a recording (back from the background, after a relaunch), so the first
            // frame it sees is not that sample.
            segmentFirstSample: { files.readMeta($0)?.firstSampleIndex }
        )
        self.cloudLive = cloudLive
        let audioExporter = AudioExportManager(
            exportRoot: AudioExportManager.defaultExportRoot(),
            listSegments: { files.listSegments() },
            readMeta: { files.readMeta($0) },
            readFrames: { files.readFrames($0) },
            decodePcm: LiveTranscriber.defaultDecodePcm
        )
        self.audioExporter = audioExporter
        let watches = WatchRegistry()
        self.watches = watches
        let live = LiveAudioService(
            store: store,
            watchInUse: { watches.active.value.id },
            monitor: monitor,
            localLive: localLive,
            cloudLive: cloudLive,
            waveformBuilder: SegmentWaveformBuilder(decoder: SpeexLiveFrameDecoder()),
            exporter: audioExporter,
            playback: SegmentPlaybackController(
                playerFactory: { AVFoundationPcmPlayer() },
                decoder: SpeexLiveFrameDecoder(),
                frameSource: { files.readFrames($0).map(\.payload) }
            ),
            // "Superseded by a durable transcript" means one that covers the segment as it now
            // stands — never merely a file in the store. A recording the app closed on a relaunch
            // can be transcribed in seconds and then reattached by the watch, and the first
            // minute's transcript used to prune the live preview of the quarter of an hour that
            // followed (`SegmentMeta.hasCurrentTranscript`). A segment that is gone has nothing
            // left to preview.
            hasDurableTranscript: { files.readMeta($0)?.hasCurrentTranscript ?? true },
            automaticWavExportEnabled: { settingsBox.automaticWavExportEnabled },
            // Fills the mirror the enrichment pass reads; see `LivePreviewCache`.
            previewCache: livePreviews,
            log: AppRuntimeLog.runtimeLog
        )

        // --- AI ------------------------------------------------------------------------------

        // The remote slot is a switch on `remoteAiProvider`, re-read per call: OpenAI with the
        // person's key, or (iOS 27) Apple Private Cloud Compute — same consent gate, no key.
        // On iOS 26 the PCC provider is simply absent, and a setting that names it fails
        // closed rather than quietly sending to OpenAI. See `RemoteAiProviderSwitch`.
        let applePrivateCloud: AiProvider? = {
            guard #available(iOS 27.0, *) else { return nil }
            return ApplePrivateCloudAiProvider(
                model: ApplePrivateCloudModel(),
                remoteConsent: { settingsBox.remoteAiEnabled },
                grounding: aiGrounding,
                log: { AppRuntimeLog.shared.record($0) }
            )
        }()
        // Named so the developer measurement channel (`AnalysisJobRunner`) can address each
        // side directly; the router is built from the same two instances.
        let onDeviceAi = OnDeviceAiProvider(
            model: FoundationModelsLanguageModel(), grounding: aiGrounding
        )
        let openAiChat = OpenAiChatAiProvider(
            // Its own session: `URLSession.shared`'s 60 s idle timer killed every
            // non-streaming call that thought longer than a minute (a long Ask, a
            // reasoning model). The transcription uploads keep theirs.
            transport: AiHttpTransport.make(),
            apiKey: openAiKey,
            remoteConsent: { settingsBox.remoteAiEnabled },
            model: { settingsBox.aiModel },
            grounding: aiGrounding,
            // The SAME hold the transcription side uses: one OpenAI account, one key. A
            // 402 or a rejected key from either side stops both, and the AI stage's
            // probe or a transcription success lifts it for both.
            accountHold: cloudHold,
            nowMs: nowMs,
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.openAiChat = openAiChat
        let remoteAi = RemoteAiProviderSwitch(
            selected: routedRemoteAi,
            chosen: { settingsBox.remoteAiProvider },
            openAi: openAiChat,
            applePrivateCloud: applePrivateCloud
        )
        let aiRouter = AiModeRouter(
            local: onDeviceAi,
            remote: remoteAi,
            mode: routedAiMode,
            // AI failures had no home. The device's `diagnostics/companion.log` carried link,
            // session, heartbeat and cloud *transcription* lines and not one AI or note-job
            // line, so "my Extended summary keeps failing" could not be taken any further than
            // the sentence on the dock — which was itself naming the wrong provider. Same sink
            // as the pipeline: classified kinds and provider ids, never transcript text.
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.aiRouter = aiRouter

        // The producer for `derivedTerms`. Without it `openAiSttPrompt` is nil for anyone who
        // pastes a bio and never imports contacts — the About You screen's whole promise of
        // getting names and jargon right, silently unbuilt.
        let personalContextTerms = PersonalContextTermRefresher(
            load: { personalContext.load() },
            save: { _ = try personalContext.save($0) },
            extractor: PersonalContextTermExtractor(router: aiRouter),
            nowMs: nowMs,
            // The write-back goes through the store's lock, not a load/save pair: the About You
            // editor and the Contacts/Calendar imports write the same document, and a refresh
            // finishing mid-import used to put the pre-import version back.
            mutate: { _ = try personalContext.mutate($0) },
            // A failed extraction is remembered across launches (with a doubling wait), not
            // re-run on every one of the many launches iOS gives this app a day.
            failureFileURL: containerRoot.appendingPathComponent(
                "ai/personal_context_terms_failure.json"),
            log: { AppRuntimeLog.shared.record($0) }
        )
        self.personalContextTerms = personalContextTerms
        termRefresh.install(personalContextTerms)
        // Catch up at launch so a bio pasted during onboarding is already biasing the first
        // recording, rather than only from the second one onwards.
        Task { await personalContextTerms.refreshIfNeeded() }

        // What recorded audio holds. Built before enrichment because its mask is part of what the
        // AI layer reads: stretches judged to hold no conversation are left out of titles,
        // summaries, follow-ups and recaps (never out of search, playback or the transcript).
        let audioContentStore = AudioContentStore(db: database)
        self.audioContentStore = audioContentStore
        let audioContent = AudioContentService(
            listSegments: { await store.listSegments() },
            speechTimingsOf: { transcripts.loadSpeechTimings($0) },
            transcriptVersionOf: { transcripts.version($0) },
            store: audioContentStore,
            nowMs: nowMs,
            log: AppRuntimeLog.runtimeLog,
            // Method 2 reads the words through the person's own AI mode and consent, like
            // titles do: lyrics, TV and announcements stop being titled as conversation.
            judge: { try await aiRouter.run($0) }
        )
        self.audioContent = audioContent
        let audioContentMask = audioContent.mask
        // The AI workers memoise against this. A verdict that withholds part of a transcript
        // from the models changes it, so what was built from that text is built again.
        let aiTranscriptVersion: @Sendable (String) -> String = {
            "\(transcripts.version($0))#\(audioContentMask.aiFingerprint($0))"
        }

        let enrichment = EnrichmentService(
            worker: EnrichmentWorker(
                annotations: annotations, router: aiRouter, nowMs: nowMs,
                // One `stat` per member per pass instead of a decoded transcript: the workers
                // memoise what they learned from a transcript against this.
                transcriptVersionOf: aiTranscriptVersion
            ),
            // Follow-ups are two passes over one store of candidates: extraction proposes from
            // a single conversation, curation decides across all of them. Both are handed the
            // conversation's own title and summary so the model reads a recording the way the
            // Library shows it rather than as an anonymous wall of speech.
            followUps: FollowUpWorker(
                candidates: followUpCandidates,
                state: try FollowUpExtractionStore(db: database),
                router: aiRouter,
                nowMs: nowMs,
                timeZone: { .current },
                contextOf: { conversationId in
                    guard let annotation = try? await annotations.load(conversationId)
                    else { return nil }
                    return FollowUpConversationContext(
                        title: annotation.title, summary: annotation.summary)
                },
                transcriptVersionOf: aiTranscriptVersion,
                measureEpoch: "\(BuildInfo.gitRevision) \(BuildInfo.builtAtISO8601)"
            ),
            curator: FollowUpCurator(
                candidates: followUpCandidates,
                followUps: followUps,
                router: aiRouter,
                nowMs: nowMs,
                timeZone: { .current },
                titleOf: { conversationId in
                    (try? await annotations.load(conversationId))?.title
                },
                // The zone the candidate's words were RECORDED in (Q16): the day they were said
                // and the day they are due are dates there, not wherever the phone is now.
                recordedZoneOf: { segmentId in
                    files.readMeta(segmentId)?.recordedTimeZone.flatMap(TimeZone.init(identifier:))
                }
            ),
            annotations: annotations,
            store: store,
            database: database,
            pauseJournal: pauseJournal,
            transcriptOf: { transcripts.load($0) },
            // The open member's rolling text. Without it a live conversation had a combined length
            // of zero, so it stayed untitled — no provisional title, no summary — for the whole
            // recording, which for a long conversation is many minutes of a blank "Recording now"
            // row. The previews live behind actors and this seam is synchronous, so the live pass
            // mirrors them into `LivePreviewCache` and this reads the mirror.
            liveTextOf: { livePreviews.text(for: $0) },
            donator: donator,
            // The optional semantic half of conversation splitting. It only ever adjudicates
            // joins the structural layer already flagged (8–25 minutes of settled quiet), one
            // batched call, verdicts cached — and with the AI layer off it does nothing and the
            // grouping is purely structural.
            boundaryReviewer: BoundaryReviewer(
                reviews: BoundaryReviewStore(db: database), router: aiRouter, nowMs: nowMs
            ),
            // Turn timings only. The boundary layer sweeps EVERY segment on a regroup, and
            // `transcripts.load` would decode each one's per-word timing array — megabytes on a
            // full library — just to discard it.
            speechTimingsOf: { transcripts.loadSpeechTimings($0) },
            clock: clock,
            log: AppRuntimeLog.runtimeLog,
            // For the held-AI-account probe's schedule: opening the app is when a person who
            // just topped up is looking.
            isForeground: { AppForegroundProbe.shared.isForeground },
            audioContentMask: audioContentMask,
            audioContentStore: audioContentStore,
            loadAudioContent: { try await audioContent.loadSaved() },
            moments: MomentReviewWorker(store: MomentStore(db: database), router: aiRouter, nowMs: nowMs)
        )

        let recap = RecapService(
            engine: DailyRecapEngine(
                // The store's cached index, not `files.listSegments()`, which parses every
                // sidecar off disk each call — measured at 2.4 CPU-s per 90 s on a charger.
                listSegments: { await store.listSegments() },
                // Collapsed, like every other model input (see `TranscriptCleanup.swift`): a
                // day containing one looped recording would otherwise hand the recap 12 000
                // words of the same sentence and get a day summarised around it.
                // And without the stretches judged to hold no conversation: a day is not
                // summarised around the TV that was on.
                transcriptTextOf: {
                    transcripts.load($0.segmentId)?.piece($0).withLoopedArtefactsCollapsed()
                        .withStretchesWithheld(audioContentMask.aiRanges($0.segmentId)).text
                },
                contributions: { await enrichment.shownContributions() },
                store: recapStore,
                run: { request in try await aiRouter.run(request) },
                prompt: AiPromptTemplates.dailySummary,
                onRecapSaved: makeRecapDonationHook(
                    donator: donator, clock: clock, log: AppRuntimeLog.runtimeLog
                ),
                log: { AppRuntimeLog.shared.record($0) },
                // A day longer than the FIRST provider can read in one call is recapped in
                // pieces and merged — never handed whole to a model that cuts it to its first
                // hour (the 2026-09-22/23 recaps).
                singleCallCapacityChars: {
                    await aiRouter.firstCallInputChars(remoteModelId: settingsBox.aiModel)
                }
            ),
            store: recapStore,
            // History's day headlines and week and month briefs, from those recaps. Through the
            // person's own AI mode like every other summary; weeks laid out as the History tab
            // lays them (the phone's calendar), days dated as it dates them (5 AM, phone zone).
            briefs: PeriodBriefEngine(
                recaps: recapStore,
                briefs: PeriodBriefStore(db: database),
                run: { request in try await aiRouter.run(request) },
                todayKey: {
                    LogicalDay.dateKey(forMs: nowMs(), timeZoneID: TimeZone.current.identifier)
                },
                firstWeekday: { Calendar.current.firstWeekday },
                nowMs: nowMs,
                log: { AppRuntimeLog.shared.record($0) }
            )
        )

        // --- receiver ------------------------------------------------------------------------

        let lossEvaluator = LossEventEvaluator(
            notifier: NativeSurfaceCoordinator.lossNotifier,
            captureIsActive: { settingsBox.captureIntent == .active },
            // The other half of the safeguard, ported and never connected: a pause journal row
            // can outlive an intent flip during teardown, and with the default `{ false }` a
            // "we missed some audio" alert could fire for a window the user deliberately paused.
            isPaused: { (try? await pauseJournal.openInterval()) != nil }
        )
        let wake = WakeChannel()
        let foreground = RuntimeForegroundState()
        self.foregroundState = foreground

        // Developer measurement channel: dormant unless a job file has been copied into
        // `analysis/inbox` from a paired Mac (see `AnalysisJobRunner`). Lets a measurement use
        // this app's own keys and AI path without a key leaving the phone.
        let analysisRunner = AnalysisJobRunner(
            root: containerRoot, remote: remoteAi, local: onDeviceAi, openAiKey: openAiKey,
            transport: AiHttpTransport.make(),
            isCharging: { foreground.devicePower.isPluggedIn },
            log: AppRuntimeLog.runtimeLog)
        Task.detached(priority: .utility) { await analysisRunner.pollForever() }
        let diagnostics = DiagnosticsService(
            store: store,
            retention: retention,
            taskCounts: { (try? queue.stateCounts()) ?? [:] },
            isForeground: { foreground.value },
            clock: clock,
            enrichment: {
                (await enrichment.awaitingEnrichmentCount(), await enrichment.isEnriching)
            },
            coldStorage: { await coldStorage.summary() }
        )

        // The receiver fires coverage triggers (segment opened, segment closed, pause applied)
        // from the moment it is built, but `CoverageSnapshotService` cannot exist yet — it reads
        // the receiver's own state for the status it writes. The relay closes that loop below.
        let coverageTriggers = CoverageTriggerRelay()

        // Built and prepared HERE, synchronously during launch: iOS hands `willRestoreState` only
        // to a central manager that already exists when the process comes up. The link used to
        // create its manager lazily on the first user-driven connect, so a Core Bluetooth
        // relaunch found no manager, got no restored peripheral, and the whole restoration path
        // never ran once in production.
        let watchCentral = WatchCentral(registry: watches)
        self.watchCentral = watchCentral
        // Every Core Bluetooth transition now also lands in Detailed Logs. Without this the one
        // screen a person can read on the phone said "Nothing logged yet" during the exact
        // failure it exists for, because the adapter only ever wrote to NSLog.
        watchCentral.logSink = AppRuntimeLog.receiverLog
        // Wired before the central exists: `willRestoreState` is the first delegate callback and
        // can land within a millisecond of `prepareForRestoration()`.
        watchCentral.onStateRestored = { AppComposition.noteStateRestored() }
        watchCentral.prepareForRestoration()

        // The `audio` background mode's other half. Without it the app is suspended between Core
        // Bluetooth wakes, its keepalive stops firing, and the watch's 15 s liveness watchdog
        // stops the microphone — which is the whole of "it barely records anything unless I'm in
        // the app". The receiver takes and releases it with the user's capture intent.
        let residency = BackgroundResidency(log: AppRuntimeLog.runtimeLog)
        self.residency = residency

        // Second line of defence, for the windows residency cannot cover — a phone call has taken
        // the audio session, or the audio stack refused to start. Taken synchronously inside the
        // Core Bluetooth callback, because everything downstream of it is asynchronous and the
        // risk is being suspended between the delegate returning and the frame reaching disk.
        let activity = BackgroundActivityAssertion(log: AppRuntimeLog.runtimeLog)
        self.backgroundActivity = activity
        let telemetry = self.telemetry
        watchCentral.onInboundNotification = { [weak residency] in
            telemetry.noteInboundNotification()
            // Only when residency is NOT holding us up. While it is, the process cannot be
            // suspended and the assertion buys nothing — and a background task renewed by every
            // notification is never released, which is precisely the shape iOS kills with
            // 0x8badf00d. Residency is what buys runtime; this only covers the windows where
            // residency is absent (an interruption, or an audio stack that refused).
            guard residency?.state.value != .held else { return }
            activity.renew()
        }

        let receiver = ReceiverService(
            registry: watches,
            links: watchCentral,
            store: store,
            retention: retention,
            resumeStore: { FileReceiverResumeStore(root: containerRoot, watch: $0) },
            config: ReceiverConfig(
                receiverId: AppComposition.receiverId(keychain: keychain),
                receiverName: AppComposition.receiverName
            ),
            clock: clock,
            initialIntent: settings.captureIntent,
            liveMonitor: monitor,
            liveAudioTap: liveTap,
            pauseJournal: pauseJournal,
            watchUse: watchUse,
            lossEvaluator: lossEvaluator,
            residency: residency,
            // Awake on its own account only while on screen, while a timed pause has to end,
            // while short work is in flight, or on the charger (where it costs nothing and the
            // catch-up work needs the time); otherwise the watch's notifications are what wake
            // it. See `BackgroundWake`.
            stayAwake: { [timedResume = settings.timedResumeArmed, workInFlight, foreground] in
                AppForegroundProbe.shared.isForeground || timedResume.value || workInFlight.isHeld
                    || foreground.devicePower.isPluggedIn
            },
            onStoreEvent: { wake.signal() },
            onCoverageTrigger: { await coverageTriggers.fire($0) },
            log: AppRuntimeLog.runtimeLog,
            sessionLog: AppRuntimeLog.receiverLog,
            // Foreground entry starts the receiver before `runtime.start()` has recovered the
            // store; the gate inside the service keeps the session from opening a segment that
            // recovery would then close as interrupted.
            sessionWaitsForStoreRecovery: true
        )
        self.receiver = receiver

        // A mark saves a moment; only an explicit request creates a reminder.
        let moments = MomentStore(db: database)
        Task {
            await receiver.setMomentHandler { marked in
                do {
                    let inserted = try await moments.add(Moment(
                        id: marked.id, wallMs: marked.wallMs,
                        onAudioClock: marked.onAudioClock, createdAtMs: marked.receivedAtMs,
                        wasRecording: marked.wasRecording))
                    if inserted { AppRuntimeLog.shared.record("moment saved \(marked.id)") }
                    return true // A duplicate is already durably stored too.
                } catch {
                    AppRuntimeLog.shared.record("moment save failed: \(error)")
                    return false
                }
            }
        }

        let cascade = DeleteCascade(
            store: store,
            transcription: transcription,
            annotations: annotations,
            aiOutputs: aiOutputs,
            followUps: followUps,
            candidates: followUpCandidates,
            recaps: recap,
            enrichment: enrichment,
            index: index,
            donator: donator,
            lossEvaluator: lossEvaluator,
            // A manual split/join is keyed by the segment after the join, so deleting that segment
            // must take the decision with it.
            boundaryOverrides: BoundaryOverrideStore(db: database),
            audioContent: audioContent,
            // Deleting a conversation that ends mid-segment silences that range of the audio in
            // place; the waveform cache is keyed on the frame count, which does not change.
            live: live,
            // A range delete on audio that is in iCloud fetches it first.
            coldStorage: coldStorage,
            // Eight `log.failure` sites — a delete that leaves the transcript, the AI outputs or
            // the Spotlight entry behind reported success and recorded nothing anywhere.
            log: AppRuntimeLog.runtimeLog
        )
        let deferredDeletes = DeferredDeleteBuffer(cascade: cascade, clock: clock)
        let conversations = ConversationQueries(db: database)

        let snapshots = CoverageSnapshotService(
            store: store,
            // The writer's own doc says a silent snapshot failure is indistinguishable from a
            // widget nobody wired up, and that "has already cost a debugging session" — and then
            // it was constructed with the silent default anyway.
            writer: CoverageSnapshotWriter(log: AppRuntimeLog.runtimeLog),
            clock: clock,
            statusOf: {
                // The widget's status line must be the SAME derivation the Today card shows —
                // one status engine, never a second vocabulary (including the 6.7 precedence:
                // transcripts-off only matters while capture is actually meant to be running).
                if !settingsBox.transcriptsConfigured, settingsBox.captureIntent != .off {
                    return .transcriptsOff
                }
                return statusModel(
                    state: receiver.state.value,
                    intent: settingsBox.captureIntent,
                    watchServiceStateRaw: receiver.watchServiceState.value,
                    deviceName: receiver.deviceName.value,
                    linkFault: WatchLinkFault.classify(
                        state: receiver.state.value,
                        protocolError: receiver.lastProtocolError.value,
                        info: receiver.watchInfo.value,
                        watchServiceStateRaw: receiver.watchServiceState.value
                    ),
                    // The widget's honesty problem is not staleness of the FILE — the pipeline
                    // heartbeat keeps rewriting that for as long as the app lives, so the 30-minute
                    // bound never trips while a starved link is claiming to record. It is staleness
                    // of the DATA, and this is where that is settled: one status engine, weighed
                    // the same way for the card and for every native surface downstream of it.
                    streamVerdict: receiver.streamEvidence.value.verdict(nowMs: clock.nowMs)
                )
            },
            pauseJournal: pauseJournal,
            // Snapshot v2: what the widget shows besides coverage — the conversation being
            // recorded, its newest line, and the open follow-ups. This is the ONLY part of the
            // snapshot that reads the database, and the conversation half is skipped whenever
            // capture is not actually running.
            liveContextOf: { isRunning in
                var context = CoverageLiveContext()
                let open = (try? await followUps.list(scope: .open, nowMs: clock.nowMs)) ?? []
                context.openFollowUpCount = open.count
                context.followUps = open.prefix(3).map {
                    CoverageSnapshot.FollowUpRef(
                        id: $0.id, text: $0.text, conversationId: $0.sourceConversationId
                    )
                }
                guard isRunning else { return context }

                let rows = ((try? await conversations.library()) ?? []).flatMap(\.rows)
                guard let live = rows.first(where: \.isLive) else { return context }
                context.conversationTitle = live.title

                // Newest words first: the open segment's live preview if one exists, else the
                // durable transcript of the newest member that has one. Never a fabricated
                // placeholder — an empty line reads honestly as "nothing recognized yet".
                let openSegmentId = await store.openSegmentId(of: watches.active.value.id)
                if let openSegmentId {
                    let preview = LiveTranscriptPreview.merged(
                        cloud: await cloudLive.previews[openSegmentId],
                        local: await localLive.previewFor(openSegmentId)
                    )
                    context.latestLine = Self.lastLine(of: preview?.segments.map(\.text))
                }
                if context.latestLine == nil {
                    let detail = try? await conversations.detail(id: live.id)
                    // The conversation's PIECE of each member: the live conversation usually
                    // starts partway through a segment, and the last line of the one before
                    // it is not this conversation's latest anything.
                    for piece in (detail?.pieces ?? []).reversed() {
                        let text = transcripts.load(piece.segmentId)?.piece(piece).text
                        if let line = Self.lastLine(of: text.map { [$0] }) {
                            context.latestLine = line
                            break
                        }
                    }
                }
                return context
            }
        )
        // …and the loop closes here. Without this line the receive path — the ONLY thing running
        // while the app is backgrounded and actually recording — never rewrites the widget's
        // file, so a live conversation ages past the 30-minute staleness cut and every widget
        // quietly falls back to "as of <hours ago>".
        coverageTriggers.connect { [snapshots] trigger in await snapshots.refresh(trigger) }

        let importer = LegacyImporter(
            containerRoot: containerRoot,
            database: database,
            log: { AppRuntimeLog.shared.record($0) }
        )
        let importRunner = LegacyImportRunner(
            importer: importer, log: AppRuntimeLog.runtimeLog
        )
        // The sequencer has always announced each step through `onStep`; nothing supplied the
        // closure, so its default `{ _ in }` swallowed every one of them. On a migrated first
        // launch that recovery takes tens of seconds — during which Today truthfully has no
        // rows and therefore showed the first-run "Ready when you are." empty state to someone
        // with hundreds of recordings. This is the closure that was missing.
        let startupActivity = StartupActivity()
        self.startup = startupActivity
        let startup = StartupSequencer(
            steps: StartupSteps(
                runLegacyImportIfNeeded: {
                    let imported = try await importRunner.runIfNeeded()
                    // The importer writes the migrated preferences into the App Group AFTER
                    // `AppSettings` was constructed. Without this re-read, a migrated user who
                    // finished onboarding long ago would be shown the gate for one launch.
                    await MainActor.run { settings.reloadFromDefaults() }
                    return imported
                },
                recoverStore: {
                    await watchUse.load(watches.active.value)
                    try await store.recover()
                },
                sweepQuarantine: {
                    let swept = await store.sweepQuarantine()
                    guard swept.removed > 0 || swept.retainedWithAudio > 0 else { return }
                    AppRuntimeLog.shared.record(
                        "quarantine sweep: removed \(swept.removed) empty, "
                            + "kept \(swept.retainedWithAudio) with audio"
                    )
                },
                recoverQueue: { try await transcription.recoverOnStart() },
                enforceRetention: { try await retention.enforce() },
                // Retention's deletions at startup: expired on the archive server, not deleted.
                cascadeDeleted: { _ = await cascade.deleteSegment($0, reason: .expired) },
                enqueueClosedSegments: { try await transcription.enqueueClosedSegments() },
                // History places a follow-up by when it was said; rows extracted before that was
                // stored get it here, once per launch, after the receiver is already up.
                fillFollowUpWallTimes: {
                    try await runFollowUpWallTimeFill(
                        database: database, store: store, log: AppRuntimeLog.runtimeLog)
                },
                refreshDiagnostics: { await diagnostics.refresh() },
                // Recordings made before the store kept the watch's quiet records drew that quiet
                // as recorded audio; this gives them the records, a bounded slice per launch.
                accountForUnrecordedHoles: {
                    let repair = try await store.accountForUnrecordedHoles()
                    _ = try await FollowUpWallTimeFill(db: database).run(
                        refineApproximate: true, metaOf: { await store.readMeta($0) })
                    guard repair.repaired > 0 else { return }
                    AppRuntimeLog.shared.record(
                        "unrecorded holes: \(repair.repaired) recording(s) accounted for, "
                            + "\(repair.quietFrames / 3000) min quiet, "
                            + "\(repair.lossFrames / 3000) min missing; "
                            + "\(repair.remaining) left"
                    )
                }
            ),
            onStep: { startupActivity.record($0) },
            log: AppRuntimeLog.runtimeLog
        )

        // The Pebble Audio archive sync (`server/docs/sync-protocol.md`): text to the server the
        // person links, audio only as a clip an assistant asks for. Its payloads read what the
        // app's own AI layer reads — the stored grouping, the transcripts without word timings,
        // the music/TV mask — and it does nothing until a server is linked.
        let archiveDirectory = containerRoot.appendingPathComponent("archive-sync", isDirectory: true)
        let archiveBuilder = ArchivePayloadBuilder(
            sources: ArchivePayloadBuilder.Sources(
                database: database,
                readMeta: { await store.readMeta($0) },
                listSegments: { await store.listSegments() },
                transcript: { transcripts.loadWithoutWords($0) },
                transcriptVersion: { transcripts.version($0) },
                mask: audioContentMask,
                audioContent: audioContentStore,
                provisionalIds: { await enrichment.provisionalConversationIds() },
                nowMs: nowMs,
                transcriptWithWords: { transcripts.load($0) }
            )
        )
        let archiveSync = ArchiveSyncService(
            ArchiveSyncService.Dependencies(
                outbox: ArchiveOutbox(db: database),
                builder: archiveBuilder,
                requests: ArchiveRequestHandler(
                    sources: ArchiveRequestHandler.Sources(
                        builder: archiveBuilder,
                        readFrames: { await store.readFrames($0) },
                        // A clip of audio that has moved to iCloud brings it back first.
                        fetchColdAudio: { try await coldStorage.fetch(segmentIds: $0) },
                        temporaryDirectory: archiveDirectory.appendingPathComponent(
                            "clips", isDirectory: true),
                        nowMs: nowMs,
                        // The phone's own gate on what assistants ask for (clips, edits, the
                        // scope), whatever the server believes.
                        permissions: { settingsBox.archiveSync.preferences }
                    )
                ),
                http: URLSessionArchiveHTTP(),
                uploads: URLSessionArchiveUploader.shared,
                settings: { settingsBox.archiveSync },
                token: { keychain.string(for: .archiveDeviceToken) },
                directory: archiveDirectory,
                clock: clock,
                isForeground: { foreground.value },
                isCharging: { foreground.devicePower.isPluggedIn },
                log: AppRuntimeLog.runtimeLog
            )
        )
        self.archiveSync = archiveSync

        // The device status reads only what is already in memory — the receiver's published
        // state, the settings mirror, the widget's last snapshot, and the segment store's
        // cached audio byte count.
        let phoneBattery = OSAllocatedUnfairLock<Int?>(initialState: nil)
        self.phoneBatteryPercent = phoneBattery
        let deviceStatus = ArchiveDeviceStatusReporter(
            ArchiveDeviceStatusReporter.Dependencies(
                outbox: ArchiveOutbox(db: database),
                settings: { settingsBox.archiveSync },
                inputs: {
                    ArchiveDeviceStatusInputs(
                        nowMs: clock.nowMs,
                        captureIntent: settingsBox.captureIntent,
                        receiverState: receiver.state.value,
                        // The link remembers the watch it was bound to, across launches.
                        watchBound: receiver.deviceName.value != nil,
                        lastAudioAtMs: receiver.streamEvidence.value.lastAudioAtMs,
                        watchBatteryPercent: receiver.watchBatteryPercent.value,
                        watchFirmware: receiver.watchFirmwareRevision.value,
                        coverage: await snapshots.latest,
                        phoneBatteryPercent: phoneBattery.withLock { $0 })
                },
                // The recordings on the phone, counted as Settings → Storage counts them.
                storageUsedBytes: { await store.closedAudioBytesOnPhone() },
                clock: clock,
                log: AppRuntimeLog.runtimeLog
            )
        )
        self.deviceStatus = deviceStatus

        // The two-microphone test (Diagnostics). The assertion carries a clip being copied through
        // the phone being put down, and the lease keeps the receiver awake with it; both are
        // renewed only while a test is running.
        let micTestAwake = BackgroundActivityAssertion(log: AppRuntimeLog.runtimeLog)
        let micTests = DualMicTestRecorder(
            link: receiver,
            store: DualMicClipStore(directory: DualMicClipStore.defaultDirectory()),
            clock: clock,
            watchFirmware: {
                receiver.watchFirmwareRevision.value ?? receiver.watchInfo.value?.fwVersionText
            },
            watchHardware: { receiver.watchHardware.value.revision },
            appBuild: "\(BuildInfo.gitRevision) \(BuildInfo.builtAtISO8601)",
            keepAwake: { [workInFlight] in
                micTestAwake.renew()
                workInFlight.extend()
            },
            log: { AppRuntimeLog.shared.record("mictest  \($0)") })
        self.micTests = micTests

        let runtime = CompanionRuntime(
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
                log: AppRuntimeLog.runtimeLog,
                audioContent: audioContent,
                coldStorage: coldStorage,
                archiveSync: archiveSync,
                voiceRecognition: voiceRecognition,
                deviceStatus: deviceStatus,
                micTests: micTests
            ),
            wake: wake
        )
        self.runtime = runtime
        let lifecycle = AppLifecycleCoordinator(runtime: runtime, log: AppRuntimeLog.runtimeLog)
        self.lifecycle = lifecycle
        lifecycleObserver = UIApplicationLifecycleObserver(coordinator: lifecycle)
    }

    // MARK: - Install

    /// The last thing actually said, for the widget's one line of live transcript. Takes the
    /// newest non-blank sentence out of the newest non-blank block and trims it, so the widget
    /// never shows a leading fragment of a paragraph it has no room for.
    nonisolated static func lastLine(of texts: [String]?, limit: Int = 160) -> String? {
        guard let texts else { return nil }
        for text in texts.reversed() {
            let sentences =
                text
                .replacingOccurrences(of: "\n", with: " ")
                .components(separatedBy: CharacterSet(charactersIn: ".!?"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard var line = sentences.last else { continue }
            if line.count > limit { line = String(line.suffix(limit)) }
            return line
        }
        return nil
    }

    /// `-demo-data` keeps the screens on the artboard sample set instead of the live graph, so a
    /// populated Today/Library/Conversation can be reviewed — dark mode, Dynamic Type, layout —
    /// without a watch in the room. DEBUG only: the real graph is still built and started, only
    /// the three display holders are left pointing at the mocks.
    static var usesDemoData: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-demo-data")
        #else
        return false
        #endif
    }

    private func install(nativeSurfaces: NativeSurfaceCoordinator) {
        // Spotlight donation reuses this database connection rather than opening a second pool,
        // and the one donator, so the foreground pass honours "Siri & Spotlight can see" like
        // everything else. Its conversations go through the pipeline's own donation, which
        // indexes the conversation's pieces with loops collapsed — the pass replaces the
        // document, so a thinner donation here would erase what the pipeline wrote.
        let enrichment = runtime.enrichment
        // The pass starts in the foreground but may outlive it; in the background it goes on
        // only while `BackgroundWorkPolicy` would let catch-up run (on the charger, by default).
        let foregroundState = self.foregroundState
        let settingsBox = settings.runtimeSettings
        nativeSurfaces.attachDatabase(
            database, donator: donator,
            shouldContinue: {
                foregroundState.value || BackgroundWorkPolicy.decide(
                    settingsBox.backgroundCatchUp, foregroundState.devicePower
                ).isRun
            }
        ) { conversationIds in
            await enrichment.donate(conversationIds: conversationIds)
        }
        // Held so Diagnostics → Rebuild Search Index can clear the donation watermark it owns.
        self.nativeSurfaces = nativeSurfaces
        // Every launch, scene or not. A restoration relaunch, a BGProcessingTask, or a Siri
        // invocation never reaches `RootView`'s `.task`, so without this a capture request left
        // in the App Group by Control Center or a widget sat unread in a process that was awake.
        nativeSurfaces.startCrossProcessListeners()

        // A settings change that could unblock work wakes the pipeline immediately. It revives
        // given-up transcriptions only when it changed something that could rescue one
        // (`TranscriptionRecoveryKey`); the last key seen is kept under a lock because the
        // callback is `@Sendable` and may arrive off the main actor.
        let runtime = self.runtime
        let settingsMirror = settings.runtimeSettings
        let lastRecoveryKey = OSAllocatedUnfairLock(
            initialState: settingsMirror.transcriptionRecoveryKey)
        // The AI twin (`AiRecoveryKey`): mode, remote provider, model. Only a change in one of
        // them resets the AI retry budgets — the charger and thermal callbacks that also land
        // here must not, or every failed title would be retried dozens of times a day.
        let lastAiRecoveryKey = OSAllocatedUnfairLock(initialState: settingsMirror.aiRecoveryKey)
        // The archive sync hears about its own settings (a link, an unlink, the switch) and
        // nothing else: every other settings write would otherwise be a pass for nothing.
        let archiveSync = self.archiveSync
        let lastArchiveSettings = OSAllocatedUnfairLock(initialState: settingsMirror.archiveSync)
        settings.onRuntimeSettingsChanged = {
            let archiveNow = settingsMirror.archiveSync
            let archiveChanged = lastArchiveSettings.withLock { last -> Bool in
                defer { last = archiveNow }
                return last != archiveNow
            }
            if archiveChanged { Task { await archiveSync.settingsChanged() } }
            let now = settingsMirror.transcriptionRecoveryKey
            let changed = lastRecoveryKey.withLock { last -> Bool in
                defer { last = now }
                return last != now
            }
            runtime.notifyConfigChanged(reviveFailures: changed)
            Task { @MainActor in await CloudAccountAlerts.shared.refresh() }
            let aiNow = settingsMirror.aiRecoveryKey
            let aiChanged = lastAiRecoveryKey.withLock { last -> Bool in
                defer { last = aiNow }
                return last != aiNow
            }
            if aiChanged { runtime.notifyAiConfigurationChanged() }
        }
        NetworkReachability.shared.setOnChange { [weak runtime] in
            runtime?.notifyConfigChanged(reviveFailures: false)
        }
        settings.onApiKeyChanged = {
            runtime.notifyConfigChanged(reviveFailures: true)
            // The OpenAI key is the AI side's key too.
            runtime.notifyAiConfigurationChanged()
            Task { @MainActor in await CloudAccountAlerts.shared.refresh() }
        }
        // A cloud account that takes work again un-parks what its hold parked, now — the
        // transcription queue AND the AI jobs its hold had been backing off.
        cloudHold.onLifted { _ in
            runtime.notifyConfigChanged(reviveFailures: true)
            runtime.notifyAiConfigurationChanged()
        }

        // An account refused, or working again, is news (`CloudAccountAlerts`) and, with a backup
        // named, work that can move now: the pass is woken so what the refusal parked goes to it.
        if !Self.usesDemoData { installCloudAccountAlerts() }

        // The screens' data-source holders, flipped from mocks to the live graph. Onboarding is
        // one of them: without this it would pair against `MockWatchPairingSource` and the first
        // real connection would only happen later, from Today's Start.
        let today = LiveTodayDataSource(composition: self)
        todaySource = today
        if !Self.usesDemoData {
            AppDataSources.current = AppDataSources(today: today, live: today)
            AskLibraryDataSources.current = LiveLibraryDataSources.make(composition: self)
            VoiceSources.current = LiveVoiceSource(composition: self)
            MomentsDataSources.current = LiveMoments(composition: self)
            let history = makeHistory(today: today)
            self.history = history
            HistoryDataSources.current = HistoryDataSources(history: history)
            SettingsDataSources.current = LiveSettingsDataSources.make(
                composition: self, capture: today
            )
            WatchesSources.live = LiveWatches(receiver.watches)
            OnboardingDataSources.current = OnboardingDataSources(
                pairing: LiveWatchPairingSource(composition: self)
            )
        } else {
            #if DEBUG
            VoiceSources.current = DemoVoiceSource()
            #endif
            // The mock snapshot says "Recording · connected" while `AppSettings` is a fresh
            // install saying off — so the review build drew a green "Recording" card with the
            // switch beside it turned OFF. Nothing was broken in the app, but a screen that
            // contradicts itself is worthless for reviewing exactly the surface it exists to
            // review, and it looks precisely like the bug the shared capture control was
            // written to prevent. The demo world states what its own data already claims.
            settings.captureIntent = .active
            settings.onboardingComplete = true
            // `-assistantsDemo <state>`: the AI Assistants and Privacy review states.
            AssistantsDemo.apply(to: settings)
            #if DEBUG
            CloudAccountDemo.apply(to: settings)
            #endif
        }

        registerBackgroundTask()

        // TRAP (scene manifest): app-delegate lifecycle callbacks never fire in this app, so the
        // coordinator is driven by NOTIFICATION observers plus the explicit events below.
        lifecycleObserver.start()
        let lifecycle = self.lifecycle
        Task { await lifecycle.handle(.didFinishLaunching) }
        today.start()
        FocusQuietTimeController.shared.start(receiver: receiver)
        DualMicTestController.shared.start(receiver: receiver, recorder: micTests)
        startHeartbeat()

        // iOS 27 surfaces and telemetry. Each lives in its own `AppComposition+<Feature>.swift`
        // extension so the workstreams that own them never edit this function; every one of
        // them is a no-op below the OS version that has the framework.
        installEntitySurfaces()
        installNowPlaying()
        MuseComposition.startPushToTalk()
        RemindersComposition.start()
        installTelemetry()
        installSonioxLevelTest()

        // The device conditions the catch-up policy judges on. Pushed into the shared foreground
        // state (which the pass closures already read synchronously) and the pipeline woken on
        // every change, so plugging in starts the backlog clearing within seconds rather than
        // whenever the next background pass happens to come round.
        let power = self.devicePower
        power.onChange = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.foregroundState.devicePower = power.snapshot
                // Wake only: the charger and thermal state say when work may run, never that a
                // failure's cause went away.
                self.runtime.notifyConfigChanged(reviveFailures: false)
                self.scheduleChargingCatchUp()
                // Plugging in, Low Power Mode or a low battery changes how long the watch holds.
                self.runtime.refreshDeliveryHold()
            }
        }
        power.start()
        foregroundState.devicePower = power.snapshot
        // The device status's first reading comes before the first heartbeat.
        let phoneBatteryNow = HeartbeatTelemetry.phoneBatteryPercent()
        phoneBatteryPercent.withLock { $0 = phoneBatteryNow }

        // Nothing can suspend us in the foreground, so the assertion is pure liability there —
        // a leaked background task is a 0x8badf00d kill. Dropped on activation, and left to the
        // inbound-notification path to take again once we are backgrounded.
        let activity = self.backgroundActivity
        let central = self.watchCentral
        let telemetry = self.telemetry
        foregroundReleaseToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in
            activity.release()
            telemetry.noteForeground()
            // The link arms its give-up watchdog only when someone is watching — see
            // `CoreBluetoothAudioGattLink.isForeground`.
            central.setForeground(true)
        }
        backgroundMarkToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in central.setForeground(false) }
        // The launch itself: `.background` here means iOS started us headless, and the link must
        // already know that before its first connect attempt. Unreliable on its own — every
        // process start in the 2026-09-08 recorder read `.active`, headless wakes included — so it
        // is only a seed; `handleRestorationRelaunch()` and `noteSceneActive()` are what correct it.
        watchCentral.setForeground(UIApplication.shared.applicationState != .background)

        // A retried bootstrap (the graph failed on the first attempt and was rebuilt from
        // `didBecomeActive`) is born into a process whose window is ALREADY on screen, and
        // `scenePhase` will not change again to say so. Carry the fact across.
        if Self.sceneHasBeenActive { applySceneActive() }
        // Likewise a restoration that reported before `shared` existed — see `noteStateRestored`.
        if Self.stateWasRestored { handleRestorationRelaunch(reason: "Core Bluetooth state restoration") }
    }

    /// A line a minute, for as long as the process is alive.
    ///
    /// Its VALUE IS ITS ABSENCE. Every timer in this app is a Swift or Dispatch timer, and a
    /// suspended process runs none of them — so a gap between two heartbeats is a direct reading
    /// of a window in which iOS had us suspended or dead. That window is the entire subject of the
    /// reliability work, and until now nothing in the log measured it: a log that simply stops and
    /// resumes an hour later is indistinguishable from a quiet hour.
    ///
    /// It carries the four facts that, together, name every failure this app has: what the link
    /// thinks, what the session thinks, whether we are resident, and how long since audio last
    /// arrived. "link ready, session authorized, residency held, audio 4h ago" is a completely
    /// different bug from "link disconnected, residency failed".
    private func startHeartbeat() {
        let receiver = self.receiver
        let residency = self.residency
        let clock = self.clock
        let telemetry = self.telemetry
        let deviceStatus = self.deviceStatus
        let phoneBatteryPercent = self.phoneBatteryPercent
        let foregroundState = self.foregroundState
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                guard self != nil, !Task.isCancelled else { return }
                FocusQuietTimeController.shared.refreshFromBridge()
                let audioAge = receiver.streamEvidence.value.lastAudioAtMs
                    .map { "\((clock.nowMs - $0) / 1000)s ago" } ?? "never"
                // The watch's OWN state, not just ours. Reading an overnight log without it, the
                // answer to "why was there no audio for two and a half hours" was unavailable:
                // "authorized, no audio" is equally a paused watch, a power-saving watch, a flat
                // battery and a watch that quietly stopped. They need different fixes.
                let watch = receiver.watchServiceState.value.map(Self.watchStateName) ?? "unknown"
                // The battery half. Every line carries what this process cost since the last one
                // (CPU seconds; Bluetooth notifications received; control messages written to
                // the watch) beside the two batteries themselves, so a day of lines is a
                // percent-per-hour reading for both devices against whatever each was doing.
                // Without these the log could say WHAT the app was doing, never what it cost.
                let backgrounded = await MainActor.run {
                    UIApplication.shared.applicationState == .background
                }
                let cost = telemetry.sample(
                    controlWrites: receiver.outboundControlCount.value, backgrounded: backgrounded,
                    pluggedIn: foregroundState.devicePower.isPluggedIn)
                let (phone, phonePercent) = await MainActor.run {
                    (HeartbeatTelemetry.phoneBattery(), HeartbeatTelemetry.phoneBatteryPercent())
                }
                phoneBatteryPercent.withLock { $0 = phonePercent }
                let watchBattery = receiver.watchBatteryPercent.value
                    .map { "\($0)%" } ?? "?"
                let inUse = receiver.watches.face.watch.value
                AppRuntimeLog.shared.flightRecorder?.recordHeartbeat(
                    "link=\(receiver.state.value) intent=\(receiver.captureIntent) "
                        + "watch=\(watch) residency=\(residency.state.value.rawValue) "
                        + "audio=\(audioAge) app=\(backgrounded ? "bg" : "fg") \(cost) "
                        + "phone=\(phone) watchbatt=\(watchBattery) "
                        + "board=\(inUse.hardware.revision ?? "?") wid=\(inUse.id)"
                )
                // An awake moment: the device status takes a reading if anything moved, or a
                // quarter hour has passed since the last one it wrote.
                await deviceStatus.poke()
            }
        }
    }

    /// `handleEventsForBackgroundURLSession` — routed from the app delegate.
    ///
    /// The system completion handler is stored on the transport and invoked when the session
    /// reports its events drained, NOT here: iOS kills an app that returns from this callback
    /// without ever calling it, and calling it immediately lets the system re-suspend us before
    /// the finished uploads have been delivered.
    func handleBackgroundUrlSessionEvents(
        identifier: String, completionHandler: @escaping @Sendable () -> Void
    ) {
        // The archive sync's own session: its finished batches and clips, re-attached so their
        // answers are applied. The handler is called when the session's events drain.
        if identifier == URLSessionArchiveUploader.sessionIdentifier {
            URLSessionArchiveUploader.shared.addBackgroundEventsCompletion {
                DispatchQueue.main.async(execute: completionHandler)
            }
            Task { [runtime] in await runtime.handleArchiveSyncEvents() }
            return
        }
        guard identifier == BackgroundUploadWiring.sessionIdentifier else {
            // Not our session — nothing here can drain it, so release the system immediately.
            completionHandler()
            return
        }
        backgroundUploader.addBackgroundEventsCompletion {
            // UIKit expects it on the main thread; the session delegate calls back on its own.
            DispatchQueue.main.async(execute: completionHandler)
        }
        Task { [lifecycle] in await lifecycle.handle(.backgroundUrlSessionEvents) }
    }

    /// Core Bluetooth restored this process's central: iOS relaunched us for the watch.
    ///
    /// Reported by the link from `willRestoreState`, on its own queue, at a moment `shared` may
    /// not exist yet — the central is created inside `init`, before `bootstrap` publishes the
    /// graph — so it is latched and `install()` checks the latch, exactly as `sceneHasBeenActive`
    /// is handled. The hop to the main actor is what makes the two orderings equivalent: either
    /// this lands first (latch set, `shared` nil, `install()` acts on the latch) or `install()`
    /// runs first (latch clear, then this lands and acts on `shared`). One call either way.
    nonisolated static func noteStateRestored() {
        Task { @MainActor in
            stateWasRestored = true
            shared?.handleRestorationRelaunch(reason: "Core Bluetooth state restoration")
        }
    }

    private static var stateWasRestored = false
    private var restorationHandled = false

    /// iOS started us without a user: receive-only, before anything starts.
    ///
    /// The flag is set SYNCHRONOUSLY here — see `ReceiverService.markLaunchedInBackground()`. The
    /// lifecycle event still runs, for the rest of the transition and for the handled-events
    /// ledger the tests assert on. Idempotent: the restoration callback and the application-state
    /// check in `PebbleAudioApp` can both fire for one launch, and the second is not news.
    func handleRestorationRelaunch(reason: String) {
        guard !restorationHandled else {
            // The second signal for the same launch. Not acted on, but recorded: it is the only
            // evidence in the flight recorder that this path fires at all when the other one
            // got there first (2026-09-16: the application-state check beat the restoration
            // callback's main-actor hop on every launch behind the lock screen).
            AppRuntimeLog.shared.record("launch cause: also \(reason)")
            return
        }
        restorationHandled = true
        // NOT the same claim as "iOS started us headless" — see `noteSceneActive()` and the
        // `launchedHeadless` comment in `PebbleAudioApp`. A scene that has already come up wins.
        guard !Self.sceneHasBeenActive else {
            AppRuntimeLog.shared.record("launch cause: \(reason) (visible)")
            receiver.clearLaunchedInBackground()
            return
        }
        AppRuntimeLog.shared.record("launch cause: \(reason)")
        receiver.markLaunchedInBackground()
        AppForegroundProbe.shared.set(false)
        // The link's give-up watchdog must not be armed for a wake nobody is watching (see
        // `CoreBluetoothAudioGattLink.isForeground`). `install()` seeds it from
        // `UIApplication.shared.applicationState`, and the flight recorder shows that reading is
        // `.active` even on a plainly headless 05:35 relaunch — so this is the only place in the
        // launch that knows better. A real foreground launch corrects it a moment later, from
        // `didBecomeActive` and from `noteSceneActive()`.
        watchCentral.setForeground(false)
        Task { [lifecycle] in await lifecycle.handle(.restorationRelaunch) }
    }

    /// A scene is ACTIVE. The one unambiguous statement in the whole launch that a person is
    /// looking at this app — and therefore the thing that decides foreground, rather than a launch
    /// option or `UIApplication.shared.applicationState`, both of which lie here (21 of the 22
    /// process starts in the 2026-09-08 flight recorder were labelled `(foreground)` and ALSO
    /// carried the Core Bluetooth restoration key, including plainly headless 30-minute wakes).
    /// "A window exists" is NOT that statement — see `SceneForegroundRule` for the launch behind
    /// the lock screen that taught the difference.
    ///
    /// Reached through `noteScenePhase(_:)` from `PebbleAudioApp`, on the root view's first
    /// appearance and on every phase change, whenever the phase is `.active`. Costs one actor hop
    /// when nothing is wrong — `setForeground` is a
    /// transition guard and returns immediately when the runtime is already foreground — so it
    /// adds no timer, no poll and no per-frame work. When something IS wrong it is the whole
    /// repair: without it, a launch mis-labelled headless leaves the pipeline taking its
    /// background early-return, which skips the regroup step every screen's live conversation
    /// comes from, and only backgrounding the app and returning could ever undo it.
    /// STATIC on purpose: `bootstrap` can fail and retry into a NEW composition (a background
    /// relaunch before first unlock), and that one has to be born knowing a window already exists
    /// rather than starting the same guess over — see `install()`.
    static func noteSceneActive() {
        // The launch banner could not say why this process exists (see `launchCause()`); this is
        // the moment it becomes knowable, so the answer is written once, next to the banner it
        // completes. Once per process — `noteSceneActive` also fires on every return to the
        // foreground, and "the app is visible" is not news the second time.
        if !sceneHasBeenActive {
            AppRuntimeLog.shared.record("launch cause: a window came on screen (foreground)")
        }
        sceneHasBeenActive = true
        shared?.applySceneActive()
    }

    /// The scene phase, from the app's root: `.active` promotes, `.background` demotes,
    /// `.inactive` says nothing. Called on the root view's first appearance and on every change.
    /// `SceneForegroundRule` holds the reasoning; the short version is that a window can exist
    /// with nobody looking at it (a launch on a locked phone), and only the scene phase says
    /// which it is — in both directions.
    static func noteScenePhase(_ phase: ScenePhase) {
        switch SceneForegroundRule.foreground(for: phase) {
        case true?: noteSceneActive()
        case false?: noteSceneBackground()
        case nil: break
        }
    }

    /// The scene went to (or was born in) the background. Idempotent with the
    /// `didEnterBackground` path in `AppLifecycleCoordinator` — `setForeground` is a transition
    /// guard on both objects — but that path only fires after the app has been ACTIVE, and a
    /// process launched behind the lock screen never is. Without this nothing could ever demote
    /// a runtime that `.task` had promoted on the strength of the window alone.
    static func noteSceneBackground() {
        if !sceneHasBeenActive, !sceneBackgroundNoted {
            sceneBackgroundNoted = true
            AppRuntimeLog.shared.record(
                "launch cause: a window exists but its scene is in the background (launched behind"
                    + " the lock screen?) — staying headless")
        }
        shared?.applySceneBackground()
    }

    private static var sceneBackgroundNoted = false

    private func applySceneActive() {
        AppForegroundProbe.shared.set(true)
        receiver.clearLaunchedInBackground()
        watchCentral.setForeground(true)
        Task { [runtime] in await runtime.setForeground(true) }
    }

    private func applySceneBackground() {
        AppForegroundProbe.shared.set(false)
        watchCentral.setForeground(false)
        Task { [runtime] in await runtime.setForeground(false) }
    }

    // MARK: - Background processing

    private func registerBackgroundTask() {
        guard !didRegisterBackgroundTask else { return }
        didRegisterBackgroundTask = true
        // `using: .main`, and NOT nil. With nil, BGTaskScheduler invokes the launch handler on
        // its own private serial queue ("com.apple.BGTaskScheduler (<identifier>)"), and the
        // `MainActor.assumeIsolated` below is a hard assertion: `dispatch_assert_queue` fails,
        // SIGTRAP, and the process dies before `run(backgroundTask:)` runs a single line. That
        // was EVERY BGTask launch since the SwiftUI composition root (25b0872): the crash reports
        // named the queue, and the flight recorder saw only the relaunch. A crash there is not a
        // missed maintenance window — it kills the receiver mid-stream (15:49 on 2026-09-09: ten
        // minutes of audio) and it is what "relaunched every ~30 minutes overnight" actually was.
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundTaskPolicy.processingTaskIdentifier,
            using: .main
        ) { task in
            MainActor.assumeIsolated { AppComposition.shared?.run(backgroundTask: task) }
        }
        if !registered {
            AppRuntimeLog.shared.record("BGTaskScheduler registration refused")
        }
        // The charger-gated twin. Registered separately because it asks iOS for a different KIND
        // of window: `requiresExternalPower` means "run this when the device is idle and plugged
        // in", which in practice is overnight and grants minutes rather than seconds.
        let chargingRegistered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundTaskPolicy.chargingTaskIdentifier,
            using: .main  // same trap as above
        ) { task in
            MainActor.assumeIsolated { AppComposition.shared?.run(chargingTask: task) }
        }
        if !chargingRegistered {
            AppRuntimeLog.shared.record("BGTaskScheduler charging registration refused")
        }
        scheduleBackgroundProcessing()
        scheduleChargingCatchUp()
    }

    private func run(backgroundTask task: BGTask) {
        // Logged on BOTH edges. A BGProcessing window is the only scheduled wake this app gets,
        // and iOS grants it on opaque heuristics that punish apps the user rarely opens — so "did
        // it ever run, and how often" is a question a support log has to answer, and until now
        // only the FAILURE to submit was recorded.
        AppRuntimeLog.shared.record("BGProcessing window opened")
        TelemetryEvents.pipelineWindow(.backgroundProcessing, open: true)
        // Re-arm first: a window that ends without a follow-up request is the last one iOS ever
        // gives us.
        scheduleBackgroundProcessing()
        // The link is not the processing task's business — but a link that went down while we
        // were suspended has no timer left to bring it back, because a suspended process runs no
        // timers at all. This window is awake, so it is the one scheduled chance to notice.
        // `connect()` is idempotent and returns immediately when a link is up or in progress.
        if receiver.captureIntent != .off {
            receiver.dialLink()
        }
        let lifecycle = self.lifecycle
        let work = Task {
            await lifecycle.handle(.backgroundProcessingStarted)
            AppRuntimeLog.shared.record("BGProcessing window finished")
            TelemetryEvents.pipelineWindow(.backgroundProcessing, open: false)
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            Task {
                AppRuntimeLog.shared.record("BGProcessing window expired")
                TelemetryEvents.pipelineWindow(.backgroundProcessing, open: false)
                // Expiration cancels OPTIONAL work only — never the receiver, never the intent.
                await lifecycle.handle(.backgroundProcessingExpired)
                work.cancel()
            }
        }
    }

    private func run(chargingTask task: BGTask) {
        AppRuntimeLog.shared.record("charging catch-up window opened")
        TelemetryEvents.pipelineWindow(.chargingCatchUp, open: true)
        // Re-arm first: a window that ends without a follow-up request is the last one iOS gives.
        scheduleChargingCatchUp()
        let lifecycle = self.lifecycle
        let work = Task {
            await lifecycle.handle(.chargingCatchUpStarted)
            AppRuntimeLog.shared.record("charging catch-up window finished")
            TelemetryEvents.pipelineWindow(.chargingCatchUp, open: false)
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            Task {
                AppRuntimeLog.shared.record("charging catch-up window expired")
                TelemetryEvents.pipelineWindow(.chargingCatchUp, open: false)
                await lifecycle.handle(.backgroundProcessingExpired)
                work.cancel()
            }
        }
    }

    /// Asks iOS for a charger window.
    ///
    /// `requiresExternalPower` is the whole point: it is how you tell the system "this is the
    /// expensive, deferrable work", and the system answers by running it when the device is idle
    /// and on power. Also re-submitted whenever the power state changes, because a request made
    /// while on battery is worth renewing the moment a cable appears.
    func scheduleChargingCatchUp() {
        let request = BGProcessingTaskRequest(
            identifier: BackgroundTaskPolicy.chargingTaskIdentifier
        )
        request.requiresExternalPower = true
        // Local transcription needs no network; a cloud mode's uploads are the background
        // URLSession's problem, not this window's. Demanding connectivity would only make iOS
        // schedule it less often.
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = Date(
            timeIntervalSinceNow: BackgroundTaskPolicy.earliestBeginInterval
        )
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Already-submitted is the common case (we re-submit on every power change), and it is
            // not worth a line every time.
            let nsError = error as NSError
            if nsError.code != BGTaskScheduler.Error.Code.tooManyPendingTaskRequests.rawValue {
                AppRuntimeLog.shared.record("charging catch-up submit failed: \(error)")
            }
        }
    }

    func scheduleBackgroundProcessing() {
        let request = BGProcessingTaskRequest(
            identifier: BackgroundTaskPolicy.processingTaskIdentifier
        )
        request.requiresNetworkConnectivity = BackgroundTaskPolicy.requiresNetworkConnectivity
        request.requiresExternalPower = BackgroundTaskPolicy.requiresExternalPower
        request.earliestBeginDate = Date(
            timeIntervalSinceNow: BackgroundTaskPolicy.earliestBeginInterval
        )
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Simulators and unentitled builds refuse this; it is not worth alarming anyone.
            AppRuntimeLog.shared.record("BGProcessing submit failed: \(error)")
        }
    }

    // MARK: - Receiver identity

    /// The watch's service state in words, for the heartbeat. Raw numbers in a log are a lookup
    /// the reader should not have to do at 3am.
    private static func watchStateName(_ raw: Int) -> String {
        guard raw >= 0, raw <= Int(UInt8.max), let state = ServiceState(rawValue: UInt8(raw)) else {
            return "raw(\(raw))"
        }
        return String(describing: state)
    }

    /// Why this process exists — which, at composition time, is not yet knowable.
    ///
    /// This used to read `UIApplication.shared.applicationState` and print "foreground" or
    /// "background". MEASURED and wrong: composition runs from `PebbleAudioApp.init`, before
    /// `didFinishLaunchingWithOptions` and long before any scene, and in the 2026-09-08 flight
    /// recorder ALL 22 process starts read `.active` — including the 05:35 / 06:07 / 06:37 /
    /// 07:07 half-hourly wakes that were plainly headless. So every line in the file said
    /// "(foreground)", and the one distinction the launch banner exists to draw — "the app kept
    /// running" versus "iOS killed it and brought it back four times" — was not drawn at all.
    ///
    /// A label that is right one time in five is worse than no label, because it is read as
    /// evidence. The banner therefore states what is true at that instant, and the two signals
    /// that ARE trustworthy write the answer underneath it a moment later, each exactly once:
    /// `handleRestorationRelaunch()` ("Core Bluetooth state restoration") and `noteSceneActive()`
    /// ("a window came on screen"). Reading a log means pairing the banner with the next
    /// `launch cause:` line; a start with neither is a wake nothing ever explained, which is
    /// itself the finding.
    private static func launchCause() -> String {
        "cause pending"
    }

    /// The name the watch shows in its consent prompt.
    private static var receiverName: String {
        MainActor.assumeIsolated { UIDevice.current.name }
    }

    /// 32 random bytes, once per install. LOAD-BEARING: the watch stores SHA-256 of this value,
    /// so it is created once and then only ever read — never regenerated while a binding exists.
    /// (`LegacyImporter` seeds it from the old app's defaults before we ever get here.)
    private static func receiverId(keychain: KeychainStore) -> [UInt8] {
        if let hex = keychain.string(for: .receiverId), let bytes = bytes(fromHex: hex),
            bytes.count == 32
        {
            return bytes
        }
        var fresh = [UInt8](repeating: 0, count: 32)
        for index in fresh.indices { fresh[index] = UInt8.random(in: 0...255) }
        _ = keychain.set(fresh.map { String(format: "%02x", $0) }.joined(), for: .receiverId)
        return fresh
    }

    private static func bytes(fromHex hex: String) -> [UInt8]? {
        let characters = Array(hex.lowercased())
        guard characters.count % 2 == 0 else { return nil }
        var result: [UInt8] = []
        result.reserveCapacity(characters.count / 2)
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let byte = UInt8(String(characters[index...index + 1]), radix: 16) else {
                return nil
            }
            result.append(byte)
        }
        return result
    }
}

// MARK: - Cloud health wording

/// `cloudOutcomeSink`, with the failure re-worded before it can reach a screen.
///
/// `CloudHealth.message` is rendered verbatim on the Transcription & AI row, but the router
/// fills it with `transcriptionErrorMessage(error)` — developer prose with up to 240 bytes of
/// the provider's own response body spliced in, which for a 4xx is the request URL. That is the
/// text B20 exists to keep off screens. `TranscriptionFailureKind` already knows how to read
/// exactly this prose, and the app already owns a sentence per kind, so the classification
/// happens here, at the boundary where the kit's log line becomes the user's row.
func classifiedCloudOutcomeSink(
    _ monitor: CloudHealthMonitor?
) -> @Sendable (CloudConnectivityResult) -> Void {
    let sink = cloudOutcomeSink(monitor)
    return { result in
        switch result {
        case .failed(let message):
            sink(.failed(message: TranscriptionFailureKind.classify(message).reason))
        case .ok, .notConfigured:
            sink(result)
        }
    }
}

// MARK: - Platform seams

/// Real device free space for the retention policy.
struct VolumeFreeSpace: FreeSpaceProvider {
    func freeBytes() -> Int64 {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard
            let values = try? url.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
            let capacity = values.volumeAvailableCapacityForImportantUsage
        else { return .max }
        return Int64(capacity)
    }
}

/// Whether startup recovery is still running, readable from any thread.
///
/// `StartupSequencer` reports each step through its `onStep` closure, and until now nothing
/// supplied one. The distinction it carries is the difference between two identical-looking
/// screens: a library that is empty because nothing was ever recorded, and a library that is
/// empty because the store is still being recovered (or, on the first launch after the upgrade,
/// still being imported from the old app — tens of seconds of it).
///
/// It starts in the recovering state on purpose: the graph is built before `recoverIfNeeded()`
/// runs, and the honest answer in that window is "not read yet", not "nothing here".
final class StartupActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    var isRecovering: Bool { lock.withLock { !finished } }

    /// `.refreshDiagnostics` ends foreground recovery, and is the only step it emits on the
    /// already-recovered path — so it is the one that means "the durable work is done".
    func record(_ step: StartupStep) {
        guard step == .refreshDiagnostics else { return }
        lock.withLock { finished = true }
    }
}

/// The open segment id, published where the synchronous seams can read it without awaiting the
/// store actor. Refreshed by the Today source's poll (the same tick that rebuilds the snapshot).
final class OpenSegmentTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var current: String?

    var value: String? { lock.withLock { current } }

    func set(_ segmentId: String?) { lock.withLock { current = segmentId } }
}

/// The local model's residency hooks. `SpeechAnalyzer` sessions are created per transcription
/// and torn down with them, so there is no long-lived model handle to drop — the honest
/// implementation is a no-op rather than a fake that pretends to free memory.
struct LocalModelLifecycle: LocalTranscriptionLifecycle {
    func releaseModel(reason: String) async {}
    func releaseModelIfIdle(nowMs: Int64, idleTimeoutMs: Int64) async {}
}

/// A small in-memory ring of runtime log lines, surfaced by Settings → Diagnostics →
/// Detailed Logs. Counters and state transitions only — never audio or transcript text.
final class AppRuntimeLog: @unchecked Sendable {
    static let shared = AppRuntimeLog()
    static let runtimeLog = RuntimeLog { shared.record($0) }
    /// The same ring, for the receiver stack (which cannot see `RuntimeLog` — it sits below
    /// CompanionRuntime in the module graph).
    static let receiverLog = ReceiverLog { shared.record($0) }

    private static let capacity = 400
    private let lock = NSLock()
    private var lines: [String] = []
    private var subscribers: [UUID: AsyncStream<Int>.Continuation] = [:]
    private var generation = 0

    /// The durable half. The in-memory ring above stays because the Detailed Logs screen wants a
    /// cheap live tail, but it dies with the process — and every failure worth diagnosing here
    /// ends with the process gone. `recorder` is what a person can actually send us afterwards.
    ///
    /// Attached by the composition root once it knows the container path, so a log line emitted
    /// before that still lands in the ring rather than being dropped.
    private var recorder: FlightRecorder?

    func attach(recorder: FlightRecorder) {
        lock.withLock { self.recorder = recorder }
    }

    var flightRecorder: FlightRecorder? { lock.withLock { recorder } }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    func record(_ message: String) {
        let line = "\(Self.stamp.string(from: Date()))  \(message)"
        lock.lock()
        lines.append(line)
        if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
        generation += 1
        let now = generation
        let continuations = Array(subscribers.values)
        let recorder = self.recorder
        lock.unlock()
        recorder?.record(message)
        for continuation in continuations { continuation.yield(now) }
        #if DEBUG
            print("[companion] \(line)")
        #endif
    }

    /// Newest first, for the log sheet.
    ///
    /// Prefers the durable file so the screen shows the history that spans launches — the ring
    /// only ever held this process, which is the wrong window for "it stopped overnight".
    var recent: [String] {
        if let recorder = flightRecorder {
            let durable = recorder.recentLines()
            if !durable.isEmpty { return durable }
        }
        return lock.withLock { lines.reversed() }
    }

    /// One element per write, conflated to the newest.
    ///
    /// Detailed Logs used to read `recent` from a computed property on an `@Observable` class —
    /// which registers no dependency on anything, so the screen froze on whatever the ring held
    /// at push time. During a live reproduction, which is the only time this screen matters, it
    /// silently showed history while the rows above it updated around it.
    func generations() -> AsyncStream<Int> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            subscribers[id] = continuation
            let snapshot = generation
            lock.unlock()
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.subscribers.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }
}

/// The per-heartbeat cost counters. Cheap on the hot path (one lock, one increment per
/// notification) and read once a minute.
final class HeartbeatTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private var notifications = 0
    private var lastNotifications = 0
    private var lastCpuSeconds: Double = HeartbeatTelemetry.cpuSeconds()
    private var lastControlWrites = 0

    /// Called on the Core Bluetooth delegate queue for every inbound notification.
    func noteInboundNotification() {
        lock.withLock { notifications += 1 }
    }

    /// The CPU watchdog's line in the sand: CPU-seconds per minute this process may spend while
    /// it is in the background before the heartbeat calls it out.
    ///
    /// Six seconds a minute is a tenth of one core. A backgrounded app that only receives audio
    /// over Bluetooth and writes it to disk measures well under one; the loop this watchdog was
    /// written after measured sixty-three. The number is deliberately loose -- it must never fire
    /// on a busy but honest minute (a segment closing, a snapshot being written) -- because a
    /// watchdog that cries wolf is a watchdog nobody reads.
    static let backgroundCpuBudgetSecondsPerMinute = 6.0

    /// Set while the last judged minute exceeded the budget, for the Diagnostics screen.
    private(set) var budgetExceededAt: Date?
    private(set) var lastBackgroundCpuSeconds: Double = 0
    /// The app came on screen since the last heartbeat. A minute that was partly in the
    /// foreground is not a background minute, whatever the state reads at the moment of the
    /// sample: on 2026-10-29 eleven seconds on screen made a 6.01 s minute "background", and the
    /// row then told the person who had just opened the app that something was looping.
    /// Starts true: a process's first minute is launch work (store recovery, catch-up), 12.9 s
    /// on 2026-10-29, which `phone-cost-report.sh` flags as "launch" rather than judging.
    private var sawForeground = true

    /// Called when the app becomes active.
    func noteForeground() {
        lock.withLock { sawForeground = true }
    }

    /// Whether a minute is judged against the budget at all: wholly in the background and on
    /// battery. Charger minutes are left alone, as `phone-cost-report.sh` leaves them, because
    /// that is where the app is meant to spend (voice recognition runs only there).
    static func judges(backgroundedWholeMinute: Bool, pluggedIn: Bool) -> Bool {
        backgroundedWholeMinute && !pluggedIn
    }

    /// One heartbeat's worth of deltas, formatted for the log line, and the baseline advanced.
    ///
    /// A judged minute's CPU delta is held against `backgroundCpuBudgetSecondsPerMinute` and the
    /// line says so in capitals, because "cpu=+63.5s" in a log nobody grepped for it is how a
    /// full core went unnoticed for weeks. The same verdict is kept for the Diagnostics screen,
    /// so the phone can report the problem without a Mac attached. A minute that is not judged
    /// keeps the last verdict: opening the app to read it must not clear it.
    func sample(controlWrites: Int, backgrounded: Bool, pluggedIn: Bool) -> String {
        let cpu = Self.cpuSeconds()
        return lock.withLock {
            let notificationDelta = notifications - lastNotifications
            lastNotifications = notifications
            let cpuDelta = max(0, cpu - lastCpuSeconds)
            lastCpuSeconds = cpu
            let controlDelta = max(0, controlWrites - lastControlWrites)
            lastControlWrites = controlWrites
            var line = String(
                format: "cpu=+%.2fs notif=+%d ctl=+%d", cpuDelta, notificationDelta, controlDelta)
            let wholeMinute = backgrounded && !sawForeground
            sawForeground = !backgrounded
            if Self.judges(backgroundedWholeMinute: wholeMinute, pluggedIn: pluggedIn) {
                lastBackgroundCpuSeconds = cpuDelta
                if cpuDelta > Self.backgroundCpuBudgetSecondsPerMinute {
                    budgetExceededAt = Date()
                    line += String(
                        format: " CPU BUDGET EXCEEDED (background, %.0fs/min > %.0fs/min)",
                        cpuDelta, Self.backgroundCpuBudgetSecondsPerMinute)
                } else {
                    budgetExceededAt = nil
                }
            }
            return line
        }
    }

    /// The Diagnostics row, or nil when the last judged minute was within budget. It names the
    /// minute, because the verdict outlives it.
    var alert: DiagnosticNotice? {
        lock.withLock {
            guard let at = budgetExceededAt else { return nil }
            return DiagnosticNotice(
                value: Copy.Settings.Diagnostics.powerAlertValue(
                    seconds: lastBackgroundCpuSeconds, at: TimeFmt.time(at)),
                detail: Copy.Settings.Diagnostics.powerAlertDetail(
                    budget: Self.backgroundCpuBudgetSecondsPerMinute))
        }
    }

    /// User + system CPU time this process has consumed, in seconds.
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// "87%/unplugged", "62%/charging", or "?" when monitoring is off. `DevicePowerMonitor`
    /// enables battery monitoring at launch, so the level is normally available.
    @MainActor
    static func phoneBattery() -> String {
        let device = UIDevice.current
        let level = device.batteryLevel
        guard level >= 0 else { return "?" }
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        return "\(Int((level * 100).rounded()))%/\(state)"
    }

    /// The level alone, nil when monitoring is off, for the archive's device status.
    @MainActor
    static func phoneBatteryPercent() -> Int? {
        let level = UIDevice.current.batteryLevel
        return level >= 0 ? Int((level * 100).rounded()) : nil
    }
}
