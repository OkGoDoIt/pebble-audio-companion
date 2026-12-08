@testable import CompanionRuntime
import Foundation
import SegmentStore
import Testing
import Transcription

// The background-upload path, wired the way the app wires it (`BackgroundUploadWiring`), driven
// through the real runtime lifecycle.
//
// The gating suite is the important one: it is the only thing standing between a user who chose
// on-device transcription and their audio being uploaded to a cloud provider while they are not
// looking. It asserts the negative case per mode, not just the happy path.

@Suite struct BackgroundUploadWiringTests {

    /// A closed segment with a Pending queue task — the exact shape the hand-off looks for.
    private func pendingSegment(_ fixture: RuntimeFixture, streamId: UInt32 = 0x5EED_0001)
        async throws -> String
    {
        let segmentId = try await Fixture.writeSegment(into: fixture.store, streamId: streamId)
        try fixture.queue.enqueue(segmentId)
        return segmentId
    }

    // MARK: - Cloud-primary gating

    @Test(arguments: [TranscriptionMode.remoteOnly, .remoteFirst])
    func cloudPrimaryModesHandPendingSegmentsToTheUploader(mode: TranscriptionMode) async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(captureIntent: .active, transcriptionMode: mode),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)

        await fixture.runtime.setForeground(false)

        #expect(
            fixture.uploads.uploadedSegmentIds == [segmentId],
            "\(mode) is cloud-primary: backgrounding must hand pending audio to the uploader"
        )
        #expect(try fixture.queue.load(segmentId)?.state == .uploading)
    }

    /// A segment that closes while the app is backgrounded on battery. The background pass's
    /// hand-off used to send only segments that already had a task, and tasks were made only by
    /// the full pass, so until 12-02 such a segment waited for the next foreground visit or
    /// charger pass before anything happened (up to six hours on 11-28/29).
    @Test func aSegmentThatClosesInTheBackgroundIsHandedOverWithoutAForegroundVisit() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(captureIntent: .active, transcriptionMode: .remoteFirst),
            withBackgroundUploads: true
        )
        await fixture.runtime.setForeground(false)
        #expect(fixture.uploads.enqueued.isEmpty)

        let closed = try await Fixture.writeSegment(into: fixture.store, streamId: 0x5EED_0002)
        // What the deferring background pass calls every minute.
        await fixture.transcription.submitPendingToUploader()

        #expect(fixture.uploads.uploadedSegmentIds == [closed])
        #expect(try fixture.queue.load(closed)?.state == .uploading)

        // Nothing new: the next minute asks again and hands over nothing twice.
        await fixture.transcription.submitPendingToUploader()
        #expect(fixture.uploads.uploadedSegmentIds == [closed])
    }

    @Test(arguments: [CloudProvider.soniox, .openAi])
    func storedCloudUploadUsesTheOriginalFramesAndSkipsAnOpenSegment(
        selected: CloudProvider
    ) async throws {
        let fixture = try RuntimeFixture()
        let id = try await Fixture.writeSegment(into: fixture.store, streamId: 7, close: false)
        let transport = StoredAudioTestTransport()
        let openAi = OpenAiTranscriptionProvider(
            transport: transport, apiKey: { "synthetic-key" }, cloudConsent: { true })
        let soniox = SonioxTranscriptionProvider(
            transport: transport, apiKey: { "synthetic-key" }, cloudConsent: { true })
        let cloud = SelectableCloudTranscriptionProvider(
            selected: { selected }, openAi: openAi, soniox: soniox)
        let send = BackgroundUploadWiring.storedCloudAttempt(
            cloud: cloud, files: SegmentFileReader(root: fixture.store.rootURL), transport: transport)
        #expect(try await send(id) == nil)

        try await fixture.store.closeSegment(reason: .interrupted)
        let result = try await send(id)
        #expect(result?.text == "Recorded on the watch.")
        let requests = await transport.requests
        let request = try #require(requests.first)
        #expect(requests.filter(\.carriesAudio).count == 1)
        #expect(request.carriesAudio)
        if selected == .soniox {
            #expect(requests.filter { $0.method == "DELETE" }.count == 2)
            #expect(result?.words.first?.startMs == 120)
        }
        let body = try #require(request.body)
        #expect(body.range(of: Data("OggS".utf8)) != nil)
        #expect(body.range(of: Data("Speex   ".utf8)) != nil)
    }

    @Test func startupReconciliationCatchesMissedClosuresAndTheNextCloseNeedsNoSweep() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(captureIntent: .active, transcriptionMode: .remoteFirst),
            withBackgroundUploads: true)
        let missed = try await Fixture.writeSegment(into: fixture.store, streamId: 42)
        _ = await fixture.store.takeNewlyClosedSegments()
        #expect(try await fixture.transcription.enqueueNewlyClosedSegments() == 1)
        #expect(try fixture.queue.load(missed)?.state == .pending)

        let new = try await Fixture.writeSegment(into: fixture.store, streamId: 43)
        #expect(try await fixture.transcription.enqueueNewlyClosedSegments() == 1)
        #expect(try fixture.queue.load(new)?.state == .pending)
        #expect(try await fixture.transcription.enqueueNewlyClosedSegments() == 0)

        let missedWhileRunning = try await Fixture.writeSegment(into: fixture.store, streamId: 44)
        _ = await fixture.store.takeNewlyClosedSegments()
        #expect(try await fixture.transcription.enqueueNewlyClosedSegments() == 0)
        await fixture.clock.advance(by: 15 * 60_000)
        #expect(try await fixture.transcription.enqueueNewlyClosedSegments() == 1)
        #expect(try fixture.queue.load(missedWhileRunning)?.state == .pending)
    }

    @Test func cachedAudioBytesFollowCloseCloudEvictionAndDeletion() async throws {
        let fixture = try RuntimeFixture()
        #expect(await fixture.store.closedAudioBytesOnPhone() == 0)
        let id = try await Fixture.writeSegment(into: fixture.store, streamId: 42, close: false)
        #expect(await fixture.store.closedAudioBytesOnPhone() == 0)
        try await fixture.store.closeSegment(reason: .interrupted)
        let bytes = try #require(await fixture.store.readMeta(id)?.logBytes)
        #expect(bytes > 0)
        #expect(await fixture.store.closedAudioBytesOnPhone() == bytes)

        try await fixture.store.setColdStorage(
            id, ColdStorageMeta(movedAtMs: 1, bytes: bytes, state: ColdStorageMeta.stateEvicted))
        #expect(await fixture.store.closedAudioBytesOnPhone() == 0)
        try await fixture.store.setColdStorage(id, nil)
        #expect(await fixture.store.closedAudioBytesOnPhone() == bytes)
        try await fixture.store.deleteSegment(id)
        #expect(await fixture.store.closedAudioBytesOnPhone() == 0)
    }

    /// The segment still being recorded is never queued, and on-device modes queue nothing from
    /// the background hand-off at all.
    @Test(arguments: [TranscriptionMode.remoteFirst, .localFirst])
    func theOpenSegmentAndOnDeviceModesAreNotQueuedFromTheBackground(
        mode: TranscriptionMode
    ) async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(captureIntent: .active, transcriptionMode: mode),
            withBackgroundUploads: true
        )
        await fixture.runtime.setForeground(false)
        let closed = try await Fixture.writeSegment(into: fixture.store, streamId: 0x5EED_0003)
        let open = try await Fixture.writeSegment(
            into: fixture.store, streamId: 0x5EED_0004, close: false)
        await fixture.transcription.submitPendingToUploader()

        #expect(try fixture.queue.load(open) == nil)
        if mode == .localFirst {
            #expect(try fixture.queue.load(closed) == nil)
            #expect(fixture.uploads.enqueued.isEmpty)
        } else {
            #expect(fixture.uploads.uploadedSegmentIds == [closed])
        }
    }

    @Test(arguments: [TranscriptionMode.localOnly, .localFirst])
    func localPrimaryModesNeverUploadAudioInTheBackground(mode: TranscriptionMode) async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(captureIntent: .active, transcriptionMode: mode),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)

        await fixture.runtime.setForeground(false)
        // The BGProcessing maintenance window offers the same hand-off — it must refuse too.
        await fixture.runtime.runBackgroundMaintenance()

        #expect(
            fixture.uploads.enqueued.isEmpty,
            "\(mode) keeps transcription on device: no audio may be uploaded from the background"
        )
        #expect(try fixture.queue.load(segmentId)?.state == .pending)
    }

    @Test func aModeChangeToLocalStopsFurtherUploadsImmediately() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteFirst
            ),
            withBackgroundUploads: true
        )
        _ = try await pendingSegment(fixture)
        await fixture.runtime.setForeground(false)
        #expect(fixture.uploads.enqueued.count == 1)

        // A second segment arrives after the user switches to on-device transcription.
        fixture.settings.apply { $0.transcriptionMode = .localOnly }
        _ = try await pendingSegment(fixture, streamId: 0x5EED_0002)
        await fixture.runtime.runBackgroundMaintenance()

        #expect(fixture.uploads.enqueued.count == 1, "the gate is re-read on every hand-off")
    }

    /// The first half of this has never changed: nothing is uploaded when the audio cannot be
    /// assembled, because an empty file is a paid-for request that produces a fabricated
    /// transcript.
    ///
    /// The second half did. It used to assert the task stayed `Pending`, which is what "skipped"
    /// meant — and Pending meant the very next background pass picked the same segment up, re-read
    /// the spool, re-ran the decode and dropped it again. Forever, invisibly, on a phone that is
    /// meant to be asleep. It now settles as a retryable `Failed` with a message the taxonomy
    /// reads as `.audioUnreadable`: out of the background pass's Pending list (the loop stops),
    /// still eligible for the foreground processor's ladder (a sidecar that was merely unreadable
    /// before first unlock still recovers), and visible in Diagnostics either way.
    @Test func segmentsWithoutReadableAudioAreFailedRatherThanUploadedEmpty() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteOnly
            ),
            withBackgroundUploads: true,
            segmentAudio: { _, _ in nil }
        )
        let segmentId = try await pendingSegment(fixture)

        await fixture.runtime.setForeground(false)

        #expect(fixture.uploads.enqueued.isEmpty)
        let task = try fixture.queue.load(segmentId)
        #expect(task?.state == .failed)
        #expect(task?.retryable == true)
        #expect(TranscriptionFailureKind.classify(task?.lastError) == .audioUnreadable)
    }

    // MARK: - Hand-off, completion and observability

    @Test func aFinishedUploadSavesTheTranscriptAsRemoteOnlyAndClearsTheQueue() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteFirst
            ),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)
        await fixture.transcription.startUploader()
        await fixture.runtime.setForeground(false)

        fixture.uploads.deliver(
            CloudUploadOutcome(jobId: segmentId, httpStatus: 200, responseBody: "from the cloud")
        )
        #expect(
            await waitUntil { (try? fixture.queue.load(segmentId))??.state == .complete },
            "the delivered outcome must complete the task"
        )

        let transcript = fixture.transcriptStore.load(segmentId)
        #expect(transcript?.text == "from the cloud")
        // Provenance is honest: a background upload is always the remote path, whatever the
        // configured mode was.
        #expect(transcript?.modeUsed == .remoteOnly)
        // The segment's own metadata is mirrored, so the next pass does not requeue it.
        #expect(await fixture.store.readMeta(segmentId)?.transcriptionState == .complete)
        await fixture.transcription.stopUploader()
    }

    @Test func uploadingWorkIsCountedByDiagnosticsRatherThanLookingStalled() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteOnly
            ),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)

        await fixture.runtime.setForeground(false)
        let diagnostics = await fixture.diagnostics.refresh()

        #expect(try fixture.queue.load(segmentId)?.state == .uploading)
        #expect(
            diagnostics.queuedTranscriptionTasks == 1,
            "an in-flight upload is still queued work — the Diagnostics row must not read 0"
        )
        #expect(diagnostics.failedTranscriptionTasks == 0)
    }

    @Test func aFailedUploadSurfacesInTheDiagnosticsLogAndStaysRetryable() async throws {
        let log = LogRecorder()
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteOnly
            ),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)
        // Drive the hooks directly with the app's log so the failure path is observable.
        let hooks = BackgroundUploadWiring.queueHooks(
            queue: fixture.queue,
            transcripts: fixture.transcriptStore,
            store: fixture.store,
            log: RuntimeLog { log.record($0) }
        )
        await hooks.markUploading(segmentId)
        await hooks.markFailed(segmentId, "connection lost", true)

        #expect(try fixture.queue.load(segmentId)?.state == .failed)
        #expect(try fixture.queue.load(segmentId)?.retryable == true)
        #expect(
            log.lines.contains { $0.contains(segmentId) && $0.contains("connection lost") },
            "a background failure the user cannot see anywhere else must reach the log; got \(log.lines)"
        )
    }

    // MARK: - Relaunch reconciliation

    @Test func relaunchReconcilesAbandonedUploadsBackToPending() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteOnly
            ),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)
        // A previous process handed it to the transport and died; the transport does not have it.
        try fixture.queue.markUploading(segmentId)
        try await fixture.store.updateTranscriptionState(segmentId, .uploading)

        await fixture.transcription.startUploader()

        #expect(
            await waitUntil { (try? fixture.queue.load(segmentId))??.state == .pending },
            "an upload the transport forgot must go back to Pending, not sit Uploading forever"
        )
        #expect(await fixture.store.readMeta(segmentId)?.transcriptionState == .pending)
        #expect(fixture.uploads.reconcileCount >= 1)
        await fixture.transcription.stopUploader()
    }

    @Test func stillInFlightUploadsSurviveRelaunchUntouched() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteOnly
            ),
            withBackgroundUploads: true
        )
        let segmentId = try await pendingSegment(fixture)
        try fixture.queue.markUploading(segmentId)
        // The OS kept uploading while we were dead.
        await fixture.uploads.enqueue(
            CloudUploadRequest(jobId: segmentId, url: "https://fake.invalid", bodyFilePath: "/x")
        )

        await fixture.runtime.handleBackgroundUploadEvents()
        await TestClock.settle()

        #expect(try fixture.queue.load(segmentId)?.state == .uploading)
        #expect(fixture.uploads.reconcileCount >= 1)
    }

    @Test func backgroundUrlSessionEventsReconnectTheUploader() async throws {
        let fixture = try RuntimeFixture(
            settings: RuntimeSettingsSnapshot(
                captureIntent: .active, transcriptionMode: .remoteOnly
            ),
            withBackgroundUploads: true
        )
        let coordinator = AppLifecycleCoordinator(runtime: fixture.runtime)

        await coordinator.handle(.backgroundUrlSessionEvents)

        #expect(fixture.uploads.reconcileCount >= 1)
    }

    // MARK: - Session identity (plan 4.8)

    @Test func theBackgroundSessionIdentifierIsNotTheOldKmpApps() {
        // A migrated install inherits the old container; sharing the identifier would adopt the
        // dead app's queued upload tasks.
        #expect(
            BackgroundUploadWiring.sessionIdentifier
                != "dev.audiocompanion.app.transcription-upload"
        )
        // The app and the transport must agree, or handleEventsForBackgroundURLSession is routed
        // to nobody.
        #expect(
            BackgroundUploadWiring.sessionIdentifier
                == URLSessionBackgroundUploader.sessionIdentifier
        )
    }
}

/// Collects `RuntimeLog` lines.
final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []

    var lines: [String] { lock.withLock { _lines } }
    func record(_ line: String) { lock.withLock { _lines.append(line) } }
}

private actor StoredAudioTestTransport: HttpTransport {
    private(set) var requests: [HttpTransportRequest] = []

    func execute(_ request: HttpTransportRequest) async throws -> HttpTransportResponse {
        requests.append(request)
        let path = URL(string: request.url)?.path
        switch (request.method, path) {
        case ("POST", "/v1/audio/transcriptions"):
            return HttpTransportResponse(status: 200, text: #"{"text":"Recorded on the watch."}"#)
        case ("POST", "/v1/files"):
            return HttpTransportResponse(status: 200, text: #"{"id":"file-1"}"#)
        case ("POST", "/v1/transcriptions"):
            return HttpTransportResponse(status: 200, text: #"{"id":"tr-1","status":"queued"}"#)
        case ("GET", "/v1/transcriptions/tr-1"):
            return HttpTransportResponse(status: 200, text: #"{"id":"tr-1","status":"completed"}"#)
        case ("GET", "/v1/transcriptions/tr-1/transcript"):
            return HttpTransportResponse(status: 200, text: """
                {"id":"tr-1","text":"Recorded on the watch.",
                 "tokens":[{"text":"Recorded on the watch.","start_ms":120,"end_ms":640}]}
                """)
        case ("DELETE", "/v1/transcriptions/tr-1"), ("DELETE", "/v1/files/file-1"):
            return HttpTransportResponse(status: 204, text: "")
        default:
            Issue.record("Unexpected stored-audio request: \(request.method) \(path ?? "")")
            return HttpTransportResponse(status: 500, text: "unexpected test request")
        }
    }
}
