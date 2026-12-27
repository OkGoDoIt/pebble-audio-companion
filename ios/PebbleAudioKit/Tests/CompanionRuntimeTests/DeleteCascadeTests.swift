import AppDB
import CompanionRuntime
import Foundation
import Intelligence
import SearchKit
import SegmentStore
import Testing
import Transcription

// Deleting audio must be COMPLETE. A leftover transcript, annotation, AI output, follow-up,
// recap membership or index row keeps the content findable after the person asked for it to be
// gone — that is a privacy bug, not a tidiness one.

@Suite struct DeleteCascadeTests {

    private func seed(
        _ fixture: RuntimeFixture, segmentId: String, conversationId: String
    ) async throws {
        _ = try fixture.transcriptStore.save(
            segmentId,
            result: RoutedTranscription(
                text: "hello there", modeUsed: .localOnly, providerId: "fake", modelUsed: nil
            )
        )
        _ = try await fixture.annotations.save(
            ConversationAnnotation(
                conversationId: conversationId, title: "Title", summary: "Summary"
            )
        )
        _ = try await fixture.aiOutputs.save(
            request: AiRunRequest(
                requestId: "out-only-this",
                prompt: AiPromptTemplate(
                    id: "p", title: "Prompt", systemPrompt: "s", userPrompt: "u"
                ),
                transcripts: [TranscriptExcerpt(segmentId: segmentId, text: "hello there")]
            ),
            result: RoutedAiResult(
                text: "out", modeUsed: .localOnly, providerId: "fake",
                modelUsed: nil, inputTokens: nil, outputTokens: nil
            ),
            userConsentedToRemote: false
        )
        _ = try await fixture.aiOutputs.save(
            request: AiRunRequest(
                requestId: "out-shared",
                prompt: AiPromptTemplate(
                    id: "p", title: "Prompt", systemPrompt: "s", userPrompt: "u"
                ),
                transcripts: [
                    TranscriptExcerpt(segmentId: segmentId, text: "hello there"),
                    TranscriptExcerpt(segmentId: "some-other-segment", text: "elsewhere"),
                ]
            ),
            result: RoutedAiResult(
                text: "out", modeUsed: .localOnly, providerId: "fake",
                modelUsed: nil, inputTokens: nil, outputTokens: nil
            ),
            userConsentedToRemote: false
        )
        _ = try await fixture.followUps.add(
            text: "call back", conversationId: conversationId, segmentId: segmentId, nowMs: 0
        )
        _ = try await fixture.recapStore.save(
            DailyRecap(dateKey: "2026-08-30", text: "the day", segmentIds: [segmentId])
        )
        try fixture.index.upsert([
            IndexItem(
                id: conversationId, kind: .conversation, title: "Title",
                fullText: "hello there", contentCreationDateMs: 0
            ),
            IndexItem(
                id: RecapIndex.documentId(dateKey: "2026-08-30"), kind: .recap,
                title: "Recap", fullText: "the day", contentCreationDateMs: 0
            ),
        ])
    }

    @Test func segmentDeleteRemovesEverythingSourcedOnlyFromIt() async throws {
        let fixture = try RuntimeFixture()
        let segmentId = try await Fixture.writeSegment(into: fixture.store)
        let conversations = try await fixture.enrichment.regroup()
        let conversationId = try #require(conversations.first?.id)
        try await seed(fixture, segmentId: segmentId, conversationId: conversationId)

        let deleted = await fixture.cascade.deleteSegment(segmentId)

        #expect(deleted)
        // Audio + meta.
        #expect(await fixture.store.readMeta(segmentId) == nil)
        // Task + transcript.
        #expect(try fixture.queue.load(segmentId) == nil)
        #expect(fixture.transcriptStore.load(segmentId) == nil)
        // Annotation (the conversation lost its only member).
        #expect(try await fixture.annotations.load(conversationId) == nil)
        // AI outputs: the one sourced ONLY from this segment goes; the shared one survives,
        // because its remaining citations are still true.
        let outputIds = try await fixture.aiOutputs.list().map(\.outputId)
        #expect(!outputIds.contains("out-only-this"))
        #expect(outputIds.contains("out-shared"))
        // Follow-ups.
        #expect(try await fixture.followUps.list().isEmpty)
        // Recap membership + its `day-<key>` index entry.
        #expect(try await fixture.recapStore.list().isEmpty)
        #expect(fixture.index.removedIds.contains("day-2026-08-30"))
        #expect(fixture.index.removedIds.contains(conversationId))
        #expect(fixture.index.ids.isEmpty)
    }

    /// A conversation that survives losing one of its recordings is indexed again from what it
    /// now is, straight away. It used to be dropped from the index until an AI re-title donated
    /// it again — which, with AI off, never happened.
    @Test func aConversationThatSurvivesASegmentDeleteIsIndexedAgainAtOnce() async throws {
        let fixture = try RuntimeFixture()
        let first = try await Fixture.writeSegment(
            into: fixture.store, streamId: 1, startTimeMs: 1_756_512_000_000, receivedAtMs: 0
        )
        let second = try await Fixture.writeSegment(
            into: fixture.store, streamId: 2,
            startTimeMs: 1_756_512_000_000 + 60_000, receivedAtMs: 60_000
        )
        for (segmentId, words) in [(first, "kept words"), (second, "deleted words")] {
            _ = try fixture.transcriptStore.save(
                segmentId,
                result: RoutedTranscription(
                    text: words, modeUsed: .localOnly, providerId: "fake", modelUsed: nil))
        }
        let conversations = try await fixture.enrichment.regroup()
        let conversationId = try #require(conversations.first?.id)
        #expect(conversations.first?.memberSegmentIds == [first, second])
        await fixture.enrichment.donate(conversationIds: [conversationId])
        let before = fixture.index.fullText(id: conversationId, kind: .conversation) ?? ""
        #expect(before.contains("deleted words"))

        #expect(await fixture.cascade.deleteSegment(second))

        #expect(fixture.index.contains(id: conversationId, kind: .conversation))
        let after = fixture.index.fullText(id: conversationId, kind: .conversation) ?? ""
        #expect(after.contains("kept words"))
        #expect(!after.contains("deleted words"))
    }

    @Test func retentionKeepsAnEnrolledVoiceButExplicitDeleteRevokesDependentMatchesAndSearch() async throws {
        for reason in [DeleteReason.expired, .user] {
            let fixture = try RuntimeFixture()
            let first = try await Fixture.writeSegment(into: fixture.store, streamId: 1,
                startTimeMs: 1_756_512_000_000, receivedAtMs: 1_756_512_000_000)
            let second = try await Fixture.writeSegment(into: fixture.store, streamId: 2,
                startTimeMs: 1_756_515_600_000, receivedAtMs: 1_756_515_600_000)
            for id in [first, second] {
                _ = try fixture.transcriptStore.save(id, result: RoutedTranscription(
                    text: "words", modeUsed: .localOnly, providerId: "test", modelUsed: nil,
                    segments: [TranscriptSegment(text: "words", startMs: 0, endMs: 100)]))
            }
            _ = try await fixture.enrichment.regroup()
            let person = try await PeopleStore(db: fixture.database).createPerson(name: "Voice name")
            let voices = VoiceIdentityStore(db: fixture.database)
            try await voices.setMode(.local)
            _ = try await voices.prepareSource(segmentId: first, revision: "first")
            let firstContext = try #require(try await voices.workContext(segmentId: first))
            #expect(try await voices.commitExample(VoiceConfirmedExample(personId: person.id,
                confirmationID: "human", sessionID: "session", segmentId: first, startMediaMs: 0,
                endMediaMs: 100, sourceRevision: "first", recipeID: "recipe", recipeJSON: Data("{}".utf8),
                embeddingJSON: Data("{}".utf8), qualityJSON: Data("{}".utf8)), token: firstContext.token))
            _ = try await voices.prepareSource(segmentId: second, revision: "second")
            let secondContext = try #require(try await voices.workContext(segmentId: second))
            #expect(try await voices.commitAutomatic(VoiceAutomaticAttribution(personId: person.id,
                segmentId: second, startMediaMs: 0, endMediaMs: 100, sourceRevision: "second",
                recipeID: "recipe", score: 0.9, margin: 0.2, calibrationID: "test", runID: "test"),
                token: secondContext.token))
            let conversations = await fixture.enrichment.conversationIds(containing: second)
            await fixture.enrichment.donate(conversationIds: conversations)
            let conversation = try #require(conversations.first)
            #expect(fixture.index.fullText(id: conversation, kind: .conversation)?.contains("Voice name") == true)
            #expect(await fixture.cascade.deleteSegment(first, reason: reason))
            #expect(try await voices.examples().count == (reason == .expired ? 1 : 0))
            #expect(try await voices.automaticSegmentIds().contains(second) == (reason == .expired))
            #expect(fixture.index.fullText(id: conversation, kind: .conversation)?.contains("Voice name") == (reason == .expired))
        }
    }

    @Test func theOpenSegmentIsNeverDeleted() async throws {
        let fixture = try RuntimeFixture()
        _ = try await Fixture.writeSegment(into: fixture.store, close: false)
        let openId = try #require(await fixture.store.openSegmentId)

        let deleted = await fixture.cascade.deleteSegment(openId)

        #expect(!deleted)
        #expect(await fixture.store.readMeta(openId) != nil)
    }

    @Test func conversationDeleteCascadesOverEveryMember() async throws {
        let fixture = try RuntimeFixture()
        // Two segments 1 minute apart chain into one conversation (< 5 min rule).
        let first = try await Fixture.writeSegment(
            into: fixture.store, streamId: 1, startTimeMs: 1_756_512_000_000, receivedAtMs: 0
        )
        let second = try await Fixture.writeSegment(
            into: fixture.store, streamId: 2,
            startTimeMs: 1_756_512_000_000 + 60_000, receivedAtMs: 60_000
        )
        let conversations = try await fixture.enrichment.regroup()
        let conversationId = try #require(conversations.first?.id)
        #expect(conversations.count == 1)
        #expect(conversations[0].memberSegmentIds.count == 2)

        let deleted = await fixture.cascade.deleteConversation(conversationId)

        #expect(Set(deleted) == Set([first, second]))
        #expect(await fixture.store.listSegments().isEmpty)
    }

    @Test func reprocessSegmentRequeuesUnderTheCurrentMode() async throws {
        let fixture = try RuntimeFixture()
        let segmentId = try await Fixture.writeSegment(into: fixture.store)
        try await fixture.transcription.enqueueClosedSegments()
        _ = try fixture.queue.markRunning(segmentId)
        _ = try fixture.queue.markFailed(segmentId, error: "nope", retryable: false)
        #expect(try fixture.queue.load(segmentId)?.state == .failed)

        await fixture.runtime.reprocessSegment(segmentId)

        #expect(try fixture.queue.load(segmentId)?.state == .pending)
        #expect(try fixture.queue.load(segmentId)?.attempts == 0)
        #expect(await fixture.store.readMeta(segmentId)?.transcriptionState == .pending)
    }

    @Test func reprocessIsANoOpForTheOpenSegment() async throws {
        let fixture = try RuntimeFixture()
        _ = try await Fixture.writeSegment(into: fixture.store, close: false)
        let openId = try #require(await fixture.store.openSegmentId)

        await fixture.runtime.reprocessSegment(openId)

        #expect(try fixture.queue.load(openId) == nil)
    }

    // MARK: - The 5 s undo window

    @Test func aStagedDeleteHidesTheConversationWithoutDestroyingAnything() async throws {
        let fixture = try RuntimeFixture()
        let segmentId = try await Fixture.writeSegment(into: fixture.store)
        let conversationId = try #require(try await fixture.enrichment.regroup().first?.id)

        let token = await fixture.runtime.deleteConversation(id: conversationId)

        #expect(token.conversationId == conversationId)
        #expect(await fixture.deferredDeletes.hiddenConversationIds == [conversationId])
        // Nothing is gone yet — a process death inside the window loses the delete, not the audio.
        #expect(await fixture.store.readMeta(segmentId) != nil)
    }

    @Test func undoRestoresTheConversationAndCommitDestroysIt() async throws {
        let fixture = try RuntimeFixture()
        let segmentId = try await Fixture.writeSegment(into: fixture.store)
        let conversationId = try #require(try await fixture.enrichment.regroup().first?.id)

        let undone = await fixture.runtime.deleteConversation(id: conversationId)
        #expect(await fixture.runtime.restoreDelete(undone))
        #expect(await fixture.deferredDeletes.hiddenConversationIds.isEmpty)
        #expect(await fixture.store.readMeta(segmentId) != nil)
        // A restored token cannot be committed afterwards.
        #expect(await fixture.runtime.commitDelete(undone).isEmpty)

        let committed = await fixture.runtime.deleteConversation(id: conversationId)
        let deleted = await fixture.runtime.commitDelete(committed)
        #expect(deleted == [segmentId])
        #expect(await fixture.store.readMeta(segmentId) == nil)
    }

    @Test func backgroundEntryCommitsAnythingStillStaged() async throws {
        let fixture = try RuntimeFixture()
        let segmentId = try await Fixture.writeSegment(into: fixture.store)
        let conversationId = try #require(try await fixture.enrichment.regroup().first?.id)
        _ = await fixture.runtime.deleteConversation(id: conversationId)

        await fixture.runtime.setForeground(false)

        #expect(await fixture.store.readMeta(segmentId) == nil)
        #expect(await fixture.deferredDeletes.hiddenConversationIds.isEmpty)
    }

    @Test func theLibraryHidesConversationsInsideTheUndoWindow() async throws {
        let fixture = try RuntimeFixture()
        _ = try await Fixture.writeSegment(into: fixture.store)
        let conversationId = try #require(try await fixture.enrichment.regroup().first?.id)
        #expect(try await fixture.runtime.library.library().count == 1)

        _ = await fixture.runtime.deleteConversation(id: conversationId)

        #expect(try await fixture.runtime.library.library().isEmpty)
    }

    /// "Delete All Recordings" has to include the one still being recorded. The cascade refuses
    /// an open segment by design, so a caller that merely looped over `listSegments()` left the
    /// in-progress recording behind and it reappeared in the Library the moment it closed —
    /// after a confirmed, destructive, irreversible action said everything was gone.
    @Test func deleteAllRecordingsIncludesTheOpenSegment() async throws {
        let fixture = try RuntimeFixture()
        let closed = try await Fixture.writeSegment(into: fixture.store)
        _ = try await Fixture.writeSegment(
            into: fixture.store, streamId: 0x5EED_0002,
            startTimeMs: 1_756_512_600_000, receivedAtMs: 1_756_512_600_000, close: false)
        let openId = try #require(await fixture.store.openSegmentId)
        _ = try fixture.transcriptStore.save(
            closed,
            result: RoutedTranscription(
                text: "hello there", modeUsed: .localOnly, providerId: "fake", modelUsed: nil
            )
        )

        // The two-microphone test's clips are recordings on this phone too: one saved, and one
        // still being copied, its watch out of reach for a minute.
        let clips = DualMicClipStore(directory: Fixture.temporaryDirectory("mictests"))
        try clips.save(pcm: Data(count: 8), info: .sample(clipId: 1), recordedAt: Date())
        let watch = FakeDualMicWatch(
            clock: fixture.clock, source: [UInt8](repeating: 7, count: 330_000))
        watch.faults = .init(dropLinkAtByte: 200_000, linkDownMs: 60_000)
        let recorder = DualMicTestRecorder(link: watch, store: clips, clock: fixture.clock)
        let test = Task {
            await recorder.record(.init(condition: .conversation, keepRecording: true))
        }
        defer { test.cancel() }
        for _ in 0..<200 where !watch.linkDown { await fixture.clock.advance(by: 500) }
        try #require(watch.linkDown, "the copy never got under way")
        var environment = await fixture.runtime.environment
        environment.micTests = recorder
        let runtime = CompanionRuntime(environment: environment)

        let deleted = await runtime.deleteAllRecordings()

        #expect(deleted == 2)
        #expect(clips.clips.value.isEmpty)
        // The watch is back within reach, and nothing more is copied from it.
        for _ in 0..<30 { await fixture.clock.advance(by: 5_000) }
        #expect(await waitUntil { recorder.phase.value == .idle })
        #expect(!watch.linkDown)
        #expect(!FileManager.default.fileExists(atPath: clips.directory.path))
        #expect(await fixture.store.readMeta(closed) == nil)
        #expect(await fixture.store.readMeta(openId) == nil)
        #expect(await fixture.store.listSegments().isEmpty)
        // And nothing derived survives it either — including the queue rows and transcript
        // files the bulk sweep exists to catch.
        #expect(fixture.transcriptStore.load(closed) == nil)
        #expect(try fixture.queue.all().isEmpty)
    }

    @Test func deleteAllRecordingsSweepsOrphanSpeakerCorrectionsButPreservesPeople() async throws {
        let fixture = try RuntimeFixture()
        let people = PeopleStore(db: fixture.database)
        let person = try await people.createPerson(name: "Roger")
        let corrections = SpeakerCorrectionStore(db: fixture.database)
        // No segment remains for the normal cascade to visit, as after an interrupted delete.
        try await corrections.set(segmentId: "already-gone", startMediaMs: 0, endMediaMs: 100,
                                  personId: person.id, makeCurrentUser: true)
        try await corrections.set(segmentId: "also-gone", startMediaMs: 0, endMediaMs: 100,
                                  personId: nil)
        let voices = VoiceIdentityStore(db: fixture.database)
        _ = try await voices.prepareSource(segmentId: "enrollment:phone", revision: "phone-pcm-digest")
        let context = try #require(try await voices.workContext(segmentId: "enrollment:phone"))
        #expect(try await voices.commitExample(VoiceConfirmedExample(
            personId: person.id, confirmationID: "human", sessionID: "phone", segmentId: "enrollment:phone",
            startMediaMs: 0, endMediaMs: 2_000, sourceRevision: "phone-pcm-digest", recipeID: "recipe",
            recipeJSON: Data("{}".utf8), embeddingJSON: Data("[1,0]".utf8), qualityJSON: Data("{}".utf8)), token: context.token))

        #expect(await fixture.runtime.deleteAllRecordings() == 0)

        let snapshot = try await corrections.snapshot(segmentIds: ["already-gone", "also-gone"])
        #expect(snapshot.corrections.isEmpty)
        #expect(snapshot.currentUserPersonId == person.id)
        #expect(try await people.listPeople().map(\.person.id) == [person.id])
        #expect(try await voices.examples().isEmpty)
        #expect(try await voices.workContext(segmentId: "enrollment:phone") == nil)
    }

    /// The regression the fix above introduced: "Delete All Recordings" closed the STORE's open
    /// segment directly (`store.closeSegment`), leaving the SESSION's stream context alive. The
    /// session went on appending into a store with no open segment — `appendFrames` returns `[]`
    /// there and the session discarded that result — then advanced contiguity and CHECKPOINTED,
    /// telling the watch those frames were safely received. The watch then frees its spool copy.
    ///
    /// So a Delete All tapped mid-stream silently destroyed every frame until the next
    /// STREAM_START (a rotation: up to 15 minutes), with no gap record and the UI still saying
    /// "recording". Loss in this product is ALWAYS an explicit gap; a checkpoint is a promise
    /// that the audio is durable, and a promise about frames we threw away is the worst possible
    /// failure here.
    @Test func deleteAllWhileStreamingNeverCheckpointsAudioItDiscarded() async throws {
        let fixture = try RuntimeFixture()
        fixture.link.autoAckCheckpoints = true
        try await fixture.beginStreaming()

        #expect(await fixture.pushFrames(firstSequence: 0, count: 8))
        await fixture.clock.advance(by: 600)  // make the next checkpoint due
        #expect(await fixture.pushFrames(firstSequence: 8, count: 8))
        #expect(
            await waitUntil { fixture.link.highestCheckpointedSequence == 15 },
            "16 durable frames must be checkpointed as received")
        let resyncBefore = fixture.link.resyncCount

        _ = await fixture.runtime.deleteAllRecordings()

        // The watch has no idea the phone just wiped its library; it keeps streaming.
        await fixture.clock.advance(by: 600)
        fixture.link.pushData(Fixture.streamData(firstSequence: 16, count: 8))
        await fixture.drain()
        await fixture.clock.advance(by: 600)
        fixture.link.pushData(Fixture.streamData(firstSequence: 24, count: 8))
        await fixture.drain()

        // Nothing stored those frames...
        #expect(await fixture.storedSequences().isEmpty)
        // ...so nothing may claim them. A CHECKPOINT above the last durable sequence is the
        // watch's cue to free the only surviving copy.
        let overclaimed = fixture.link.checkpoints
            .map(\.highestContiguousSequencePersisted)
            .filter { $0 > 15 }
        #expect(
            overclaimed.isEmpty,
            """
            checkpointed \(overclaimed) after Delete All with nothing on disk — the watch frees \
            its spool on that promise and the audio is gone with no gap recorded
            """)
        // And the receiver must ask for the stream back, so the frames the watch still holds are
        // redelivered into a fresh segment instead of dribbling into a torn-down context.
        #expect(
            fixture.link.resyncCount > resyncBefore,
            "Delete All tore the segment down mid-stream without re-establishing one")
    }
}
