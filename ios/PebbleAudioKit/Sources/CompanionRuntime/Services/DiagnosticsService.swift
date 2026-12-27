import Foundation
import os
import Receiver
import SegmentStore
import Transcription

/// The diagnostics snapshot. **A published struct, never a reload key** — this is the B17 fix.
///
/// The KMP runtime made the UI re-read the filesystem whenever a counter in here changed (and
/// bumped a counter on a 500 ms tick), which recomposed the entire tree. Here the UI observes the
/// database for content and this struct for status; nothing in the UI ever re-reads disk.
public struct RuntimeDiagnostics: Equatable, Sendable {
    public var segmentCount: Int
    /// The recordings being made right now, one for each watch that is streaming.
    public var openSegmentIds: Set<String>
    public var queuedTranscriptionTasks: Int
    public var failedTranscriptionTasks: Int
    /// Conversations that are fully transcribed but still have no AI title/summary/tags. The
    /// counterpart of `queuedTranscriptionTasks` for the enrichment pass: without it, a
    /// freshly migrated library annotates itself invisibly and the rows just look untitled.
    public var conversationsAwaitingEnrichment: Int
    /// True while an enrichment pass is actually running right now.
    public var enrichmentRunning: Bool
    public var lowStorage: Bool
    public var pauseRequested: Bool
    public var freeStorageHintKb: UInt32
    /// True while the app is backgrounded: audio is still received, but local transcription and
    /// AI are deferred until it returns to the foreground. Surfaced (not hidden) so status stays
    /// honest — the KMP flag was computed and never shown.
    public var transcriptionDeferredInBackground: Bool
    /// The last write the segment store could not complete (a full disk, typically), until a
    /// write succeeds again. Nil is the calm case. The connection that hit it was failed and
    /// nothing from it was acknowledged; this is how the Diagnostics screen gets to say so.
    public var storageWriteFailure: StoreWriteFailure?
    /// What the iCloud Drive cold tier holds and is doing. Nil when the runtime has none.
    public var coldStorage: ColdAudioTier.Summary?
    public var lastRefreshedAtMs: Int64

    public init(
        segmentCount: Int = 0,
        openSegmentIds: Set<String> = [],
        queuedTranscriptionTasks: Int = 0,
        failedTranscriptionTasks: Int = 0,
        conversationsAwaitingEnrichment: Int = 0,
        enrichmentRunning: Bool = false,
        lowStorage: Bool = false,
        pauseRequested: Bool = false,
        freeStorageHintKb: UInt32 = 0,
        transcriptionDeferredInBackground: Bool = false,
        storageWriteFailure: StoreWriteFailure? = nil,
        coldStorage: ColdAudioTier.Summary? = nil,
        lastRefreshedAtMs: Int64 = 0
    ) {
        self.segmentCount = segmentCount
        self.openSegmentIds = openSegmentIds
        self.queuedTranscriptionTasks = queuedTranscriptionTasks
        self.failedTranscriptionTasks = failedTranscriptionTasks
        self.conversationsAwaitingEnrichment = conversationsAwaitingEnrichment
        self.enrichmentRunning = enrichmentRunning
        self.lowStorage = lowStorage
        self.pauseRequested = pauseRequested
        self.freeStorageHintKb = freeStorageHintKb
        self.transcriptionDeferredInBackground = transcriptionDeferredInBackground
        self.storageWriteFailure = storageWriteFailure
        self.coldStorage = coldStorage
        self.lastRefreshedAtMs = lastRefreshedAtMs
    }
}

/// Support-report payload for the Diagnostics screen. Content is never included (the KMP
/// `diagnosticsIncludeContent` flag was hardcoded false and is not resurrected here).
public struct SupportReport: Equatable, Sendable {
    public var generatedAtMs: Int64
    public var receiverState: String
    public var captureIntent: String
    public var diagnostics: RuntimeDiagnostics

    public init(
        generatedAtMs: Int64, receiverState: String, captureIntent: String,
        diagnostics: RuntimeDiagnostics
    ) {
        self.generatedAtMs = generatedAtMs
        self.receiverState = receiverState
        self.captureIntent = captureIntent
        self.diagnostics = diagnostics
    }
}

/// Recomputes and publishes `RuntimeDiagnostics`.
public final class DiagnosticsService: Sendable {
    private let store: SegmentStore
    private let retention: RetentionManager
    private let taskCounts: @Sendable () async -> [TaskState: Int]
    private let isForeground: @Sendable () -> Bool
    private let clock: RuntimeClock
    /// Conversations still owed an AI pass, and whether one is running. Injected so this
    /// service keeps its "no database" shape (the App wires it to `ConversationQueries`).
    private let enrichment: @Sendable () async -> (waiting: Int, running: Bool)
    /// The cold tier's summary, when the runtime has one.
    private let coldStorage: @Sendable () async -> ColdAudioTier.Summary?

    /// Observable published value (`.value` for a sync read, `.stream()` to follow changes).
    ///
    /// PUBLISHED ONLY WHEN THE CONTENT CHANGES. The struct carries `lastRefreshedAtMs`, so the
    /// synthesized equality said every refresh was a change and `StateSubject` emitted on every
    /// one -- which turned any observer that refreshes in response to an emission into an
    /// infinite loop. That is exactly what the Diagnostics screen's data source did (it built
    /// its support report through `CompanionRuntime.supportReport()`, which refreshes), and the
    /// loop ran at a full CPU core for as long as the process was awake: invisible while iOS
    /// suspended a backgrounded app, and a 30%-an-hour battery drain once residency kept the
    /// app running. Gating the publish on content starves any such cycle -- the second turn
    /// publishes nothing -- and it is cheaper for every honest observer as well.
    public let snapshot = StateSubject<RuntimeDiagnostics>(RuntimeDiagnostics())

    /// Refreshes performed and snapshots actually published, for the tests that pin the gate.
    /// Behind a lock: `refresh()` runs on whichever task called it, and this class is `Sendable`.
    public var refreshCount: Int { counters.withLock { $0.refreshes } }
    public var publishCount: Int { counters.withLock { $0.publishes } }
    private struct Counters { var refreshes = 0; var publishes = 0 }
    private let counters = OSAllocatedUnfairLock(initialState: Counters())

    public init(
        store: SegmentStore,
        retention: RetentionManager,
        taskCounts: @escaping @Sendable () async -> [TaskState: Int],
        isForeground: @escaping @Sendable () -> Bool,
        clock: RuntimeClock,
        enrichment: @escaping @Sendable () async -> (waiting: Int, running: Bool) = {
            (0, false)
        },
        coldStorage: @escaping @Sendable () async -> ColdAudioTier.Summary? = { nil }
    ) {
        self.store = store
        self.retention = retention
        self.taskCounts = taskCounts
        self.isForeground = isForeground
        self.clock = clock
        self.enrichment = enrichment
        self.coldStorage = coldStorage
    }

    @discardableResult
    public func refresh() async -> RuntimeDiagnostics {
        let segments = await store.listSegments()
        let openIds = await store.openSegmentIds
        let writeFailure = await store.lastWriteFailure
        let counts = await taskCounts()
        let ai = await enrichment()
        let cold = await coldStorage()
        let value = RuntimeDiagnostics(
            segmentCount: segments.count,
            openSegmentIds: openIds,
            queuedTranscriptionTasks: [.pending, .running, .uploading]
                .reduce(0) { $0 + (counts[$1] ?? 0) },
            failedTranscriptionTasks: counts[.failed] ?? 0,
            conversationsAwaitingEnrichment: ai.waiting,
            enrichmentRunning: ai.running,
            lowStorage: retention.lowStorage,
            pauseRequested: retention.pauseRequested,
            freeStorageHintKb: retention.freeStorageHintKb(),
            transcriptionDeferredInBackground: !isForeground(),
            storageWriteFailure: writeFailure,
            coldStorage: cold,
            lastRefreshedAtMs: clock.nowMs
        )
        counters.withLock { $0.refreshes += 1 }
        guard value.contentDiffers(from: snapshot.value) else { return snapshot.value }
        counters.withLock { $0.publishes += 1 }
        snapshot.value = value
        return value
    }
}

extension RuntimeDiagnostics {
    /// Whether anything a reader could act on changed. The refresh timestamp is bookkeeping,
    /// and the free-space hint moves by a few kilobytes every time audio is written, so both are
    /// compared coarsely: the hint counts as changed once it has moved by a megabyte.
    public func contentDiffers(from other: RuntimeDiagnostics) -> Bool {
        var lhs = self
        var rhs = other
        lhs.lastRefreshedAtMs = 0
        rhs.lastRefreshedAtMs = 0
        lhs.freeStorageHintKb /= 1024
        rhs.freeStorageHintKb /= 1024
        return lhs != rhs
    }
}
