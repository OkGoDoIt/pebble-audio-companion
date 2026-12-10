import AppDB
import CompanionRuntime
import LiveAudio
import Foundation
import Intelligence
import SearchKit
import SegmentStore
import StatusUI
import Transcription

// The real Library / Search / Conversation / Ask / Notes / Tags / People sources.
//
// `MockWorld` renders the artboards; this renders the database. The screens are unchanged —
// they talk to the same protocols, and `AskLibraryDataSources.current` is flipped at launch.

@MainActor
enum LiveLibraryDataSources {
    static func make(composition: AppComposition) -> AskLibraryDataSources {
        let world = LiveWorld(composition: composition)
        return AskLibraryDataSources(
            library: world, search: world, conversations: world, ask: world,
            notes: world, tagEditor: world, people: world,
            followUps: LiveFollowUps(composition: composition, world: world)
        )
    }
}

@MainActor
final class LiveWorld {
    private let composition: AppComposition
    /// Deletes inside their undo window: nothing is destroyed until the timer commits.
    private var pendingDeletes: [String: (token: PendingConversationDelete, timer: Task<Void, Never>)] =
        [:]

    init(composition: AppComposition) {
        self.composition = composition
    }

    // MARK: - Shared mapping

    fileprivate func row(_ source: ConversationListRow) -> LibraryRow {
        LibraryRow(
            id: source.id,
            title: source.title,
            summary: source.summary,
            startMs: source.startMs,
            endMs: source.endMs,
            isLive: source.isLive,
            tags: source.tags,
            lifecycle: source.lifecycle,
            followUpCount: source.openFollowUpCount,
            dateKey: source.dateKey,
            awaitingAnnotation: source.awaitingAnnotation
        )
    }

    /// The pieces a conversation is made of, in order: which range of each member segment it
    /// owns. There is deliberately no "segment ids of a conversation" next to this — a segment
    /// usually holds the end of one conversation and the start of the next, so anything that
    /// reads a conversation's words or audio by segment id reads its neighbours' too.
    private func pieces(of conversationId: String) async -> [ConversationMember] {
        let detail = try? await composition.runtime.library.conversation(id: conversationId)
        return detail?.pieces ?? []
    }

    /// Straight to the queries for the one read `LibraryStore` has no pass-through for: which
    /// conversation owns a MOMENT of a segment.
    private var queries: ConversationQueries { ConversationQueries(db: composition.database) }

    private func title(of conversationId: String) async -> String? {
        let detail = try? await composition.runtime.library.conversation(id: conversationId)
        return detail?.row.title
    }

    /// Batch-decodes transcripts off the main actor. Every screen-facing path in this file runs
    /// on the main actor, and `FileTranscriptStore.load` is a synchronous read + JSON decode of
    /// word-level timing arrays — per-member, that is exactly the work that made scrolling and
    /// typing stutter whenever anything walked a conversation.
    static func loadTranscripts(
        _ segmentIds: [String], store: FileTranscriptStore
    ) async -> [String: SegmentTranscript] {
        await Task.detached(priority: .userInitiated) {
            var loaded: [String: SegmentTranscript] = [:]
            for id in segmentIds {
                if let transcript = store.load(id) { loaded[id] = transcript }
            }
            return loaded
        }.value
    }

    /// Where unnamed voices worth a mention were heard in these recordings, and who they might
    /// be. Empty with recognition off.
    static func unknownVoiceSpans(in segmentIds: Set<String>, composition: AppComposition) async -> [UnknownVoiceSpan] {
        let service = composition.voiceRecognition
        guard (try? await service.status().configuration.mode) == .local,
              let spans = try? await service.unnamedSpans(segmentIds: Array(segmentIds)) else { return [] }
        let people = (try? await composition.people.listPeople().map(\.person)) ?? []
        let colors = PersonPalette.indices(of: people)
        return spans.map { span in
            let person = span.suggestedPersonId.flatMap { id in people.first { $0.id == id } }
            return UnknownVoiceSpan(segmentId: span.segmentId, crops: span.crops.map { $0.startMs..<$0.endMs },
                voiceID: "voice-\(span.clusterId)",
                possible: person.map { PossibleVoice(person: $0, colorIndex: colors[$0.id] ?? 1, score: span.suggestedScore ?? 0) })
        }
    }

    struct UnknownVoiceSpan: Sendable {
        var segmentId: String
        var crops: [Range<Int64>]
        var voiceID: String
        var possible: PossibleVoice?

        /// How much of a stretch of audio this voice's clips cover.
        func overlap(_ start: Int64, _ end: Int64) -> Int64 {
            crops.reduce(0) { $0 + max(0, min($1.upperBound, end) - max($1.lowerBound, start)) }
        }
    }

    /// What one walk over a conversation's pieces produced.
    struct WalkedMembers: Sendable {
        var transcript: [TranscriptItem] = []
        var missingTicks: [Double] = []
        /// Total STORED audio across the pieces — the player's clock, not the wall span, and
        /// not the members' whole segments.
        var mediaMs: Int64 = 0
        var provider: String?
        var transcribedAtMs: Int64?
        var zone: TimeZone?
        var voiceMatches: [ConversationVoiceMatch] = []
    }

    /// Turns the loaded metas and transcripts into the screen's rows — OFF the main actor.
    ///
    /// Decoding was moved off main a while ago; this loop was not, and it is the expensive half.
    /// Measured against the largest real transcript in the 2026-09-09 backup (24,854 words),
    /// `TranscriptItems.member` alone is 136 ms for ONE member on a Mac — a phone is slower, a
    /// long conversation has several members, and the screen re-runs the whole thing on every
    /// database tick it observes. That is a main thread blocked for a second at a time while
    /// somebody is reading, which is exactly what "the app gets unresponsive in a longer
    /// conversation" is.
    ///
    /// It walks PIECES. `transcripts` holds each member segment's whole transcript, and the
    /// walk cuts it to the range this conversation owns (`SegmentTranscript.piece`), so a
    /// segment shared with the conversation before or after contributes only its own turns —
    /// and the scrubber position of each is counted over the pieces, not the segments.
    static func walkMembers(
        _ members: [ConversationMember],
        metas: [String: SegmentMeta],
        transcripts: [String: SegmentTranscript],
        assignments: [SpeakerAssignment],
        identities: SpeakerIdentitySnapshot = .init(),
        unknownVoices: [UnknownVoiceSpan] = []
    ) async -> WalkedMembers {
        await Task.detached(priority: .userInitiated) {
            var result = WalkedMembers()
            for member in members {
                let segmentId = member.segmentId
                guard let meta = metas[segmentId] else { continue }
                // A recording still being made has no transcript yet, whatever the store holds:
                // a file there is what was transcribed before a RESUME reattached it, the first
                // minute of what is now a longer recording, and shown here it ended in a "quiet"
                // row over everything since (`SegmentMeta.hasCurrentTranscript`).
                let stored = meta.isOpen ? nil : transcripts[segmentId]?.piece(member)
                if let stored {
                    result.provider = stored.providerId
                    result.transcribedAtMs = max(result.transcribedAtMs ?? 0, stored.createdAtMs)
                }
                if result.zone == nil { result.zone = TranscriptItems.timeZone(meta) }
                // `TranscriptSegment`/`TranscriptWord` exist in both Transcription (what the
                // provider produced) and SearchKit (what the timeline formatter reads); bridge
                // them.
                let built = TranscriptItems.member(
                    segmentId: segmentId,
                    meta: meta,
                    segments: (stored?.segments ?? []).map {
                        SearchKit.TranscriptSegment(
                            text: $0.text, startMs: $0.startMs, endMs: $0.endMs,
                            speaker: $0.speaker)
                    },
                    words: (stored?.words ?? []).map {
                        SearchKit.TranscriptWord(
                            text: $0.text, startMs: $0.startMs, endMs: $0.endMs)
                    },
                    assignments: assignments,
                    identities: identities,
                    mediaBeforeMemberMs: result.mediaMs,
                    // Durable transcripts are timed against the STORED audio: the processor
                    // decodes the frame log and hands that to the provider, so gaps are simply
                    // absent from what it heard. Reading those offsets as wall time (which is
                    // what this did before the two clocks were told apart) compressed every
                    // transcript position by the gap ratio — on a silence-suppressed recording,
                    // by half or more.
                    timebase: .media,
                    piece: member
                )
                let before = result.mediaMs
                let clock = SegmentMediaClock(meta)
                let span = PieceSpan(member, clock: clock, frameDurationMs: Int64(meta.frameDurationMs))
                let namedPeople = Set(built.items.compactMap { item -> String? in
                    if case .turn(let turn) = item { return turn.personId }; return nil
                })
                for match in SpeakerAttribution.audioMatches(in: member, transcript: stored,
                    identity: identities, legacyAssignments: assignments) where !namedPeople.contains(match.person.id) {
                    let start = max(match.attribution.startMediaMs, span.mediaMs.lowerBound)
                    let end = min(match.attribution.endMediaMs, span.mediaMs.upperBound, clock.mediaSpanMs)
                    guard end > start else { continue }
                    result.voiceMatches.append(ConversationVoiceMatch(id: "\(match.attribution.id):\(start):\(end)",
                        person: match.person, segmentId: segmentId, sourceStartMs: start, sourceEndMs: end,
                        playbackStartMs: before + span.offset(ofSegmentMediaMs: start),
                        playbackEndMs: before + span.offset(ofSegmentMediaMs: end), isAutomatic: true))
                }
                // A manually corrected audio clip must remain editable even when there are
                // no words, or the ASR timing cannot expose that exact range in a paragraph.
                // This also retains explicit unnamed locks after their automatic row vanishes.
                for correction in identities.corrections where correction.segmentId == segmentId {
                    let start = max(correction.startMediaMs, span.mediaMs.lowerBound)
                    let end = min(correction.endMediaMs, span.mediaMs.upperBound, clock.mediaSpanMs)
                    guard end > start else { continue }
                    let represented = built.items.contains { item in
                        guard case .turn(let turn) = item else { return false }
                        return turn.canIdentifyPassage && !turn.isVoiceMatch
                            && turn.sourceStartMs == start && turn.sourceEndMs == end
                            && turn.personId == correction.person?.id
                    }
                    guard !represented else { continue }
                    let person = correction.person.map {
                        Person(id: $0.id, name: $0.name, isCurrentUser: identities.currentUserPersonId == $0.id)
                    }
                    result.voiceMatches.append(ConversationVoiceMatch(id: "manual:\(correction.id):\(start):\(end)",
                        person: person, segmentId: segmentId, sourceStartMs: start, sourceEndMs: end,
                        playbackStartMs: before + span.offset(ofSegmentMediaMs: start),
                        playbackEndMs: before + span.offset(ofSegmentMediaMs: end), isAutomatic: false))
                }
                let spans = unknownVoices.filter { $0.segmentId == segmentId }
                result.transcript.append(contentsOf: spans.isEmpty ? built.items : built.items.map { item in
                    guard case .turn(var turn) = item, turn.personId == nil, turn.canIdentifyPassage,
                          let start = turn.sourceStartMs, let end = turn.sourceEndMs,
                          let span = spans.max(by: { $0.overlap(start, end) < $1.overlap(start, end) }),
                          // A clip's worth of the voice, or most of a short paragraph.
                          span.overlap(start, end) >= min(1_000, (end - start) / 2) else { return item }
                    turn.unknownVoiceID = span.voiceID
                    turn.possibleVoice = span.possible
                    return .turn(turn)
                })
                result.missingTicks.append(
                    contentsOf: built.missingMediaOffsets.map { Double(before + $0) })
                result.mediaMs += built.mediaMs
            }
            result.voiceMatches.sort {
                ($0.playbackStartMs, $0.playbackEndMs, $0.id) < ($1.playbackStartMs, $1.playbackEndMs, $1.id)
            }
            return result
        }.value
    }

    /// Same hop for the sidecar metas of a conversation's members.
    static func loadMetas(
        _ segmentIds: [String], files: SegmentFileReader
    ) async -> [String: SegmentMeta] {
        await Task.detached(priority: .userInitiated) {
            var loaded: [String: SegmentMeta] = [:]
            for id in segmentIds {
                if let meta = files.readMeta(id) { loaded[id] = meta }
            }
            return loaded
        }.value
    }
}

// MARK: - LibraryDataSource

extension LiveWorld: LibraryDataSource {
    func library(filter: LibraryFilter, tag: String?) async throws -> [LibraryDayGroup] {
        let sections = try await composition.runtime.library.library(filter: filter, tagName: tag)
        return sections.map { section in
            LibraryDayGroup(dateKey: section.dateKey, rows: section.rows.map(row))
        }
    }

    func tags() async throws -> [TagWithCount] {
        try await composition.runtime.library.allTags()
    }

    /// One "something changed" tick per DB write that could affect a list screen.
    func updates() -> AsyncStream<Void> {
        let library = composition.runtime.library
        return AsyncStream { continuation in
            let rows = Task {
                for await _ in library.observeLibrary() { continuation.yield(()) }
            }
            let tags = Task {
                for await _ in library.observeTags() { continuation.yield(()) }
            }
            continuation.onTermination = { _ in
                rows.cancel()
                tags.cancel()
            }
        }
    }
}

// MARK: - SearchDataSource

extension LiveWorld: SearchDataSource {
    /// `scope` is the pill above the results, and it is load-bearing: narrowing to "Today"
    /// filters everything below to today's logical day (5 AM boundary, in each conversation's
    /// own recorded zone — Q16). This used to accept `scope` and ignore it, so the pill changed,
    /// the search visibly re-ran, and the results were byte-identical to "Everything".
    func search(query: String, scope: AskScope) async throws -> SearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SearchResults() }

        // nil for `.everything` — no window, so nothing is filtered out below.
        let window = askScopeDateKeyRange(
            scope.kitScope,
            nowMs: composition.clock.nowMs,
            timeZoneID: TimeZone.current.identifier
        )

        let sections = try await composition.runtime.library.library()
        let rows = sections.flatMap(\.rows).filter { window?.contains($0.dateKey) ?? true }

        // The FTS index carries transcript text (this is the D7 fix — the old app indexed only
        // titles), so a hit here is a hit in what was actually said.
        //
        // The window and the kind go INTO the query. Taking the global top 40 and filtering
        // afterwards spent the whole limit on rows this function then discarded: under "Today",
        // a conversation from today that ranked 41st across the library simply did not appear,
        // and that gets steadily worse as the library grows. Scoped, the 40 are 40 conversations
        // from inside the window, so the pill reports what is actually there.
        // Off-main: the synchronous variant runs the whole FTS query on the caller's thread,
        // and this is called from the main actor on (debounced) keystrokes.
        let index = composition.index
        let hits =
            (try? await index.searchOffMain(
                trimmed,
                limit: 40,
                kinds: [.conversation],
                within: window == nil ? nil : Set(rows.map(\.id))
            )) ?? []
        let conversations = hits
            .compactMap { hit -> SearchConversationHit? in
                guard let row = rows.first(where: { $0.id == hit.id }) else { return nil }
                let start = Date(timeIntervalSince1970: Double(row.startMs) / 1000)
                return SearchConversationHit(
                    id: row.id,
                    title: row.title ?? "Conversation",
                    whenLabel: "\(TimeFmt.dayLabel(dateKey: row.dateKey)) · \(TimeFmt.time(start))",
                    snippet: hit.snippet.isEmpty ? (row.summary ?? "") : "“\(hit.snippet)”"
                )
            }

        let dayOfConversation = Dictionary(
            rows.map { ($0.id, $0.dateKey) }, uniquingKeysWith: { first, _ in first })
        // Everything, not just what is open: search is where you go for something you
        // half-remember, and "did I already tick that off?" is exactly that question. A
        // completed or filed-away follow-up that cannot be found is a follow-up that looks
        // deleted.
        let followUps = try await composition.followUps.list(scope: .all).filter { followUp in
            guard followUp.text.range(of: trimmed, options: .caseInsensitive) != nil else {
                return false
            }
            guard let window else { return true }
            // A follow-up belongs to the day of the conversation it came from; a hand-written
            // one has no conversation, so it falls back to when it was written.
            if let conversationId = followUp.sourceConversationId {
                guard let day = dayOfConversation[conversationId] else { return false }
                return window.contains(day)
            }
            return window.contains(
                LogicalDay.dateKey(
                    forMs: followUp.createdAtMs, timeZoneID: TimeZone.current.identifier))
        }

        return SearchResults(
            tags: try await matchingTags(trimmed, scopedTo: window, rows: rows),
            conversations: conversations,
            followUps: followUps
        )
    }

    /// Tags whose name matches, counted within the scope. Outside `.everything` the global
    /// count would be a second, quieter lie: "travel (34)" under a "Today" pill, on a day with
    /// one travel conversation. A tag with nothing inside the window is dropped entirely.
    private func matchingTags(
        _ query: String, scopedTo window: ClosedRange<String>?, rows: [ConversationListRow]
    ) async throws -> [TagWithCount] {
        let all = try await composition.runtime.library.allTags()
        let matched = all.filter { $0.name.range(of: query, options: .caseInsensitive) != nil }
        guard window != nil else { return matched }
        var counts: [String: Int] = [:]
        for row in rows {
            for name in row.tags { counts[name.lowercased(), default: 0] += 1 }
        }
        return matched.compactMap { tag in
            guard let count = counts[tag.name.lowercased()], count > 0 else { return nil }
            return TagWithCount(id: tag.id, name: tag.name, count: count)
        }
    }
}

/// Bridges the kit's `SegmentPlaybackController` (which plays one keyed stream) to the
/// screen's `ConversationPlayback`, keyed on the CONVERSATION: its frame source concatenates
/// every member segment, so a conversation that survived three reconnects still plays as one.
@MainActor
private final class ConversationPlaybackEngine: ConversationPlayback {
    let durationMs: Int64
    private let key: String
    private let controller: SegmentPlaybackController

    init(key: String, durationMs: Int64, controller: SegmentPlaybackController) {
        self.key = key
        self.durationMs = durationMs
        self.controller = controller
    }

    deinit { controller.stop() }

    func progress() -> AsyncStream<PlaybackProgress> {
        let updates = controller.stateUpdates()
        return AsyncStream { continuation in
            let task = Task {
                for await state in updates {
                    continuation.yield(
                        PlaybackProgress(
                            playing: state.playing,
                            positionMs: state.positionMs,
                            durationMs: state.durationMs))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func play(fromMs: Int64) {
        let key = key
        let controller = controller
        // `play` reads the frame logs synchronously before it starts decoding; off the main
        // actor, so a long conversation cannot stall the first frame of the UI.
        Task.detached(priority: .userInitiated) {
            controller.seekTo(key, positionMs: fromMs)
            controller.play(key)
        }
    }

    func pause() { controller.pause() }

    func seek(toMs: Int64) { controller.seekTo(key, positionMs: toMs) }

    /// The controller only cycles 1 → 1.5 → 2, so reaching a speed means stepping to it —
    /// bounded by the length of that cycle so an unexpected value can never spin here.
    func setSpeed(_ speed: Double) {
        for _ in 0..<3 {
            if controller.state.speed == Float(speed) { return }
            controller.cycleSpeed()
        }
    }

    func stop() { controller.stop() }
}

// MARK: - ConversationDataSource

extension LiveWorld: ConversationDataSource {
    func display(id: String) async throws -> ConversationDisplay? {
        guard let detail = try await composition.runtime.library.conversation(id: id) else {
            return nil
        }
        let source = detail.row
        let start = Date(timeIntervalSince1970: Double(source.startMs) / 1000)
        let end = Date(timeIntervalSince1970: Double(source.endMs) / 1000)

        let assignments = (try? await composition.people.assignments(forConversation: id)) ?? []
        let tagRows = (try? await composition.tags.tags(forConversation: id)) ?? []
        let followUps = (try? await composition.followUps.list(conversationId: id)) ?? []

        // One off-main pass for every member's sidecar and transcript: an hour-long conversation
        // is megabytes of word-timing JSON, and this used to decode all of it on the main actor
        // on every DB tick the open conversation observed.
        let pieces = detail.pieces
        let memberIds = pieces.map(\.segmentId)
        let metas = await Self.loadMetas(memberIds, files: composition.files)
        let storedTranscripts = await Self.loadTranscripts(memberIds, store: composition.transcripts)
        let identities = try await SpeakerCorrectionStore(db: composition.database)
            .snapshot(segmentIds: memberIds)

        let unknown = await Self.unknownVoiceSpans(in: Set(memberIds), composition: composition)
        let walked = await Self.walkMembers(
            pieces, metas: metas, transcripts: storedTranscripts, assignments: assignments,
            identities: identities, unknownVoices: unknown)
        let marked =
            (try? await MomentStore(db: composition.database).moments(
                fromWallMs: source.startMs, to: max(source.startMs + 1, source.endMs))) ?? []
        let transcript = TranscriptItems.insertingMoments(
            marked, into: walked.transcript, startMs: source.startMs, endMs: max(source.startMs + 1, source.endMs),
            timeZone: walked.zone ?? .current)
        let missingTicks = walked.missingTicks
        let provider = walked.provider
        let transcribedAtMs = walked.transcribedAtMs
        let zone = walked.zone
        // Only a transcript this iPhone made can be a stand-in, and those are the few.
        let queue = composition.queue
        let standInFor =
            walked.provider.map { CloudProvider.named($0) != nil } ?? true
            ? nil : memberIds.lazy.compactMap { (try? queue.load($0))?.standInFor }.first

        // The scrubber measures STORED AUDIO. Using the wall span instead (a 1 hr 4 min
        // conversation holding 33 min of audio) made the player claim time that does not
        // exist, and every position on it was wrong by however much was missing. And it
        // measures the conversation's PIECES: the walk sums each piece's range, which is what
        // `playback(id:)` hands the player frame for frame.
        let duration = walked.mediaMs
        let hasWords = transcript.contains { if case .turn = $0 { return true } else { return false } }
        let aiAvailable = await composition.aiRouter.isAvailable()
        let audioAvailability =
            await composition.coldStorage.availability(segmentIds: memberIds)
        return ConversationDisplay(
            id: id,
            title: source.title ?? (source.isLive ? "Recording now" : "Conversation"),
            metaLine: TimeFmt.conversationMeta(start: start, end: end),
            summary: source.summary,
            tags: tagRows,
            lifecycle: Self.lifecycle(detail, hasWords: hasWords, aiAvailable: aiAvailable),
            player: duration > 0
                ? PlayerDisplay(
                    durationMs: duration,
                    missingTickFractions: missingTicks.map {
                        min(max($0 / Double(duration), 0), 1)
                    }
                ) : nil,
            audioAvailability: audioAvailability,
            transcript: transcript,
            provenance: Self.provenance(
                provider: provider, standInFor: standInFor, atMs: transcribedAtMs),
            followUps: followUps,
            timeZone: zone ?? .current,
            startedAt: start,
            // A live conversation has no end yet; the scrubber says "now" rather than naming the
            // last moment audio happened to arrive.
            endedAt: source.isLive ? nil : end,
            voiceMatches: walked.voiceMatches
        )
    }

    /// Ticks whenever this conversation's own row, members, transcript state, annotation or
    /// follow-ups change — the DB observation that existed all along and nothing subscribed to.
    func updates(conversationId: String) -> AsyncStream<Void> {
        let library = composition.runtime.library
        let moments = MomentStore(db: composition.database)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for await _ in library.observeConversation(id: conversationId) {
                            guard !Task.isCancelled else { return }
                            continuation.yield(())
                        }
                    }
                    group.addTask {
                        do {
                            for try await _ in moments.observe() {
                                guard !Task.isCancelled else { return }
                                continuation.yield(())
                            }
                        } catch {}
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Playback over every PIECE of the conversation, as one continuous stream: each member's
    /// frames sliced to the range the conversation owns, so a segment shared with the
    /// conversation before it starts playing where this one starts — and stops where the next
    /// one begins. `durationMs` is the same sum of ranges `display(id:)` puts on the scrubber.
    func playback(id: String) async throws -> (any ConversationPlayback)? {
        let pieces = await pieces(of: id)
        guard !pieces.isEmpty else { return nil }
        let files = composition.files
        let metas = await Self.loadMetas(pieces.map(\.segmentId), files: files)
        let durationMs = ConversationTimeline(members: pieces, metas: metas).durationMs
        guard durationMs > 0 else { return nil }
        let frameDurations = metas.mapValues { Int64($0.frameDurationMs) }
        return ConversationPlaybackEngine(
            key: id,
            durationMs: durationMs,
            controller: SegmentPlaybackController(
                playerFactory: { AVFoundationPcmPlayer() },
                decoder: SpeexLiveFrameDecoder(),
                // Called on the playback executor, never the main actor: the frame logs of a
                // long conversation are tens of megabytes to walk.
                frameSource: { _ in
                    ConversationAudio.payloads(
                        of: pieces, frameDurationMs: { frameDurations[$0] },
                        readFrames: { files.readFrames($0) })
                }
            ))
    }

    /// Every piece's audio back on the phone, then the waveform cache told: it is keyed on a
    /// frame count that a fetch does not change, and an empty waveform built while the audio
    /// was away would otherwise stand for the recording from then on.
    func fetchAudio(id: String) async throws {
        let cold = composition.coldStorage
        let ids = await pieces(of: id).map(\.segmentId)
        try await cold.fetch(segmentIds: ids)
        for segmentId in ids { await composition.runtime.environment.live.audioRewritten(segmentId) }
    }

    /// The person's own title. One write that also marks the title as theirs
    /// (`AnnotationStore.setUserTitle`), so no later regeneration — the provisional pass while
    /// the conversation is live, the final one, a re-title after its pieces change — replaces
    /// it; then the conversation is donated again THROUGH the enrichment service, which is the
    /// donation that carries the transcript. The direct donation this used to make had none,
    /// and a donation replaces the document: renaming a conversation took its words out of
    /// search.
    func rename(id: String, to title: String) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await composition.annotations.setUserTitle(trimmed, conversationId: id)
        await composition.runtime.enrichment.donate(conversationIds: [id])
    }

    /// Re-run transcription from scratch for every member segment — WHOLE segments, on
    /// purpose. A transcript is one file per segment, so there is no such thing as
    /// re-transcribing a piece; a segment shared with a neighbouring conversation is simply
    /// transcribed again for both, which costs a little and changes nothing about who owns
    /// which part of it.
    func retranscribe(id: String) async throws {
        for piece in await pieces(of: id) {
            await composition.runtime.reprocessSegment(piece.segmentId)
        }
    }

    func transcribeNow(id: String) async throws { try await retranscribe(id: id) }

    func retryNow(id: String) async throws { try await retranscribe(id: id) }

    /// One WAV per piece. The count is returned rather than assumed: a conversation that
    /// survived three reconnects is four files, and the screen used to report "1 file
    /// exported" for all of them.
    ///
    /// Each file holds the conversation's own range of that recording and nothing else —
    /// exporting the members' whole segments handed over the end of the conversation before
    /// and the start of the one after, in a file named as this one's audio.
    func exportAudio(id: String) async throws -> Int {
        let exporter = composition.audioExporter
        var written = 0
        for piece in await pieces(of: id) {
            written += try await exporter.exportSegment(
                piece.segmentId, fromMediaMs: piece.startMediaMs, toMediaMs: piece.endMediaMs
            ).files.count
        }
        return written
    }

    /// Delete with the 5 s undo window. NOTHING is destroyed here — the runtime hides the
    /// conversation and hands back a token; the timer below commits it when the snackbar's
    /// window closes, and `undoDelete` cancels the timer instead.
    func delete(id: String) async throws {
        pendingDeletes[id]?.timer.cancel()
        let token = await composition.runtime.deleteConversation(id: id)
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(DeferredDeleteBuffer.windowMs))
            guard !Task.isCancelled, let self else { return }
            _ = await composition.runtime.commitDelete(token)
            pendingDeletes[id] = nil
        }
        pendingDeletes[id] = (token, timer)
        // The undo buffer is memory-only, so no database observation sees the conversation go.
        composition.history?.pendingDeletesChanged(conversationId: id)
    }

    func undoDelete(id: String) async throws {
        guard let pending = pendingDeletes.removeValue(forKey: id) else { return }
        pending.timer.cancel()
        _ = await composition.runtime.restoreDelete(pending.token)
        composition.history?.pendingDeletesChanged(conversationId: id)
    }

    func toggleFollowUp(id: String) async throws {
        _ = try await composition.followUps.toggle(id: id)
    }

    // --- boundaries (split / join) ---------------------------------------------------------

    /// Where this conversation could be split, and what the person has already decided about
    /// it. The places offered are where talk resumed after a break — a conversation is a range
    /// of each member recording now, so a new one can start between any two turns, and the
    /// joins between recordings (all that could be offered while a conversation was whole
    /// recordings) are no longer special.
    func boundaries(id: String) async throws -> ConversationBoundariesDisplay {
        guard let detail = try? await composition.runtime.library.conversation(id: id),
            let first = detail.pieces.first
        else { return .none }
        let pieces = detail.pieces
        let memberIds = pieces.map(\.segmentId)
        let metas = await Self.loadMetas(memberIds, files: composition.files)
        let turns = await Self.loadTurns(memberIds, store: composition.transcripts)
        let decisions =
            (try? await ConversationBoundaryEdits(database: composition.database).decisions())
            ?? [:]
        let startReason = try? await queries.startReason(ofConversation: id)

        let conversationStartMs = detail.row.startMs
        // Something to join BACK to: an earlier conversation has to exist. Asked of the listing
        // rather than inferred from `startReason` being nil, which is also nil for everything
        // grouped before that column existed and would offer the join on conversations that
        // have nothing behind them.
        let sections = (try? await composition.runtime.library.library()) ?? []
        let hasPrevious = sections.contains { section in
            section.rows.contains { $0.startMs < conversationStartMs }
        }
        let start = ConversationCut(segmentId: first.segmentId, mediaMs: first.startMediaMs ?? 0)
        return ConversationBoundariesDisplay(
            startReason: startReason,
            canJoinWithPrevious: hasPrevious,
            // Seldom true once the grouping has caught up — a joined conversation becomes part
            // of the one before it — but when a join does stand at this conversation's own
            // start the row has to say so, not offer it again.
            isJoinedWithPrevious: decisions[start] == .join,
            points: ConversationSplitPoints.points(
                pieces: pieces, metas: metas, turns: turns,
                conversationStartMs: conversationStartMs),
            joins: ConversationSplitPoints.joins(
                pieces: pieces, metas: metas, turns: turns, decisions: decisions,
                conversationStartMs: conversationStartMs)
        )
    }

    /// Turn timings and text for the split-point list, off the main actor and WITHOUT the
    /// per-word arrays: the sheet needs where each turn starts and its first few words, and
    /// `load` would decode megabytes of word timings to throw them away.
    static func loadTurns(
        _ segmentIds: [String], store: FileTranscriptStore
    ) async -> [String: [Transcription.TranscriptSegment]] {
        await Task.detached(priority: .userInitiated) {
            var loaded: [String: [Transcription.TranscriptSegment]] = [:]
            for id in segmentIds {
                if let turns = store.loadSpeechTimings(id) { loaded[id] = turns }
            }
            return loaded
        }.value
    }

    func split(at cut: ConversationCut) async throws {
        try await ConversationBoundaryEdits(database: composition.database).split(at: cut)
        try await regroupAfterBoundaryChange()
    }

    /// Joins the conversation to the one before it, or clears that join.
    ///
    /// The join is the kit's to write (`ConversationCutStore.joinWithPrevious`), wherever the
    /// conversation starts — inside a segment as often as at the start of one. It records the
    /// whole span the two conversations covered, not just the point between them, which is
    /// what keeps the segmenter from cutting the merged conversation again a few minutes on.
    func setJoinWithPrevious(conversationId: String, on: Bool) async throws {
        let edits = ConversationBoundaryEdits(database: composition.database)
        if on {
            try await edits.joinWithPrevious(conversationId: conversationId)
        } else {
            guard
                let detail = try? await composition.runtime.library.conversation(
                    id: conversationId),
                let first = detail.pieces.first
            else { return }
            try await edits.clearJoin(
                at: ConversationCut(segmentId: first.segmentId, mediaMs: first.startMediaMs ?? 0))
        }
        try await regroupAfterBoundaryChange()
    }

    func separate(at cut: ConversationCut) async throws {
        try await ConversationBoundaryEdits(database: composition.database).clearJoin(at: cut)
        try await regroupAfterBoundaryChange()
    }

    /// Grouping is derived, so a decision only becomes visible once it is recomputed. Doing it
    /// here rather than waiting for the next pipeline pass is the difference between a switch
    /// that works and one that appears to do nothing for a few minutes.
    private func regroupAfterBoundaryChange() async throws {
        try await composition.runtime.enrichment.regroupPass()
    }

    // --- mapping helpers -----------------------------------------------------------------

    /// The one state card the conversation shows. Transcription first (it gates everything
    /// else), then the AI pass — so a conversation always says which kind of work, if any, is
    /// still owed to it, and never claims to be waiting for work that is already done.
    ///
    /// `aiAvailable` separates "AI is working through the backlog" from "AI is off, so there
    /// is genuinely nothing coming" — the distinction Roger could not make from the UI.
    private static func lifecycle(
        _ detail: ConversationDetail, hasWords: Bool, aiAvailable: Bool
    ) -> LifecycleDisplay {
        switch detail.row.lifecycle {
        case .complete:
            guard !detail.row.hasAnnotation else { return .complete }
            // Enrichment writes nothing for a conversation with no words in it; a silent
            // stretch is finished, not pending.
            guard hasWords else { return .complete }
            if detail.row.annotationFinalAttempts >= EnrichmentWorker.maxAttempts {
                return .noSummary(gaveUp: true)
            }
            return aiAvailable ? .summaryComing : .noSummary(gaveUp: false)
        case .capturedWaiting:
            // Members already holding a transcript are not "ahead of" anything.
            let waiting = detail.members.filter {
                !($0.segmentState == .complete || $0.segmentState == .noSpeech)
            }.count
            return .capturedWaiting(
                queueLine: waiting <= 1
                    ? "Next in the queue" : "\(waiting) recordings ahead of this one"
            )
        case .transcribing:
            let done = detail.members.filter {
                $0.segmentState == .complete || $0.segmentState == .noSpeech
            }.count
            let total = max(detail.members.count, 1)
            return .transcribing(
                progress: Double(done) / Double(total),
                line: "Transcribing \(min(done + 1, total)) of \(total)"
            )
        case .failed:
            // WHY it failed is already on the member's task row; it was simply never read.
            // The newest failure wins — a conversation that failed twice is telling you about
            // the attempt that just happened, not the one from yesterday. `.unknown` members
            // are skipped so one uninformative row cannot hide an informative one.
            let failures = detail.members.filter { $0.state == .failed }
            let named = failures.last {
                TranscriptionFailureKind.classify($0.lastError) != .unknown
            }
            guard let named, let message = named.lastError else { return .failed(reason: nil) }
            // The card has one line, so the retry status rides along with the reason; the
            // Diagnostics rows carry it in their own column instead.
            return .failed(
                reason: Copy.TranscriptionFailure.line(
                    TranscriptionFailureKind.classify(message).reason,
                    retrying: named.attempts < TranscriptionQueue.maxAttempts
                )
            )
        }
    }

    private static func provenance(provider: String?, standInFor: String?, atMs: Int64?) -> String? {
        guard let provider, let atMs, atMs > 0 else { return nil }
        let date = Date(timeIntervalSince1970: Double(atMs) / 1000)
        let what: String
        if let cloud = CloudProvider.named(provider) {
            what = "Transcribed with \(cloud.displayName)"
        } else if let held = standInFor.flatMap(CloudProvider.heldAccount) {
            what = Copy.CloudAccount.transcribedHere(insteadOf: held.displayName)
        } else {
            what = Copy.CloudAccount.transcribedHere
        }
        return "\(what) · \(TimeFmt.dayLabel(for: date)) \(TimeFmt.time(date))"
    }
}

// MARK: - AskDataSource

extension LiveWorld: AskDataSource {
    /// Off the main actor: `listSegments()` decodes every sidecar in the spool, and this used to
    /// run as a computed property on every render of the Ask screen — every keystroke in the
    /// composer paid a full directory scan on the main thread.
    func hasContent() async -> Bool {
        let files = composition.files
        return await Task.detached(priority: .userInitiated) { files.hasAnySegment() }.value
    }

    func recentThreads() async throws -> [AskThread] {
        try await composition.runtime.library.recentAskThreads()
    }

    func ask(question: String, thread: AskThread?, scope: AskScope) async throws -> AskEntry {
        let kitScope = scope.kitScope
        let nowMs = composition.clock.nowMs
        let priorTurns = thread?.turns ?? []
        let threadId = thread?.id
        // The spool scan and every transcript decode stay off the main actor: an Everything-scoped
        // question reads the whole archive, and doing that inline froze the UI for the entire
        // load right as the question was sent.
        let files = composition.files
        let allMetas = await Task.detached(priority: .userInitiated) { files.listSegments() }.value
        let metas = segmentsInAskScope(allMetas, scope: kitScope, nowMs: nowMs)
        // A conversation-scoped question narrows to that conversation's PIECES: the range of
        // each member segment it owns. Narrowing to the members alone read the end of the
        // conversation before and the start of the one after as part of this one, and then
        // cited them.
        let scoped: [SegmentMeta]
        var scopedPieces: [String: ConversationMember] = [:]
        if case .conversation(let id, _) = scope {
            for piece in await pieces(of: id) { scopedPieces[piece.segmentId] = piece }
            scoped = allMetas.filter { scopedPieces[$0.segmentId] != nil }
        } else {
            scoped = metas
        }

        // Kept so the stretch cutter below does not decode every one of these a second time.
        // Cut to the piece HERE, once, so everything downstream — the excerpts, the citable
        // stretches, the recall scoring — reads the same text.
        let loaded = Self.cut(
            await Self.loadTranscripts(scoped.map(\.segmentId), store: composition.transcripts),
            to: scopedPieces)
        let voiceIdentity = (try? await SpeakerCorrectionStore(db: composition.database)
            .snapshot(segmentIds: scoped.map(\.segmentId))) ?? .init()
        var voiceLegacy: [SpeakerAssignment] = []
        if case .conversation(let id, _) = scope {
            voiceLegacy = (try? await composition.people.assignments(forConversation: id)) ?? []
        }
        var excerpts: [TranscriptExcerpt] = []
        var gapSummaries: [String: String?] = [:]
        for meta in scoped {
            guard let transcript = loaded[meta.segmentId], !transcript.text.isEmpty
            else { continue }
            // `segmentStartMs`, not `startTimeMs`: the latter is the STREAM's birth, so every
            // mid-stream segment is filed early by `firstSampleIndex` samples — across this
            // library a median of 30 min, p90 6 h 24 m, worst 19 h 33 m, with 502 of 767
            // segments off by over a minute. This is the date Ask puts in front of the model
            // and prints beside the answer, so it was answering "what did I say last night"
            // with material from the wrong evening.
            //
            // For a piece, the wall stretch of the PIECE: a conversation that starts eleven
            // minutes into its first recording happened eleven minutes later than that
            // recording did.
            let (startMs, endMs) = Self.wallExtent(of: scopedPieces[meta.segmentId], meta: meta)
            excerpts.append(
                TranscriptExcerpt(
                    segmentId: meta.segmentId,
                    text: SpeakerAttribution.promptText(transcript: transcript, identity: voiceIdentity,
                        legacyAssignments: voiceLegacy),
                    startTimeMs: startMs,
                    endTimeMs: endMs,
                    // The full recorded date, not just a clock time: these transcripts span
                    // many days, and a bare "9:35 PM" reads as tonight.
                    timeLabel: askWhenLabel(
                        startMs: startMs, endMs: endMs,
                        timeZoneID: meta.recordedTimeZone ?? TimeZone.current.identifier,
                        nowMs: nowMs)
                ))
            gapSummaries[meta.segmentId] = askGapSummary(meta)
        }
        guard !excerpts.isEmpty else {
            return try await save(
                question: question,
                answer: "There is nothing recorded in that window to answer from.",
                citations: [],
                scope: kitScope,
                coverage: nil,
                threadId: threadId,
                nowMs: nowMs
            )
        }

        // Read the whole scope, in the order it happened. Retrieval used to choose twelve
        // segments here; it now only decides what to SACRIFICE if the scope will not fit even
        // as a sweep (`AskCorpusPlanner`), so an answer of "nothing was recorded about that"
        // is backed by having actually read the range.
        let ordered = excerpts.sorted { ($0.startTimeMs ?? 0) < ($1.startTimeMs ?? 0) }
        let budget = await askBudget(
            mode: composition.settings.aiMode, modelId: composition.settings.aiModel)
        let stretches = citableStretches(
            of: ordered.compactMap { excerpt in
                loaded[excerpt.segmentId].map { (excerpt.segmentId, $0) }
            },
            metas: Dictionary(scoped.map { ($0.segmentId, $0) }, uniquingKeysWith: { first, _ in first }),
            pieces: scopedPieces, identity: voiceIdentity, legacyAssignments: voiceLegacy)
        // Which conversation each recording belongs to, in one read: coverage is counted — and
        // told to the model and stored in Recent — in CONVERSATIONS. It used to count recordings
        // and call them conversations ("29 conversations read" for one conversation).
        //
        // Per segment this is coarse on purpose (a shared segment is filed under the
        // conversation that owns its start). A conversation-scoped question is the one place
        // that is plainly wrong — its first segment usually starts in the conversation before —
        // so there every piece is counted as what it is: part of the one being asked about.
        var conversationOf =
            (try? await composition.runtime.library.conversationIdsBySegment()) ?? [:]
        if case .conversation(let id, _) = scope {
            for segmentId in scopedPieces.keys { conversationOf[segmentId] = id }
        }
        // Two signals, one rule: keyword evidence ranks exactly as it always has, and the
        // semantic pass may only rescue a batch keyword could not tell apart from its
        // neighbours (`AskRecallPolicy.keywordFirst`). Nil when the scope will be read whole
        // or swept in full — then there is nothing to rank and nothing is asked of either index.
        let recall = await recallSignals(
            question: question, priorTurns: priorTurns, excerpts: ordered, budget: budget,
            conversationOf: conversationOf)
        let policy = AskRecallPolicy.keywordFirst
        let plan = AskCorpusPlanner.plan(
            stretches: stretches,
            budget: budget,
            relevance: recall?.signals.relevance ?? { _ in .none },
            policy: policy,
            // A recording the grouping has not reached yet counts as its own conversation —
            // never silently merged into another.
            conversationOf: conversationOf.isEmpty ? nil : { conversationOf[$0] })
        if let recall {
            recordRecallExperiment(
                question: question, recall: recall, plan: plan, policy: policy, nowMs: nowMs)
        }

        let whenLabels = Dictionary(
            ordered.map { ($0.segmentId, $0.timeLabel) }, uniquingKeysWith: { first, _ in first })
        // A frozen copy: the map above filled `gapSummaries` as a `var`, and a `@Sendable`
        // function may only capture values that no longer change.
        let frozenGapSummaries = gapSummaries
        @Sendable func render(_ batch: [CitableExcerpt]) -> String {
            composition.askRetriever.formatForPrompt(
                stretches: batch,
                whenLabel: { whenLabels[$0.segmentId] ?? nil },
                gapSummary: { frozenGapSummaries[$0] ?? nil })
        }

        let header = askNowContext(nowMs: nowMs, scopeDescription: kitScope.promptDescription)
        let threadContext = askThreadContext(priorTurns)
        let answer: String
        if plan.isSinglePass {
            var content = header + "\n" + plan.coverage.promptLine
            if let threadContext { content += "\n\n\(threadContext)" }
            content += "\n\nQUESTION: \(question)\n\nTRANSCRIPTS:\n"
                + render(plan.batches.first ?? [])
            answer = try await run(prompt: AiPromptTemplates.ask, content: content)
        } else {
            answer = try await sweep(
                plan: plan, question: question, header: header,
                threadContext: threadContext, render: render)
        }

        // The answer card shows the model's text verbatim, so a chip reading "2" has to be
        // the segment the prompt called [2]. Renumbering by first appearance (what
        // `parseGroundedAnswer` does, for its own re-rendered lines) sent chips to the wrong
        // moment whenever an answer's first citation was not [1].
        return try await save(
            question: question,
            answer: answer,
            citations: renderedAnswerCitations(answer, sources: plan.stretches),
            scope: kitScope,
            coverage: plan.coverage,
            threadId: threadId,
            nowMs: nowMs
        )
    }

    /// Siri's Ask under "Titles and summaries": the same planner, prompt, sweep and Recent as
    /// `ask`, over a corpus of conversation titles, summaries and tags plus the day recaps
    /// (`SummaryAskCorpus`) — never a transcript, which that setting keeps away from Siri.
    func askFromSummaries(question: String, scope: AskScope) async throws -> AskEntry {
        let kitScope = scope.kitScope
        let nowMs = composition.clock.nowMs
        let corpus = await SummaryAskCorpus.load(
            queries: queries, recaps: composition.recapStore, scope: kitScope, nowMs: nowMs)
        guard !corpus.isEmpty else {
            return try await save(
                question: question,
                answer: "There is nothing recorded in that window to answer from.",
                citations: [], scope: kitScope, coverage: nil, threadId: nil, nowMs: nowMs)
        }
        let budget = await askBudget(
            mode: composition.settings.aiMode, modelId: composition.settings.aiModel)
        let plan = AskCorpusPlanner.plan(
            stretches: corpus.stretches, budget: budget, relevance: { _ in .none },
            policy: .keywordFirst, conversationOf: { corpus.conversationOf($0) })
        let header = corpus.header(nowMs: nowMs, scopeDescription: kitScope.promptDescription)
        let retriever = composition.askRetriever
        @Sendable func render(_ batch: [CitableExcerpt]) -> String {
            retriever.formatForPrompt(
                stretches: batch, whenLabel: { corpus.whenLabels[$0.segmentId] },
                gapSummary: { _ in nil })
        }
        let answer: String
        if plan.isSinglePass {
            answer = try await run(
                prompt: AiPromptTemplates.ask,
                content: SummaryAskCorpus.content(
                    header: header, coverageLine: plan.coverage.promptLine, question: question,
                    rendered: render(plan.batches.first ?? [])))
        } else {
            // Labelled for what it is: the sweep would otherwise call these "TRANSCRIPTS".
            answer = try await sweep(
                plan: plan, question: question, header: header, threadContext: nil,
                sourcesLabel: "SUMMARIES", render: render)
        }
        return try await save(
            question: question,
            answer: answer,
            citations: renderedAnswerCitations(answer, sources: plan.stretches)
                .map(corpus.realCitation),
            scope: kitScope,
            coverage: plan.coverage,
            threadId: nil,
            nowMs: nowMs
        )
    }

    private func run(prompt: AiPromptTemplate, content: String) async throws -> String {
        try await composition.aiRouter.run(
            AiRunRequest(
                requestId: UUID().uuidString.lowercased(),
                prompt: prompt,
                transcripts: [TranscriptExcerpt(segmentId: "ask", text: content)]
            )
        ).text
    }

    /// Map-reduce for a range too large to hand a model in one call: read every batch for facts
    /// bearing on the question, then answer from the gathered notes. Slower and dearer than one
    /// call, and the only way an archive-wide question stays *complete* once the archive
    /// outgrows the context window.
    private func sweep(
        plan: AskCorpusPlan,
        question: String,
        header: String,
        threadContext: String?,
        sourcesLabel: String = "TRANSCRIPTS",
        render: @escaping @Sendable ([CitableExcerpt]) -> String
    ) async throws -> String {
        let total = plan.batches.count
        // Bounded concurrency: the batches are independent, but firing a dozen large uploads at
        // once is how a phone on a train gets them all timed out at the same moment.
        var notes = [String?](repeating: nil, count: total)
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var next = 0
            func addTask(_ index: Int) {
                let batch = plan.batches[index]
                group.addTask {
                    var content = header
                    content += "\n\nQUESTION: \(question)"
                    content += "\n\nThis is part \(index + 1) of \(total) of the range."
                    content += "\n\n\(sourcesLabel):\n" + render(batch)
                    let text = try await self.run(
                        prompt: AiPromptTemplates.askSweepFindings, content: content)
                    return (index, text)
                }
            }
            while next < min(Self.sweepConcurrency, total) {
                addTask(next)
                next += 1
            }
            while let (index, text) = try await group.next() {
                notes[index] = text
                if next < total {
                    addTask(next)
                    next += 1
                }
            }
        }

        let gathered = notes.enumerated().compactMap { index, text -> String? in
            guard let text else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // A part with nothing to say contributes nothing but its absence of findings —
            // which is information the synthesis pass does not need spelled out.
            guard !trimmed.isEmpty, !trimmed.uppercased().hasPrefix("NOTHING RELEVANT") else {
                return nil
            }
            return "PART \(index + 1) OF \(total):\n\(trimmed)"
        }
        guard !gathered.isEmpty else {
            return plan.coverage.isComplete
                ? "I read every conversation in that range and found nothing about that."
                : "I could not find anything about that in the part of the range I was able to "
                    + "read."
        }

        var content = header + "\n" + plan.coverage.promptLine
        if let threadContext { content += "\n\n\(threadContext)" }
        content += "\n\nQUESTION: \(question)\n\nGATHERED NOTES:\n"
            + gathered.joined(separator: "\n\n")
        return try await run(prompt: AiPromptTemplates.askSweepAnswer, content: content)
    }

    /// Model calls a sweep keeps in flight at once.
    private static let sweepConcurrency = 3

    /// The budget Ask plans against, sized by the provider that will actually answer.
    ///
    /// The ceiling belongs to the provider (its context window), not to this file: the local
    /// slot reports its own input ceiling (8,000 characters on a 4,096-token model, twice that
    /// on the iOS 27 model), and a remote slot that knows its window in tokens (Apple Private
    /// Cloud Compute) reports it too; OpenAI's window still comes from `AiModels` by model id.
    /// Each falls back to what Ask always assumed when the router cannot say.
    private func askBudget(mode: AiProcessingMode, modelId: String?) async -> AskBudget {
        switch mode {
        case .localOnly, .localFirst:
            let local =
                await composition.aiRouter.localInputChars()
                ?? OnDeviceAiProvider.defaultMaxInputChars
            return AskBudget.forMode(mode, modelId: modelId, onDeviceMaxInputChars: local)
        case .remoteOnly, .remoteFirst:
            if let tokens = await composition.aiRouter.remoteContextTokens() {
                return AskBudget.forContext(tokens: tokens)
            }
            return AskBudget.forMode(mode, modelId: modelId)
        }
    }

    /// Both index passes' findings for one question, plus what the experiment needs after
    /// the plan is made.
    private struct RecallSignals {
        let signals: AskRecallSignals
        /// Conversation id → its in-scope segment ids.
        let members: [String: [String]]
        let semanticRan: Bool
        let ms: Int
    }

    /// Relevance per segment, used ONLY to choose which batches survive when a range is too
    /// large even to sweep. Both indexes key on conversation ids (`conv-<firstMember>`), so
    /// hits are expanded to their member segments before they can match an excerpt —
    /// comparing the two namespaces directly is what silently disabled retrieval entirely.
    ///
    /// The keyword pass is the FTS index, exactly as before; the semantic pass is Core
    /// Spotlight's ranking of the same transcripts, run concurrently when the setting allows
    /// it. Nil when the scope does not overflow the ceiling.
    private func recallSignals(
        question: String,
        priorTurns: [AskEntry],
        excerpts: [TranscriptExcerpt],
        budget: AskBudget,
        conversationOf: [String: String]
    ) async -> RecallSignals? {
        // The scoring only matters when the scope overflows the sweep ceiling; skip both the
        // membership walk and the index round-trips entirely when it plainly does not — which
        // is every ordinary library.
        let totalChars = excerpts.reduce(0) { $0 + $1.text.count }
        guard totalChars > budget.transcriptChars * budget.maxBatches else { return nil }

        // Every conversation that owns ANY part of a recording in scope, in one read. A hit
        // is a conversation; a segment shared by two of them has to be reachable from both, or
        // the conversation that owns only its second half can never rank the recording its
        // words are in. (`conversationOf` names one owner per segment, which is right for
        // counting coverage and wrong for this.)
        let owners = (try? await queries.membersBySegment()) ?? [:]
        var members: [String: [String]] = [:]
        for excerpt in excerpts {
            let owning = owners[excerpt.segmentId]?.map(\.conversationId) ?? []
            let fallback = conversationOf[excerpt.segmentId].map { [$0] } ?? []
            for conversationId in owning.isEmpty ? fallback : owning
            where !(members[conversationId] ?? []).contains(excerpt.segmentId) {
                members[conversationId, default: []].append(excerpt.segmentId)
            }
        }

        let started = ContinuousClock.now
        // Ask for more hits than segments: one index document is a CONVERSATION, which
        // expands to however many member segments it has, and hits outside the scope drop
        // out on resolution rather than shrinking the result.
        let hits = await composition.askRetriever.recall(
            query: askRetrievalQuery(question: question, priorTurns: priorTurns),
            limit: excerpts.count * 2,
            includeSemantic: composition.settings.askSemanticRecallEnabled)
        let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
        return RecallSignals(
            signals: AskRecallSignals.resolve(
                keyword: hits.keyword, semantic: hits.semantic,
                members: members, scope: Set(excerpts.map(\.segmentId))),
            members: members,
            semanticRan: hits.semanticRan,
            ms: ms)
    }

    /// Writes the experiment down: one log line, and the record the Diagnostics screen shows.
    /// Counts only in the log; the record carries the clipped question and no transcript text.
    private func recordRecallExperiment(
        question: String, recall: RecallSignals, plan: AskCorpusPlan,
        policy: AskRecallPolicy, nowMs: Int64
    ) {
        let record = AskRecallExperiment.measure(
            atMs: nowMs,
            question: question,
            signals: recall.signals,
            members: recall.members,
            keptSegmentIds: Set(plan.stretches.map(\.segmentId)),
            plan: plan,
            policy: policy,
            ms: recall.ms,
            semanticRan: recall.semanticRan)
        AppRuntimeLog.shared.record(record.logLine)
        AskRecallLedgerHolder.shared.append(record)
    }

    private func save(
        question: String, answer: String, citations: [AskCitation],
        scope: Intelligence.AskScope, coverage: AskCoverage?, threadId: String?, nowMs: Int64
    ) async throws -> AskEntry {
        try await saveAskAnswer(
            question: question,
            answerText: answer,
            citations: citations,
            scope: scope,
            coverage: coverage,
            history: composition.askHistory,
            threadId: threadId,
            nowMs: nowMs
        )
    }

    func clearHistory() async throws {
        try await composition.askHistory.clear()
    }

    /// Citations name SEGMENTS; the footer wants the conversation they belong to.
    func conversationTitle(citedId: String) -> String? {
        guard let meta = composition.files.readMeta(citedId) else { return nil }
        return segmentTitle(meta, transcriptText: composition.transcripts.load(citedId)?.text)
    }

    /// The batch form, keyed by `AskCitation.momentKey`, with every meta read and transcript
    /// decode off the main actor.
    ///
    /// A title belongs to the cited MOMENT, not the cited segment: a segment usually holds two
    /// conversations, so two citations into one recording can be two different sources. Each
    /// is named for the conversation that owns its moment — that conversation's own title
    /// when it has one, else the opening words of ITS piece of the recording. Titling by
    /// segment labelled a citation with the first words of the conversation before it.
    func citationTitles(for citations: [AskCitation]) async -> [String: String] {
        var unique: [String: AskCitation] = [:]
        for citation in citations { unique[citation.momentKey] = citation }
        guard !unique.isEmpty else { return [:] }
        let metas = await Self.loadMetas(
            Array(Set(unique.values.map(\.segmentId))), files: composition.files)
        // One read for every segment's owners, instead of a query per citation.
        let owners = (try? await queries.membersBySegment()) ?? [:]

        var titles: [String: String] = [:]
        var titleOfConversation: [String: String?] = [:]
        var untitled: [(key: String, meta: SegmentMeta, piece: ConversationMember?)] = []
        for (key, citation) in unique {
            guard let meta = metas[citation.segmentId] else { continue }
            let owner = Self.owner(
                of: Self.citedMediaMs(citation, meta: meta), in: owners[citation.segmentId] ?? [])
            if let owner {
                if titleOfConversation[owner.conversationId] == nil {
                    titleOfConversation[owner.conversationId] =
                        .some(try? await composition.annotations.load(owner.conversationId)?.title)
                }
                if let title = titleOfConversation[owner.conversationId] ?? nil, !title.isEmpty {
                    titles[key] = title
                    continue
                }
            }
            // A recording the grouping has not reached yet has no owner, and is read whole.
            untitled.append((key, meta, owner?.member))
        }
        guard !untitled.isEmpty else { return titles }

        let store = composition.transcripts
        let pending = untitled
        let snippets = await Task.detached(priority: .userInitiated) {
            var out: [String: String] = [:]
            for item in pending {
                let transcript = store.load(item.meta.segmentId)
                let text = item.piece.map { transcript?.piece($0).text } ?? transcript?.text
                out[item.key] = segmentTitle(item.meta, transcriptText: text)
            }
            return out
        }.value
        return titles.merging(snippets) { title, _ in title }
    }

    /// The piece of a segment that owns a moment of it — the rule
    /// `ConversationQueries.conversationId(ofSegment:atMediaMs:)` applies, over rows already
    /// read: the piece containing the moment, else (a stale offset past every piece) the last.
    nonisolated static func owner(
        of mediaMs: Int64, in pieces: [(conversationId: String, member: ConversationMember)]
    ) -> (conversationId: String, member: ConversationMember)? {
        pieces.first { $0.member.contains(mediaMs: max(mediaMs, 0)) } ?? pieces.last
    }

    /// Where a citation points, on its segment's stored-audio clock — the clock a
    /// conversation's pieces are cut on, so this is what decides WHICH conversation a citation
    /// into a shared segment opens.
    ///
    /// A citation carries wall-clock bounds; with none (older citations, imports) it means the
    /// segment's first instant. The conversion is the one the transcript rows and the missing
    /// ticks use, through the segment's own gap records — and, as there, only where those
    /// records add up. `drafts` (and `TranscriptItems`) leave an inexact segment's offsets on
    /// the media clock rather than acting on the proportional guess, so converting back here
    /// would apply an inverse that was never applied: on the 2026-09-08 backup that is 169
    /// segments and 4,813 turns that move by over a minute, worst 14 h 44 m.
    ///
    /// The anchor is `ConversationGrouper.segmentStartMs`, not `startTimeMs`, for the reason
    /// `SegmentMeta.startWallMs` documents: `startTimeMs` is the STREAM's birth, so for every
    /// mid-stream segment it is early by `firstSampleIndex` samples — a median of 1 h across
    /// this library. Subtracting it from a wall citation put the moment past the end of the
    /// span and pinned every target at the segment's last sample.
    nonisolated static func citedMediaMs(_ citation: AskCitation, meta: SegmentMeta) -> Int64 {
        mediaMs(ofWallMs: citation.startMs, meta: meta)
    }

    /// A wall-clock instant inside a segment, on the segment's stored-audio clock: the
    /// conversion `citedMediaMs` documents, for anything that names a moment by the time it
    /// happened (a citation's start, a moment History opens). Nil is the segment's first
    /// instant; a time outside the segment clamps to its nearer edge.
    nonisolated static func mediaMs(ofWallMs wallMs: Int64?, meta: SegmentMeta) -> Int64 {
        let segmentStartMs = ConversationGrouper.segmentStartMs(meta)
        let clock = SegmentMediaClock(meta)
        let into = min(max((wallMs ?? segmentStartMs) - segmentStartMs, 0), clock.wallSpanMs)
        return clock.isExact ? clock.media(fromWall: into) : min(into, clock.mediaSpanMs)
    }

    /// A conversation's transcripts cut into citable stretches, in recording order and
    /// numbered once. Provider spans give the boundaries, so every stretch starts where
    /// someone started speaking — and only the conversation's own pieces are cut up, so a
    /// note can never cite the conversation that shares its first or last recording.
    func citableStretches(of pieces: [ConversationMember]) async -> [CitableExcerpt] {
        let segmentIds = pieces.map(\.segmentId)
        let owned = Dictionary(
            pieces.map { ($0.segmentId, $0) }, uniquingKeysWith: { first, _ in first })
        let transcripts = Self.cut(
            await Self.loadTranscripts(segmentIds, store: composition.transcripts), to: owned)
        let metas = await Self.loadMetas(segmentIds, files: composition.files)
        let identity = (try? await SpeakerCorrectionStore(db: composition.database).snapshot(segmentIds: segmentIds)) ?? .init()
        return citableStretches(
            of: segmentIds.compactMap { id in transcripts[id].map { (id, $0) } }, metas: metas,
            pieces: owned, identity: identity)
    }

    /// The same, for a caller that has already read these transcripts and metas. Ask reads every
    /// transcript in scope to build its excerpts and would otherwise decode all of them a
    /// second time here — which, on an "Everything" question over a few hundred recordings, is
    /// tens of megabytes of JSON parsed twice for one question.
    ///
    /// `transcripts` are ALREADY cut to `pieces` where a segment has one (`cut(_:to:)`); the
    /// pieces are passed again only so a transcript with no timings is stretched over its
    /// piece rather than its whole segment.
    func citableStretches(
        of transcripts: [(segmentId: String, transcript: SegmentTranscript)],
        metas: [String: SegmentMeta],
        pieces: [String: ConversationMember] = [:],
        identity: SpeakerIdentitySnapshot = .init(), legacyAssignments: [SpeakerAssignment] = []
    ) -> [CitableExcerpt] {
        CitableExcerpts.numbered(
            CitableExcerpts.coalesced(
                transcripts.flatMap {
                    drafts(
                        of: $0.segmentId, transcript: $0.transcript, meta: metas[$0.segmentId],
                        piece: pieces[$0.segmentId], identity: identity, legacyAssignments: legacyAssignments)
                }))
    }

    /// Each transcript cut to the piece of its segment named in `pieces`; a segment with no
    /// piece named is read whole (a date-scoped question reads recordings, not conversations).
    nonisolated static func cut(
        _ transcripts: [String: SegmentTranscript], to pieces: [String: ConversationMember]
    ) -> [String: SegmentTranscript] {
        guard !pieces.isEmpty else { return transcripts }
        var out = transcripts
        for (segmentId, piece) in pieces {
            if let transcript = transcripts[segmentId] { out[segmentId] = transcript.piece(piece) }
        }
        return out
    }

    /// The wall-clock stretch a piece of a segment covers — the whole segment's for no piece.
    /// Converted the way every other media offset is: through the gap records where they add
    /// up, and as a plain offset where they do not (see `drafts`).
    nonisolated static func wallExtent(
        of piece: ConversationMember?, meta: SegmentMeta
    ) -> (Int64, Int64) {
        let startMs = ConversationGrouper.segmentStartMs(meta)
        guard let piece, !piece.isWhole else { return (startMs, startMs + segmentDurationMs(meta)) }
        let clock = SegmentMediaClock(meta)
        let range = piece.mediaRange(mediaSpanMs: clock.mediaSpanMs)
        func wall(_ mediaMs: Int64) -> Int64 {
            clock.isExact ? clock.wall(fromMedia: mediaMs) : min(mediaMs, clock.wallSpanMs)
        }
        let lower = piece.startMediaMs == nil ? 0 : wall(range.lowerBound)
        let upper = piece.endMediaMs == nil ? clock.wallSpanMs : wall(range.upperBound)
        return (startMs + lower, startMs + max(upper, lower))
    }

    private func drafts(
        of segmentId: String, transcript: SegmentTranscript, meta: SegmentMeta?,
        piece: ConversationMember? = nil, identity: SpeakerIdentitySnapshot = .init(),
        legacyAssignments: [SpeakerAssignment] = []
    ) -> [CitableExcerptDraft] {
        guard !transcript.text.isEmpty, let meta else { return [] }
        // Ask's citable excerpts were the last model input still reading raw transcript text,
        // so a conversation whose transcriber looped could be cited hundreds of times on the
        // same fabricated sentence. Same collapse every other AI surface gets, via one seam in
        // `EnrichmentService`; this path builds its own excerpts and needed it explicitly.
        let transcript = transcript.withLoopedArtefactsCollapsed()
        guard !transcript.text.isEmpty else { return [] }
        // An excerpt's stamp is `segmentStartMs + span.startMs`, so BOTH halves have to be the
        // wall clock or the sum is meaningless. Neither was.
        //
        //  - `startTimeMs` is the STREAM's birth, not this segment's; `startWallMs` (which
        //    `segmentStartMs` returns) adds `firstSampleIndex` and clamps to `receivedAtMs`.
        //    Across this library the two differ by a median of 1 h.
        //  - the provider's span offsets count STORED audio, so they have to come back through
        //    the segment's gap records before they can be added to a wall anchor. Watch-side
        //    silence suppression (PebbleOS a47acac74) withholds 4.1-13.8% of airtime, and on
        //    the real library reading those offsets as wall time puts the last excerpt of a
        //    segment a median of 7.5 s early in the default mode, p90 1 m 07 s, worst 21.8 min.
        //
        // These stamps are what Ask shows beside a citation and what `citationTarget` turns
        // back into a scrubber position, so the error was visible twice: the wrong time printed
        // and the wrong moment played.
        //
        // ONLY WHERE THE RECORDS SUPPORT IT. When a segment's gaps do not account for the
        // difference between its stored audio and its elapsed wall time, `SegmentMediaClock`
        // falls back to a proportional guess, and converting on a guess re-inflates exactly the
        // phantom durations the honest-extent work removed. Measured on the 2026-09-08 backup:
        // 169 of the transcribed segments are inexact, and stretching their 14,272 turns
        // proportionally moves 4,813 of them by over a minute — the worst from 14 m 43 s to
        // 14 h 59 m. `TranscriptItems` and `ConversationBoundaryDetector.spokenRuns` both
        // decline the same way, and all three must agree or the transcript screen, the split
        // and the citation describe different recordings.
        //
        // The rule itself is `SegmentMediaClock.wallOffset(ofMedia:)`, shared with all of them.
        let clock = SegmentMediaClock(meta)
        let startMs = ConversationGrouper.segmentStartMs(meta)
        // `segmentStartMs` stays the SEGMENT's: it is the anchor the span offsets are added
        // to, and those are offsets into the segment whichever piece they were cut for. Only
        // the end differs for a piece — it is what a transcript with no timings at all is
        // stretched to, and such a transcript goes, whole, to the piece that starts its
        // segment (`SegmentTranscript.piece`), which ends where that piece does.
        let endMs =
            piece.map { Self.wallExtent(of: $0, meta: meta).1 } ?? (startMs + clock.wallSpanMs)
        return CitableExcerpts.split(
            segmentId: segmentId,
            segmentStartMs: startMs,
            segmentEndMs: endMs,
            spans: SpeakerAttribution.attributedTurns(transcript: transcript, segmentId: segmentId,
                identity: identity, legacyAssignments: legacyAssignments).map {
                TranscriptSpan(
                    text: SpeakerAttribution.promptLine($0),
                    startMs: clock.wallOffset(ofMedia: $0.startMs),
                    endMs: clock.wallOffset(ofMedia: max($0.endMs, $0.startMs)))
            },
            wholeText: transcript.text)
    }

    /// Resolve a citation all the way to something the UI can act on: which conversation owns
    /// the cited MOMENT, where that moment sits on the conversation's scrubber, and when it
    /// was recorded.
    ///
    /// The moment, not the segment: a segment usually holds the end of one conversation and
    /// the start of the next, so "the conversation of the cited segment" opened the earlier of
    /// the two for every citation into the later one — the right recording, the wrong
    /// conversation, and a scrubber position counted through audio that conversation does not
    /// own.
    func citationTarget(for citation: AskCitation) async -> CitationTarget? {
        let files = composition.files
        guard
            let cited = await Self.citedPosition(
                of: citation, queries: queries,
                loadMetas: { await Self.loadMetas($0, files: files) })
        else { return nil }
        // Same anchor as everything else that says when a recording happened (see
        // `SegmentMeta.startWallMs`): `startTimeMs` is the stream's birth and files a
        // mid-stream segment a median of 1 h early.
        let startedAtMs =
            citation.startMs ?? cited.meta.map { ConversationGrouper.segmentStartMs($0) }
        return CitationTarget(
            conversationId: cited.detail.row.id,
            conversationTitle: cited.detail.row.title ?? "Conversation",
            focus: TranscriptFocus(
                segmentId: citation.segmentId, startMs: citation.startMs, endMs: citation.endMs),
            mediaOffsetMs: cited.mediaOffsetMs,
            startedAt: startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        )
    }

    /// What a citation resolves to: the conversation that owns the cited moment, and where
    /// that moment is on its scrubber.
    struct CitedPosition {
        var detail: ConversationDetail
        /// Nil when the conversation's piece of the cited segment holds no stored audio —
        /// which is also when there is nothing to play.
        var mediaOffsetMs: Int64?
        /// The cited segment's sidecar; nil once retention has taken it.
        var meta: SegmentMeta?
    }

    /// The hop itself, over nothing but the database and the sidecars, so it can be pinned
    /// without a composition root: the cited wall time onto the segment's stored-audio clock
    /// (`citedMediaMs`), the conversation that owns that moment, and the moment's place on
    /// that conversation's PIECES laid end to end (the same accumulation `display(id:)`
    /// walks) — the earlier pieces' lengths, plus how far into its own piece it is.
    static func citedPosition(
        of citation: AskCitation,
        queries: ConversationQueries,
        loadMetas: ([String]) async -> [String: SegmentMeta]
    ) async -> CitedPosition? {
        await position(
            ofSegment: citation.segmentId, atWallMs: citation.startMs, queries: queries,
            loadMetas: loadMetas)
    }

    /// A wall-clock moment of one segment resolved to a conversation and a scrubber position —
    /// the one hop citations (`citedPosition`) and History's moments (`momentTarget`) share, so
    /// the two can never land in different conversations or at different places for the same
    /// instant.
    ///
    /// `conversationId` nil asks the grouping which conversation owns the moment
    /// (`conversationId(ofSegment:atMediaMs:)`). A caller that already knows it — a moment
    /// between two recordings of one conversation, clamped to the edge of one of them — names
    /// it, and the position is then that conversation's nearest piece of the segment.
    static func position(
        ofSegment segmentId: String,
        atWallMs wallMs: Int64?,
        in conversationId: String? = nil,
        queries: ConversationQueries,
        loadMetas: ([String]) async -> [String: SegmentMeta]
    ) async -> CitedPosition? {
        let segmentMeta = await loadMetas([segmentId])[segmentId]
        let mediaMs = segmentMeta.map { Self.mediaMs(ofWallMs: wallMs, meta: $0) } ?? 0
        let owner: String?
        if let conversationId {
            owner = conversationId
        } else {
            owner = try? await queries.conversationId(ofSegment: segmentId, atMediaMs: mediaMs)
        }
        guard let owner, let detail = try? await queries.detail(id: owner) else { return nil }
        var metas = await loadMetas(detail.members.map(\.segmentId))
        if let segmentMeta { metas[segmentId] = segmentMeta }
        return CitedPosition(
            detail: detail,
            mediaOffsetMs: ConversationTimeline(members: detail.pieces, metas: metas)
                .offset(segmentId: segmentId, mediaMs: mediaMs),
            meta: segmentMeta)
    }
}

// MARK: - Moments (ConversationDataSource)

extension LiveWorld {
    /// A wall-clock moment resolved the way a citation is — conversation, scrubber position —
    /// but from a TIME rather than a segment id: History knows when a card started, not which
    /// recording it started in. Which recording is `MomentResolver.segment`'s rule; from there
    /// it is `position(ofSegment:atWallMs:)`, the hop citations take: the time onto the
    /// segment's stored-audio clock, the conversation that owns THAT moment of the segment (a
    /// recording usually holds the end of one conversation and the start of the next), and its
    /// place on that conversation's pieces laid end to end (`ConversationTimeline`).
    ///
    /// Reads the spool's in-memory index (no sidecar decoding) and three small queries. Only
    /// grouped recordings are candidates: one the grouper has not filed yet has no conversation
    /// to open, and choosing it would turn a tap near an older recording into nothing.
    func momentTarget(atWallMs wallMs: Int64, inConversation pinned: String?) async
        -> CitationTarget?
    {
        let library = composition.runtime.library
        let queries = self.queries
        guard let owners = try? await queries.membersBySegment() else { return nil }
        // A conversation inside its undo window is gone as far as the person is concerned.
        let hidden = Set(pendingDeletes.keys)
        let spans = Self.momentSpans(
            await composition.store.listSegments(), owners: owners, hiding: hidden, only: pinned)
        // Only needed when the time is between recordings, but one indexed query is cheaper
        // than the branch it would save.
        let instant = wallMs..<(wallMs == .max ? wallMs : wallMs + 1)
        let windows = ((try? await library.conversationRows(overlappingMs: instant)) ?? [])
            .filter { !hidden.contains($0.id) && $0.endMs > $0.startMs }
            .filter { pinned == nil || $0.id == pinned }
            .map { MomentResolver.Window(conversationId: $0.id, range: $0.startMs..<$0.endMs) }
        let files = composition.files
        guard
            let (segment, position) = await Self.momentPosition(
                atWallMs: wallMs, spans: spans, windows: windows, pinnedTo: pinned,
                queries: queries, loadMetas: { await Self.loadMetas($0, files: files) }),
            !hidden.contains(position.detail.row.id)
        else { return nil }
        return CitationTarget(
            conversationId: position.detail.row.id,
            conversationTitle: position.detail.row.title ?? "Conversation",
            focus: .moment(segmentId: segment.segmentId, atWallMs: wallMs),
            mediaOffsetMs: position.mediaOffsetMs,
            startedAt: Date(timeIntervalSince1970: Double(wallMs) / 1000)
        )
    }

    /// The recordings a moment can land in: one span per recording AND conversation holding a
    /// piece of it, so a time between two recordings of one conversation can stay in that
    /// conversation even when a recording it names also holds a piece of another. Recordings
    /// the grouping has not filed, and pieces of `hidden` conversations, are not candidates.
    ///
    /// `only` keeps just that conversation's recordings (a moment pinned to it).
    nonisolated static func momentSpans(
        _ metas: [SegmentMeta],
        owners: [String: [(conversationId: String, member: ConversationMember)]],
        hiding hidden: Set<String> = [],
        only: String? = nil
    ) -> [MomentResolver.Span] {
        metas.flatMap { meta in
            Set((owners[meta.segmentId] ?? []).map(\.conversationId))
                .subtracting(hidden)
                .filter { only == nil || $0 == only }
                .sorted()
                .map { MomentResolver.Span(meta: meta, conversationId: $0) }
        }
    }

    /// Which recording a moment is in (`MomentResolver.segment`), then `position`: inside the
    /// recording the moment itself decides the conversation, because a recording usually holds
    /// the end of one and the start of the next. Between recordings the resolver chose this one
    /// FOR a conversation (the one whose extent holds the time, or the nearest), and the time
    /// clamps to that recording's edge — which, in a shared recording, is that conversation's
    /// piece and not the neighbour's. A moment pinned to a conversation (`pinnedTo`) is placed
    /// on that conversation's pieces wherever it falls — the caller has already kept only its
    /// recordings in `spans`.
    static func momentPosition(
        atWallMs wallMs: Int64,
        spans: [MomentResolver.Span],
        windows: [MomentResolver.Window],
        pinnedTo pinned: String? = nil,
        queries: ConversationQueries,
        loadMetas: ([String]) async -> [String: SegmentMeta]
    ) async -> (segment: MomentResolver.Span, position: CitedPosition)? {
        guard let segment = MomentResolver.segment(atWallMs: wallMs, in: spans, windows: windows),
            let position = await position(
                ofSegment: segment.segmentId, atWallMs: wallMs,
                in: pinned ?? (segment.contains(wallMs) ? nil : segment.conversationId),
                queries: queries, loadMetas: loadMetas)
        else { return nil }
        return (segment, position)
    }
}

// MARK: - NotesDataSource

extension LiveWorld: NotesDataSource {
    func notes(conversationId: String) async throws -> [NoteDisplay] {
        let stored = try await composition.notes.list(conversationId: conversationId)
        let title = await self.title(of: conversationId) ?? "Conversation"
        return stored.map { display($0, conversationTitle: title) }
    }

    func note(id: String) async throws -> NoteDisplay? {
        guard let stored = try await composition.notes.get(id: id) else { return nil }
        let title = await self.title(of: stored.conversationId) ?? "Conversation"
        return display(stored, conversationTitle: title)
    }

    func templates() async throws -> [NoteTemplate] {
        let custom = try await composition.customTemplates.list()
        return NoteTemplate.builtIns
            + custom.map {
                NoteTemplate(id: $0.id, title: $0.title, isCustom: true, prompt: $0.prompt)
            }
    }

    func generate(
        conversationId: String, template: NoteTemplate, customPrompt: String?
    ) async throws -> NoteDisplay {
        let produced = try await produce(
            conversationId: conversationId, template: template, customPrompt: customPrompt)
        let stored = try await composition.notes.create(
            conversationId: conversationId,
            templateId: template.id,
            title: template.title,
            body: produced.body,
            citationsJson: produced.citationsJson,
            provider: produced.provider,
            model: produced.model,
            nowMs: composition.clock.nowMs
        )
        try? await composition.donator.donateNote(
            id: stored.id, title: stored.title, body: stored.body,
            createdAtMs: stored.createdAtMs
        )
        let title = await self.title(of: conversationId) ?? "Conversation"
        return display(stored, conversationTitle: title)
    }

    /// One model run over a conversation's transcripts. Split out from `generate` so
    /// `regenerate` can write the result back onto the EXISTING note instead of creating a
    /// second one and deleting the first.
    private struct ProducedNote {
        var body: String
        var citationsJson: String
        var provider: String?
        var model: String?
    }

    private func produce(
        conversationId: String, template: NoteTemplate, customPrompt: String?
    ) async throws -> ProducedNote {
        // The conversation's PIECES: a note is written from what was said in this
        // conversation, and its first and last recordings usually also hold the ones either
        // side of it.
        let pieces = await pieces(of: conversationId)
        let segmentIds = pieces.map(\.segmentId)
        let owned = Dictionary(
            pieces.map { ($0.segmentId, $0) }, uniquingKeysWith: { first, _ in first })
        let prompt = Self.prompt(for: template, customPrompt: customPrompt)
        // A citing template numbers STRETCHES — a paragraph of speech each, not whole
        // recordings. That is what makes a chip land on the lines the point came from and the
        // player start there; numbering by member sent every citation to the top of a
        // twenty-minute segment.
        let stretches = prompt.citesSources ? await citableStretches(of: pieces) : []
        // Off-main for the same reason as `ask()`: a fallback over a long conversation decodes
        // every member transcript, and "Generate note" should not freeze the screen doing it.
        let fallbackTranscripts = stretches.isEmpty
            ? Self.cut(
                await Self.loadTranscripts(segmentIds, store: composition.transcripts), to: owned)
            : [:]
        let fallbackMetas = stretches.isEmpty
            ? await Self.loadMetas(segmentIds, files: composition.files) : [:]
        let excerpts =
            stretches.isEmpty
            ? segmentIds.compactMap { segmentId -> TranscriptExcerpt? in
                guard let transcript = fallbackTranscripts[segmentId],
                    !transcript.text.isEmpty
                else { return nil }
                let meta = fallbackMetas[segmentId]
                // `segmentStartMs` (= `startWallMs`), not the raw field: `startTimeMs` anchors
                // sample index 0 of the STREAM, so a rotation successor or a reattach carries
                // the stream's birth clock. Over the 2026-09-08 backup that is a different
                // instant for 602 of 774 segments, 594 of them by more than a minute (median
                // 1 h 59 m, worst 24 h 21 m). This is the clock time printed into the note
                // prompt, so the model was told a morning conversation happened the night
                // before — the citing branch below has used the right anchor since
                // `citableStretches`; only this no-stretches fallback was left behind.
                //
                // And the PIECE's start, for the same reason: a conversation that begins
                // eleven minutes into its first recording began eleven minutes later.
                let startMs = meta.map { Self.wallExtent(of: owned[segmentId], meta: $0).0 }
                return TranscriptExcerpt(
                    segmentId: segmentId,
                    text: transcript.text,
                    startTimeMs: startMs,
                    timeLabel: startMs.map {
                        TimeFmt.time(Date(timeIntervalSince1970: Double($0) / 1000))
                    }
                )
            }
            : stretches.map { stretch in
                TranscriptExcerpt(
                    segmentId: stretch.segmentId,
                    text: stretch.text,
                    startTimeMs: stretch.startMs,
                    endTimeMs: stretch.endMs,
                    timeLabel: TimeFmt.time(
                        Date(timeIntervalSince1970: Double(stretch.startMs) / 1000)),
                    citationNumber: stretch.number
                )
            }
        // A conversation with nothing transcribed yet is a CRASH without this. `AiRunRequest.init`
        // asserts `!transcripts.isEmpty` — a `precondition`, so it traps in release too — and
        // "Notes" is reachable from any conversation, including one recorded a minute ago whose
        // transcription is still queued or has failed. The dock already has a sentence for this
        // exact situation ("There is no transcript for this conversation yet"), keyed off
        // `fileNoSuchFile`; it just had no way to be thrown.
        guard !excerpts.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        let result = try await composition.aiRouter.run(
            AiRunRequest(
                requestId: UUID().uuidString.lowercased(),
                prompt: prompt,
                transcripts: excerpts
            )
        )
        // The note is rendered verbatim, so the chips carry the model's OWN numbers.
        let citations = renderedAnswerCitations(result.text, sources: stretches)
        return ProducedNote(
            body: result.text,
            citationsJson: Self.citationsJson(citations),
            provider: result.providerId,
            model: result.modelUsed
        )
    }

    /// Rewrites the note IN PLACE. The screen that asked for this is addressing the note by its
    /// route id, so a regeneration that minted a new id (and deleted the old row) left that
    /// screen pointing at nothing: Edit → Save silently discarded the user's text and the note
    /// appeared to vanish, and Delete Note deleted an already-dead row while the regenerated
    /// note stayed in the library.
    func regenerate(noteId: String) async throws -> NoteDisplay {
        guard let existing = try await composition.notes.get(id: noteId) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let templates = try await templates()
        let template =
            templates.first { $0.id == existing.templateId }
            ?? NoteTemplate(id: existing.templateId, title: existing.title)
        let produced = try await produce(
            conversationId: existing.conversationId, template: template,
            customPrompt: template.prompt
        )
        let nowMs = composition.clock.nowMs
        try await composition.notes.replaceContent(
            id: noteId,
            title: existing.title,
            body: produced.body,
            citationsJson: produced.citationsJson,
            provider: produced.provider,
            model: produced.model,
            nowMs: nowMs
        )
        guard let stored = try await composition.notes.get(id: noteId) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try? await composition.donator.donateNote(
            id: stored.id, title: stored.title, body: stored.body,
            createdAtMs: stored.createdAtMs
        )
        let title = await self.title(of: existing.conversationId) ?? "Conversation"
        return display(stored, conversationTitle: title)
    }

    func saveEdit(noteId: String, title: String, body: String) async throws {
        try await composition.notes.update(
            id: noteId, title: title, body: body, nowMs: composition.clock.nowMs
        )
    }

    func saveTemplate(title: String, prompt: String) async throws {
        _ = try await composition.customTemplates.add(title: title, prompt: prompt)
    }

    func deleteTemplate(id: String) async throws {
        try await composition.customTemplates.delete(id: id)
    }

    func deleteNote(id: String) async throws {
        try await composition.notes.delete(id: id)
        try? await composition.donator.remove(id: id, kind: .note)
    }

    private static func prompt(
        for template: NoteTemplate, customPrompt: String?
    ) -> AiPromptTemplate {
        if let customPrompt, !customPrompt.isEmpty { return AiPromptTemplates.custom(customPrompt) }
        if let stored = template.prompt, !stored.isEmpty {
            return AiPromptTemplates.custom(stored)
        }
        return AiPromptTemplates.builtIn.first { $0.id == template.id }
            ?? AiPromptTemplates.meetingNotes
    }

    static func citationsJson(_ citations: [AskCitation]) -> String {
        guard let data = try? JSONEncoder().encode(citations) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    private func display(_ note: Note, conversationTitle: String) -> NoteDisplay {
        let created = Date(timeIntervalSince1970: Double(note.createdAtMs) / 1000)
        let citations =
            (try? JSONDecoder().decode([AskCitation].self, from: Data(note.citationsJson.utf8)))
            ?? []
        return NoteDisplay(
            id: note.id,
            conversationId: note.conversationId,
            conversationTitle: conversationTitle,
            title: note.title,
            // The model that wrote it, by what it recorded — see `AiModels.displayName`.
            // `byId` named every note the phone or Apple's cloud wrote "GPT-5.6 Luna".
            provenance: LiveTodayDataSource.generatedLine(
                at: created,
                model: AiModels.displayName(modelUsed: note.model, providerId: note.provider),
                from: "from this conversation"),
            body: note.body,
            momentsLabel: Self.momentsLabel(
                citations,
                startedAt: { [files = composition.files] segmentId in
                    // The footer under a saved note names the clock times its citations point
                    // at, so it has to use the SAME anchor `citationTarget` opens the player
                    // with (`segmentStartMs`/`startWallMs`). On the raw `startTimeMs` the
                    // footer and the player disagreed for 602 of the backup's 774 segments —
                    // "2 moments · 9:36 PM, 9:51 PM" under a note whose taps land hours away.
                    files.readMeta(segmentId).map {
                        Date(
                            timeIntervalSince1970:
                                Double(ConversationGrouper.segmentStartMs($0)) / 1000)
                    }
                }),
            citations: citations
        )
    }

    /// "2 moments · 9:36 PM, 9:51 PM" — the cited segments, in time order.
    ///
    /// This was `momentsLabel: ""` at the one live construction while `MockWorld` built the real
    /// line, so the footer under every saved note was blank on a real phone and populated in
    /// every artboard. Empty when nothing is cited, or when retention has taken the segments the
    /// citations name — a moment we can no longer place is not one to invent a time for.
    static func momentsLabel(
        _ citations: [AskCitation], startedAt: (String) -> Date?
    ) -> String {
        let times = Set(citations.map(\.segmentId))
            .compactMap(startedAt)
            .sorted()
        guard !times.isEmpty else { return "" }
        return Copy.Ask.moments(times.map(TimeFmt.time), naming: 3)
    }
}

// MARK: - TagEditorDataSource

extension LiveWorld: TagEditorDataSource {
    func tags(forConversation id: String) async throws -> [ConversationTag] {
        try await composition.tags.tags(forConversation: id)
    }

    func suggestions(forConversation id: String) async throws -> [String] {
        try await composition.tags.suggestions(forConversation: id).map(\.name)
    }

    func addTag(conversationId: String, name: String) async throws {
        _ = try await composition.tags.addTag(
            conversationId: conversationId, name: name, source: "user"
        )
        await reindex([conversationId])
    }

    func removeTag(conversationId: String, tagId: String) async throws {
        try await composition.tags.removeTag(conversationId: conversationId, tagId: tagId)
        await reindex([conversationId])
    }

    /// Q10: renaming a tag renames it EVERYWHERE (and merges into an existing name).
    func renameTag(tagId: String, to newName: String) async throws {
        // Read before the rename: a merge deletes this tag id.
        let carrying = (try? await composition.tags.conversationIds(taggedWith: tagId)) ?? []
        try await composition.tags.renameTag(tagId: tagId, to: newName)
        await reindex(carrying)
    }

    /// Tags and speaker names are part of what Siri and Spotlight find a conversation by, so
    /// an edit is donated again — through enrichment, the donation that carries the transcript.
    /// Not awaited: the edit is done when the row is written, and the sheet should not wait on
    /// an index. A re-donation that changes nothing in the index costs nothing
    /// (`SpotlightIndexGate`).
    fileprivate func reindex(_ conversationIds: [String]) async {
        guard !conversationIds.isEmpty else { return }
        let enrichment = composition.runtime.enrichment
        Task.detached(priority: .utility) {
            await enrichment.donate(conversationIds: conversationIds)
        }
    }
}

// MARK: - PeopleDataSource

extension LiveWorld: PeopleDataSource {
    func people() async throws -> [Person] {
        try await composition.people.listPeople().map(\.person)
    }

    func createPerson(name: String) async throws -> Person {
        try await composition.people.createPerson(name: name)
    }

    func assignPassage(_ turn: TranscriptTurn, personId: String?, makeCurrentUser: Bool) async throws {
        guard turn.canIdentifyPassage, let start = turn.sourceStartMs, let end = turn.sourceEndMs else {
            throw SpeakerEditorError.timingUnavailable
        }
        let store = SpeakerCorrectionStore(db: composition.database)
        var affected = try await store.affectedConversationIds(
            segmentId: turn.segmentId, startMediaMs: start, endMediaMs: end)
        if makeCurrentUser {
            let old = try await composition.people.currentUserPersonId()
            for id in Set([old, personId].compactMap { $0 }) {
                affected += try await composition.people.conversationIds(assignedTo: id)
            }
        }
        try await store.set(segmentId: turn.segmentId, startMediaMs: start, endMediaMs: end,
                            personId: personId, makeCurrentUser: makeCurrentUser)
        await reindex(Array(Set(affected)))
    }

    func assignCurrentUserPassage(_ turn: TranscriptTurn, displayName: String) async throws -> Person {
        guard turn.canIdentifyPassage, let start = turn.sourceStartMs, let end = turn.sourceEndMs else {
            throw SpeakerEditorError.timingUnavailable
        }
        let store = SpeakerCorrectionStore(db: composition.database)
        var affected = try await store.affectedConversationIds(segmentId: turn.segmentId, startMediaMs: start, endMediaMs: end)
        if let old = try await composition.people.currentUserPersonId() {
            affected += try await composition.people.conversationIds(assignedTo: old)
        }
        let person = try await store.assignCurrentUser(segmentId: turn.segmentId, startMediaMs: start,
                                                       endMediaMs: end, displayName: displayName)
        affected += try await composition.people.conversationIds(assignedTo: person.id)
        await reindex(Array(Set(affected)))
        return person
    }

    func assignedPerson(conversationId: String, turn: TranscriptTurn) async throws -> Person? {
        if let start = turn.sourceStartMs, let end = turn.sourceEndMs {
            let snapshot = try await SpeakerCorrectionStore(db: composition.database)
                .snapshot(segmentIds: [turn.segmentId])
            let assignments = try await composition.people.assignments(forConversation: conversationId)
            return snapshot.resolvedIdentity(segmentId: turn.segmentId, startMediaMs: start, endMediaMs: end,
                speaker: SpeakerKey(stored: turn.speakerLabel)?.label ?? turn.speakerLabel,
                legacyAssignments: assignments)?.person
        }
        return try await assignedPerson(conversationId: conversationId, label: turn.speakerLabel)
    }

    func setCurrentUser(personId: String?) async throws {
        let old = try await composition.people.currentUserPersonId()
        var affected: [String] = []
        for id in Set([old, personId].compactMap { $0 }) {
            affected += try await composition.people.conversationIds(assignedTo: id)
        }
        try await composition.people.setCurrentUser(personId: personId)
        await reindex(Array(Set(affected)))
    }

    func assign(conversationId: String, label: String, personName: String) async throws {
        let trimmed = personName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let existing = try await composition.people.listPeople().map(\.person)
        let person: Person
        if let match = existing.first(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            person = match
        } else {
            person = try await composition.people.createPerson(name: trimmed)
        }
        try await composition.people.assign(
            conversationId: conversationId, label: label, personId: person.id
        )
        await reindex([conversationId])
    }

    func assignedPerson(conversationId: String, label: String) async throws -> Person? {
        let assignments = try await composition.people.assignments(forConversation: conversationId)
        return SpeakerAssignment.match(stored: label, in: assignments)
            .map { Person(id: $0.personId, name: $0.personName, isCurrentUser: $0.isCurrentUser) }
    }

    /// Q17: one row update in `people`, and every conversation assigned to them follows,
    /// because assignments reference the person by id and never copy the name.
    func renamePerson(id: String, to newName: String) async throws {
        let named = (try? await composition.people.conversationIds(assignedTo: id)) ?? []
        try await composition.people.renamePerson(id: id, to: newName)
        await reindex(named)
    }

    func unassign(conversationId: String, label: String) async throws {
        // The row that names this speaker, which for a name given before names were scoped to
        // a segment is the conversation-wide one (`SpeakerKey.lookupOrder`).
        let assignments = try await composition.people.assignments(forConversation: conversationId)
        let stored = SpeakerAssignment.match(stored: label, in: assignments)?.label ?? label
        try await composition.people.unassign(conversationId: conversationId, label: stored)
        await reindex([conversationId])
    }

    func deletePerson(id: String) async throws {
        let named = (try? await composition.people.conversationIds(assignedTo: id)) ?? []
        try await composition.people.deletePerson(id: id)
        await reindex(named)
    }
}

// MARK: - Scope bridging

extension AskScope {
    /// The app's scope vocabulary (which includes conversation scope and arbitrary day counts)
    /// mapped onto the kit's, which only knows logical-day ranges.
    var kitScope: Intelligence.AskScope {
        let zone = TimeZone.current.identifier
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        switch self {
        case .today: return .today
        case .yesterday: return .yesterday
        case .last7Days: return .lastSevenDays
        case .everything: return .everything
        // Its own scope, not "Everything": the prompt says one conversation, and Recent stores
        // what was asked about rather than "Everything · 29 conversations read".
        case .conversation(let id, let title): return .conversation(id: id, title: title)
        case .lastDays(let days):
            let end = LogicalDay.dateKey(forMs: nowMs, timeZoneID: zone)
            let start = LogicalDay.dateKey(
                forMs: nowMs - Int64(max(0, days - 1)) * 86_400_000, timeZoneID: zone)
            return .dateRange(startKey: start, endKey: end)
        case .dateRange(let start, let end):
            return .dateRange(
                startKey: LogicalDay.dateKey(
                    forMs: Int64(start.timeIntervalSince1970 * 1000), timeZoneID: zone),
                endKey: LogicalDay.dateKey(
                    forMs: Int64(end.timeIntervalSince1970 * 1000), timeZoneID: zone)
            )
        }
    }
}


// MARK: - FollowUpsDataSource

/// Its own type rather than another face of `LiveWorld`: follow-ups need `delete(id:)`,
/// `add(...)` and `updates()`, and every one of those already means something else on the
/// conversation seam. One object answering to both would have to spell each of them oddly.
@MainActor
final class LiveFollowUps {
    private let composition: AppComposition
    /// The one `LiveWorld` the rest of the app uses — resolving a citation is its job, and
    /// building a second one per tap would be a second copy of its pending-delete state.
    private let world: LiveWorld

    init(composition: AppComposition, world: LiveWorld) {
        self.composition = composition
        self.world = world
    }

    private func title(of conversationId: String) async -> String? {
        let detail = try? await composition.runtime.library.conversation(id: conversationId)
        return detail?.row.title
    }
}

extension LiveFollowUps: FollowUpsDataSource {
    func items(scope: FollowUpListScope) async throws -> [FollowUpItem] {
        let rows = try await composition.followUps.list(
            scope: scope.storeScope, nowMs: composition.clock.nowMs)
        return await withTitles(rows)
    }

    func item(id: String) async throws -> FollowUpItem? {
        guard let row = try await composition.followUps.load(id: id) else { return nil }
        return await withTitles([row]).first
    }

    /// One conversation lookup per distinct source, not per row: a list of twelve follow-ups
    /// from three conversations is three reads, and a row without a title would otherwise have
    /// to say "Conversation" — which tells the reader nothing about where it came from.
    private func withTitles(_ rows: [FollowUp]) async -> [FollowUpItem] {
        var titles: [String: String] = [:]
        for conversationId in Set(rows.compactMap(\.sourceConversationId)) {
            if let title = await title(of: conversationId) { titles[conversationId] = title }
        }
        return rows.map { row in
            FollowUpItem(
                id: row.id,
                text: row.text,
                done: row.done,
                dueAtMs: row.dueAtMs,
                priority: row.priority,
                quote: row.quote,
                why: row.why,
                origin: row.origin,
                createdAtMs: row.createdAtMs,
                completedAtMs: row.completedAtMs,
                archivedAtMs: row.archivedAtMs,
                snoozedUntilMs: row.snoozedUntilMs,
                sourceConversationId: row.sourceConversationId,
                sourceConversationTitle: row.sourceConversationId.flatMap { titles[$0] },
                sourceSegmentId: row.sourceSegmentId,
                sourceStartMs: row.sourceStartMs,
                sourceEndMs: row.sourceEndMs,
                model: row.model,
                modelName: AiModels.displayName(modelUsed: row.model),
                stage: row.stage,
                decidedAtMs: row.decidedAtMs,
                saidAtMs: row.sourceWall?.startMs,
                appleId: row.appleId)
        }
    }

    func reviewQueue() async throws -> [FollowUpItem] {
        await withTitles(try await composition.followUps.list(scope: .suggested))
    }

    func decided(fromMs: Int64, toMs: Int64) async throws -> [FollowUpItem] {
        await withTitles(try await composition.followUps.decided(fromMs: fromMs, toMs: toMs))
    }

    func items(conversationId: String) async throws -> [FollowUpItem] {
        await withTitles(try await composition.followUps.list(conversationId: conversationId))
    }

    func setStage(id: String, stage: FollowUpStage) async throws {
        try await composition.followUps.setStage(id: id, stage, nowMs: composition.clock.nowMs)
        await redonateFollowUp(id: id)
    }

    func followUpUpdates() -> AsyncStream<Void> {
        let stream = composition.runtime.library.observeOpenFollowUps()
        return AsyncStream { continuation in
            let task = Task {
                for await _ in stream { continuation.yield(()) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @discardableResult
    func add(text: String, dueAtMs: Int64?) async throws -> String {
        let item = try await composition.followUps.add(
            text: text, dueAtMs: dueAtMs, nowMs: composition.clock.nowMs)
        // Findable from the moment it exists. Extraction donates what it writes; a follow-up
        // somebody typed themselves is at least as worth finding.
        try? await composition.donator.donateFollowUp(item)
        return item.id
    }

    func setDone(id: String, done: Bool) async throws {
        try await composition.followUps.setDone(id: id, done, nowMs: composition.clock.nowMs)
        await redonateFollowUp(id: id)
    }

    func setText(id: String, text: String) async throws {
        try await composition.followUps.setText(id: id, text, nowMs: composition.clock.nowMs)
        // Otherwise the old wording is what search keeps finding.
        await redonateFollowUp(id: id)
    }

    func setDue(id: String, dueAtMs: Int64?) async throws {
        try await composition.followUps.setDue(id: id, dueAtMs)
        await redonateFollowUp(id: id)
    }

    func setPriority(id: String, priority: FollowUpPriority) async throws {
        try await composition.followUps.setPriority(id: id, priority)
        await redonateFollowUp(id: id)
    }

    func setReviewDetails(id: String, text: String, dueAtMs: Int64?, priority: FollowUpPriority) async throws {
        try await composition.followUps.setReviewDetails(
            id: id, text: text, dueAtMs: dueAtMs, priority: priority,
            nowMs: composition.clock.nowMs)
        await redonateFollowUp(id: id)
    }

    /// The index document carries done, due and flagged (the entity Siri resolves reads them),
    /// so every change to one of those is donated again, from the row as it now is.
    private func redonateFollowUp(id: String) async {
        guard let row = try? await composition.followUps.load(id: id) else { return }
        try? await composition.donator.donateFollowUp(row)
    }

    func snooze(id: String, untilMs: Int64?) async throws {
        try await composition.followUps.snooze(id: id, until: untilMs)
    }

    func setArchived(id: String, archived: Bool) async throws {
        try await composition.followUps.setArchived(
            id: id, archived, nowMs: composition.clock.nowMs)
    }

    func delete(id: String) async throws {
        try await composition.followUps.delete(id: id)
        // Through the donator, not the raw index: `composition.index` is FTS only, so removing
        // there left the Core Spotlight document behind and the deleted item kept turning up
        // in system search.
        try? await composition.donator.remove(id: id, kind: .followUp)
    }

    func restore(_ item: FollowUpItem) async throws {
        try await composition.followUps.upsertExtracted(
            FollowUp(
                id: item.id, text: item.text, done: item.done,
                sourceConversationId: item.sourceConversationId,
                sourceSegmentId: item.sourceSegmentId, createdAtMs: item.createdAtMs,
                quote: item.quote, why: item.why, dueAtMs: item.dueAtMs,
                priority: item.priority, sourceStartMs: item.sourceStartMs,
                sourceEndMs: item.sourceEndMs, completedAtMs: item.completedAtMs,
                archivedAtMs: item.archivedAtMs, snoozedUntilMs: item.snoozedUntilMs,
                origin: item.origin, model: item.model, stage: item.stage,
                decidedAtMs: item.decidedAtMs))
    }

    /// The recording, cued to the words that created the item.
    ///
    /// The stored offsets are relative to the SEGMENT (that is what the transcriber reports),
    /// while a citation is wall-clock — so the segment's own start is added here. Getting that
    /// wrong opens the recording at the top and quietly looks like the timestamp is broken.
    ///
    /// Both halves of that sum were wrong, in the same direction, and the errors compounded.
    /// The transcriber's offsets count STORED audio, so they have to come back through the
    /// segment's gap records before they mean anything on a wall clock; and `startTimeMs` is
    /// the stream's birth rather than this segment's (median 30 min early over this library).
    /// Watch-side silence suppression (PebbleOS a47acac74) makes the first of those grow from
    /// occasional to routine: 4.1-13.8% of airtime is now withheld, concentrated in the pauses.
    func source(of id: String) async -> CitationTarget? {
        guard let row = try? await composition.followUps.load(id: id),
            let segmentId = row.sourceSegmentId
        else { return nil }
        let meta = composition.files.readMeta(segmentId)
        let clock = meta.map { SegmentMediaClock($0) }
        func wallMs(_ mediaOffsetMs: Int64) -> Int64? {
            guard let meta, let clock else { return nil }
            // And only where the gap records explain the recording. On an inexact segment the
            // clock's fallback is a proportional guess; acting on it here sends the player to a
            // moment nothing was said at (169 segments on the 2026-09-08 backup, 4,813 turns
            // moved by over a minute, worst 14 h 44 m). Left alone, the offset at least sits
            // where the audio does — the same choice `TranscriptItems` and `spokenRuns` make.
            // (`SegmentMediaClock.wallOffset(ofMedia:)` is that rule.) Each half is converted on
            // its own: either can be absent, and this has never reordered them.
            return ConversationGrouper.segmentStartMs(meta)
                + clock.wallOffset(ofMedia: mediaOffsetMs)
        }
        let citation = AskCitation(
            segmentId: segmentId,
            number: 1,
            startMs: row.sourceStartMs.flatMap(wallMs),
            endMs: row.sourceEndMs.flatMap(wallMs))
        return await world.citationTarget(for: citation)
    }

    /// Whether anything is set up to propose follow-ups at all — a local-only mode with no
    /// on-device model available, or remote AI without consent, means the list will stay as
    /// empty as the person left it, and the empty state should say so rather than implying
    /// nothing in their week was worth remembering.
    var automaticProposalsEnabled: Bool {
        switch composition.settings.aiMode {
        case .localOnly:
            // A capability question about THIS device, not a constant. It used to return false
            // everywhere, and that was correct at the time: `OnDeviceAiProvider.run` refused
            // anything tagged `requiresStructuredOutput` before it looked at the model at all.
            // The refusal is now conditional on the model actually lacking guided generation
            // (`OnDeviceStructuredOutput.swift`), so on a device with Apple Intelligence on,
            // local proposals are real — fewer and rougher than the cloud's, which is what
            // `proposalsAreOnDevice` below exists to say out loud, but real. On a device
            // without it, or with it still downloading, the answer is still false and the empty
            // state still says the app is not looking.
            return OnDeviceAiCapability.canProposeFollowUps
        case .remoteOnly, .remoteFirst, .localFirst:
            return composition.settings.hasApiKey(for: .openAi)
        }
    }

    /// True when the proposals on this list were found by the on-device reader rather than the
    /// cloud one. The two are not the same product and the screen must not imply they are:
    /// measured over twenty hand-labelled conversations from this user's own recordings, the
    /// on-device path returned four items where a careful reader finds eight — it misses most
    /// of them, and it never proposes a due date. That is worth having and it is not worth
    /// pretending about; `Copy.LocalFollowUps` is what says so.
    var proposalsAreOnDevice: Bool {
        composition.settings.aiMode == .localOnly && OnDeviceAiCapability.canProposeFollowUps
    }

    private func removeFollowUpFromIndex(id: String) {
        try? composition.index.remove(id: id, kind: .followUp)
    }
}

extension FollowUpListScope {
    /// The screen's vocabulary mapped onto the store's.
    var storeScope: FollowUpScope {
        switch self {
        case .open: return .open
        case .completed: return .completed
        case .archived: return .archived
        }
    }
}
