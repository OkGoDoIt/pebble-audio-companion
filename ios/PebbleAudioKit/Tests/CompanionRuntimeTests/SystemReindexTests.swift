import AppDB
import CompanionRuntime
import Foundation
import Intelligence
import SearchKit
import SegmentStore
import Testing
import Transcription

// A system reindex request (`IndexedEntityQuery.reindexEntities`) on the phone: 714 of 1,950
// requests in a week were the same seven conversations, every five minutes, mostly on battery
// in the background. The change gate absorbed each request as "unchanged", so it was never
// answered and the system asked again. These pin the answer: what was asked for reaches the
// index, what no longer exists is removed, and the request never regroups.

/// A system index with the real change gate in front of it, the way `CoreSpotlightIndexer`
/// holds one: a donation of unchanged content never reaches `indexed`.
private final class GatedSpotlight: SpotlightIndexing, @unchecked Sendable {
    private let lock = NSLock()
    private var gate = SpotlightIndexGate()
    private var _indexed: [String] = []
    private var _removed: [String] = []

    var indexed: [String] { lock.withLock { _indexed } }
    var removed: [String] { lock.withLock { _removed } }

    func donate(_ donations: [SpotlightDonation]) async throws {
        lock.withLock {
            let plan = gate.plan(SpotlightVisibilityGate.Outcome(index: donations, remove: []))
            _indexed += plan.index.map(\.uniqueIdentifier)
            gate.didIndex(plan.index)
        }
    }

    func remove(uniqueIdentifiers: [String]) async throws {
        lock.withLock {
            _removed += uniqueIdentifiers
            gate.didRemove(uniqueIdentifiers)
        }
    }

    func removeAll() async throws {}

    func forget(uniqueIdentifiers: [String]) async {
        lock.withLock { gate.forget(uniqueIdentifiers) }
    }
}

@Suite("System reindex requests")
struct SystemReindexTests {
    private struct Harness {
        let fixture: RuntimeFixture
        let spotlight: GatedSpotlight
        let enrichment: EnrichmentService
    }

    /// Two closed, transcribed recordings hours apart (two conversations), and a service over
    /// them whose donator writes through the gated index.
    private func harness() async throws -> Harness {
        let fixture = try RuntimeFixture()
        let start: UInt64 = 1_756_512_000_000
        for (stream, words) in [(UInt32(1), "Dana booked the ferry"), (2, "Oliver fixed the gate")] {
            let offset = UInt64(stream - 1) * 3 * 3_600_000
            let segmentId = try await Fixture.writeSegment(
                into: fixture.store, streamId: stream, startTimeMs: start + offset,
                receivedAtMs: Int64(start + offset))
            _ = try fixture.transcriptStore.save(
                segmentId,
                result: RoutedTranscription(
                    text: words, modeUsed: .localOnly, providerId: "fake", modelUsed: nil,
                    segments: [TranscriptSegment(text: words, startMs: 0, endMs: 100)]))
        }
        let spotlight = GatedSpotlight()
        let clock = fixture.clock
        let transcripts = fixture.transcriptStore
        let enrichment = EnrichmentService(
            worker: EnrichmentWorker(
                annotations: fixture.annotations, router: nil, nowMs: { clock.nowMs }),
            followUps: FollowUpWorker(
                candidates: FollowUpCandidateStore(db: fixture.database),
                state: try FollowUpExtractionStore(db: fixture.database),
                router: nil, nowMs: { clock.nowMs }),
            curator: FollowUpCurator(
                candidates: FollowUpCandidateStore(db: fixture.database),
                followUps: fixture.followUps, router: nil, nowMs: { clock.nowMs }),
            annotations: fixture.annotations,
            store: fixture.store,
            database: fixture.database,
            pauseJournal: fixture.pauseJournal,
            transcriptOf: { transcripts.load($0) },
            liveTextOf: { _ in nil },
            donator: SpotlightDonator(index: fixture.index, spotlight: spotlight),
            clock: clock)
        return Harness(fixture: fixture, spotlight: spotlight, enrichment: enrichment)
    }

    private static func unique(_ id: String) -> String {
        SpotlightDonation.uniqueIdentifier(kind: .conversation, entityId: id)
    }

    @Test("a requested conversation is indexed again though nothing changed; a gone one is removed")
    func requestReachesTheIndex() async throws {
        let h = try await harness()
        let ids = try await h.enrichment.regroup().map(\.id)
        try #require(ids.count == 2)
        await h.enrichment.donate(conversationIds: ids)
        #expect(h.spotlight.indexed == ids.map(Self.unique))

        // The pipeline re-donating unchanged content costs nothing: that is the gate's job.
        await h.enrichment.donate(conversationIds: ids)
        #expect(h.spotlight.indexed.count == 2)

        // The system asking for the same unchanged conversation is answered, every time.
        let outcome = await h.enrichment.reindexRequested(conversationIds: [ids[0], "conv-gone"])
        #expect(outcome == EnrichmentService.ReindexOutcome(donated: 1, removedIds: ["conv-gone"]))
        #expect(h.spotlight.indexed == ids.map(Self.unique) + [Self.unique(ids[0])])
        #expect(h.spotlight.removed == [Self.unique("conv-gone")])

        _ = await h.enrichment.reindexRequested(conversationIds: [ids[0]])
        #expect(h.spotlight.indexed.suffix(2) == [Self.unique(ids[0]), Self.unique(ids[0])])
    }

    @Test("a reindex request never regroups: it reads the grouping last written down")
    func requestNeverRegroups() async throws {
        let h = try await harness()
        let ids = try await h.enrichment.regroup().map(\.id)
        try #require(ids.count == 2)
        let written = try await h.fixture.database.reader.read {
            try ConversationGrouper.fetchAll($0)
        }

        // As after a relaunch, or a backgrounded session on battery: nothing in memory, and a
        // new recording that a regroup would turn into a third conversation and write down.
        await h.enrichment.invalidateGrouping()
        let later = try await Fixture.writeSegment(
            into: h.fixture.store, streamId: 3, startTimeMs: 1_756_512_000_000 + 9 * 3_600_000,
            receivedAtMs: 1_756_512_000_000 + 9 * 3_600_000)
        _ = try h.fixture.transcriptStore.save(
            later,
            result: RoutedTranscription(
                text: "Sam called about the lease", modeUsed: .localOnly, providerId: "fake",
                modelUsed: nil,
                segments: [TranscriptSegment(text: "Sam called", startMs: 0, endMs: 100)]))

        let outcome = await h.enrichment.reindexRequested(conversationIds: ids)
        #expect(outcome.donated == 2)
        #expect(Set(h.spotlight.indexed) == Set(ids.map(Self.unique)))
        // Nothing was regrouped or written.
        #expect(
            try await h.fixture.database.reader.read { try ConversationGrouper.fetchAll($0) }
                == written)
    }
}
