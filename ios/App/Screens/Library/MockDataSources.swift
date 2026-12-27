import Foundation
import AppDB
import Intelligence
import SegmentStore
import StatusUI

// The mock world behind `AskLibraryDataSources.current` — carries the EXACT sample data from
// the approved artboards (Library / Search / Conversation / AskSheet / TagEditor / NotesView)
// so every screen replicates its mockup until the runtime wiring swaps in DB-backed sources.
//
// Note: `Sources/SearchKit` is still a placeholder, so the snippet builder and quiet/missing
// display logic live here against the plan (TranscriptFormatting behaviors), flagged for
// replacement when the SearchKit port lands.

extension AskLibraryDataSources {
    static func mocks() -> AskLibraryDataSources {
        let world = MockWorld.shared
        return AskLibraryDataSources(
            library: world, search: world, conversations: world, ask: world,
            notes: world, tagEditor: world, people: world, followUps: MockFollowUps(world: world)
        )
    }
}

@MainActor
final class MockWorld {
    static let shared = MockWorld()

    struct MockConversation {
        var id: String
        var title: String
        /// One-line Library row summary.
        var summary: String?
        /// Longer detail-header summary (Conversation artboard); falls back to `summary`.
        var detailSummary: String?
        var start: Date
        var end: Date
        var isLive = false
        var tags: [ConversationTag] = []
        var lifecycle: LifecycleDisplay = .complete
        var transcript: [TranscriptItem] = []
        var player: PlayerDisplay?
        var provenanceProvider: String?
        var provenanceDate: Date?
        var followUpCount = 0
    }

    var conversations: [MockConversation] = []
    /// The mock's override tables: the places the person has split at, the joins they have
    /// taken back (both keyed by `ConversationBoundaryPoint.id`, the position the decision was
    /// made at), and the conversations they have joined backwards. Held so the "Split or join"
    /// sheet is really usable in previews and `-demo-data` rather than rows that spring back.
    var mockSplits: Set<String> = []
    var mockSeparated: Set<String> = []
    var mockJoinedConversations: Set<String> = []
    var followUps: [FollowUp] = []
    var askEntries: [AskEntry] = []
    var noteRecords: [NoteDisplay] = []
    var customTemplates: [NoteTemplate] = []
    var peopleRegistry: [Person] = []
    /// The mock's speaker_assignments table: "conversationId|label" -> person id. It exists so
    /// the mock can answer "is this label assigned, and to whom?" the way the database does —
    /// the mock used to only stamp a name onto the turns, which cannot be undone or renamed.
    var speakerAssignments: [String: String] = [:]
    var speakerCorrections: [SpeakerCorrection] = []
    var currentUserPersonId: String? = "person-roger"
    /// Artboard tag counts ("travel 12 · work 8 · family 5 · dining 3") + suggestion tags.
    var extraTagCounts: [String: Int] = [
        "travel": 12, "work": 8, "family": 5, "dining": 3, "budget": 1, "evening": 1,
    ]
    private var deleted: [(index: Int, conversation: MockConversation)] = []
    private var updateContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]

    func hasContent() async -> Bool { true }

    private init() {
        let cal = Calendar.current
        let now = Date()
        func today(_ hour: Int, _ minute: Int) -> Date {
            cal.date(bySettingHour: hour, minute: minute, second: 0, of: now)!
        }
        func yesterday(_ hour: Int, _ minute: Int) -> Date {
            cal.date(byAdding: .day, value: -1, to: today(hour, minute))!
        }

        func turn(_ id: String, _ label: String, _ name: String, _ role: SpeakerRole, _ text: String)
            -> TranscriptItem
        {
            .turn(TranscriptTurn(id: id, speakerLabel: label, name: name, role: role, text: text))
        }
        /// An unnamed speaker whose voice the demo's "Who is this?" list also holds.
        func recurring(_ item: TranscriptItem) -> TranscriptItem {
            guard case .turn(var turn) = item else { return item }
            turn.unknownVoiceID = "demo-voice-3"
            turn.possibleVoice = PossibleVoice(person: Person(id: "person-dana", name: "Dana"), colorIndex: 1, score: 0.52)
            return .turn(turn)
        }

        // ── Conversations (Library + Conversation artboards) ────────────────
        conversations = [
            MockConversation(
                id: "app-redesign",
                title: "App redesign session",
                start: today(12, 4), end: now,
                isLive: true
            ),
            MockConversation(
                id: "coffee-dana",
                title: "Coffee with Dana",
                summary: "Firmware sideload steps, then weekend plans and the ferry schedule.",
                start: today(9, 12), end: today(9, 36),
                tags: [
                    ConversationTag(id: "tag-travel", name: "travel", source: "ai"),
                    ConversationTag(id: "tag-work", name: "work", source: "ai"),
                ],
                transcript: [
                    turn("cd1", "S1", "Roger", .you,
                         "Before any long travel we should book the ferry and sort the studio dates."),
                    turn("cd2", "S2", "Dana", .other,
                         "Ferry Saturday morning, then — I'll check the studio calendar for Tuesday."),
                    .quiet(TranscriptMarker(id: "cd3", text: Copy.Conversation.quietFor("1 min"))),
                    turn("cd4", "S1", "Roger", .you,
                         "Tuesday works. Walkthrough first, then lunch."),
                ],
                player: PlayerDisplay(durationMs: 24 * 60_000),
                provenanceProvider: "Soniox", provenanceDate: today(9, 37),
                followUpCount: 3
            ),
            MockConversation(
                id: "planning-work",
                title: "Planning the next workday",
                summary: "Deciding to stop for the night and plan more work tomorrow.",
                detailSummary: "Deciding whether to keep working; you settle on planning and "
                    + "finishing more tomorrow. Sending notes and a soup offer come up.",
                start: yesterday(21, 35), end: yesterday(21, 53),
                tags: [
                    ConversationTag(id: "tag-work", name: "work", source: "ai"),
                    ConversationTag(id: "tag-planning", name: "planning", source: "ai"),
                    ConversationTag(id: "tag-money", name: "money", source: "ai"),
                ],
                transcript: [
                    turn("pw1", "S1", "Roger", .you,
                         "I'll send the notes and the extra slide so it can go faster now."),
                    turn("pw2", "S2", "Sam", .other,
                         "Yeah, I'll just — you can rest. Stay here."),
                    turn("pw3", "S1", "Roger", .you,
                         "Right. Okay. All right. See you tomorrow."),
                    .quiet(TranscriptMarker(id: "pw4", text: Copy.Conversation.quietFor("40 sec"))),
                    turn("pw5", "S1", "Roger", .you,
                         "So before you leave — do you want soup for lunchtime?"),
                    .missing(TranscriptMarker(id: "pw6", text: Copy.Conversation.missingMarker("2 sec"))),
                    turn("pw7", "S2", "Sam", .other,
                         "No, I like soup. Okay — it's not too bad."),
                ],
                player: PlayerDisplay(
                    durationMs: 18 * 60_000 + 12_000,
                    initialPositionMs: 4 * 60_000 + 1_000,
                    missingTickFractions: [0.61]
                ),
                provenanceProvider: "Soniox", provenanceDate: yesterday(21, 54)
            ),
            // Transcribed, but AI has not caught up yet — the state a freshly migrated or
            // recovered library sits in for a while. It must not look like a broken row.
            MockConversation(
                id: "awaiting-summary",
                title: "",
                start: yesterday(20, 48), end: yesterday(21, 6),
                lifecycle: .summaryComing,
                transcript: [
                    turn("as1", "S1", "Speaker 1", .unresolved,
                         "The transcript is finished and saved — this is what a durable "
                            + "transcript looks like before AI has written a title for it."),
                    recurring(turn("as2", "S2", "Speaker 2", .unresolved,
                         "Nothing is missing here; the words are final even though nobody has "
                            + "been named yet.")),
                ],
                player: PlayerDisplay(durationMs: 18 * 60_000)
            ),
            MockConversation(
                id: "evening-home",
                title: "Evening at home",
                start: yesterday(19, 2), end: yesterday(20, 42),
                lifecycle: .capturedWaiting(queueLine: Copy.Conversation.queueLine("3rd")),
                player: PlayerDisplay(durationMs: 100 * 60_000)
            ),
            // The worst-case row the artboards never showed: an over-long generated title,
            // a long loss marker, and a summary that fills three lines. Every layout here
            // has to survive this one — the polite artboard data hid a marker that pushed
            // the whole screen wider than the display.
            MockConversation(
                id: "long-day",
                title: "Issues with Apple's AI-powered transcription service, Soniox, and a "
                    + "request for a missing API key",
                summary: "Transcription keeps failing; the API key never arrived.",
                detailSummary: "You worked through repeated failures in the transcription "
                    + "pipeline, compared Apple's on-device service with Soniox, and asked "
                    + "again for the missing API key so the cloud path can be tested.",
                start: today(9, 44), end: today(10, 48),
                tags: [
                    ConversationTag(id: "tag-work", name: "work", source: "ai"),
                    ConversationTag(id: "tag-transcription", name: "transcription", source: "ai"),
                ],
                transcript: [
                    turn("ld1", "S1", "Roger", .you,
                         "Testing one two three, testing one two three."),
                    .quiet(TranscriptMarker(id: "ld2", text: Copy.Conversation.quietFor("1 min"))),
                    turn("ld3", "S1", "Roger", .you,
                         "Let's do the obvious issues first — onboarding never prompted me "
                         + "to turn transcription on."),
                    .missing(
                        TranscriptMarker(
                            id: "ld4",
                            text: "audio interrupted for 12 sec "
                                + "(watch buffer filled while disconnected)")),
                    turn("ld5", "S1", "Roger", .you,
                         "Today's screen showed the recent conversations, and that was "
                         + "helpful."),
                    turn("ld6", "S1", "Roger", .you,
                         "It spun out too much at first — it comes in, explains itself, and "
                         + "then goes all the way back out again."),
                    turn("ld7", "S2", "Dana", .other,
                         "The streaming ones are worse over that router. Try the TV's own "
                         + "apps instead and see whether it holds."),
                    .quiet(TranscriptMarker(id: "ld8",
                                            text: Copy.Conversation.quietFor("4 min"))),
                    turn("ld9", "S1", "Roger", .you,
                         "Right. And for the remote transcription we still need the key — "
                         + "nothing reaches Soniox without it."),
                    turn("ld10", "S2", "Dana", .other,
                         "I'll send it tonight. Then the cloud path can be tested end to "
                         + "end before the next build goes out."),
                    turn("ld11", "S1", "Roger", .you,
                         "Good. Until then everything stays on-device, which is slower but "
                         + "at least it is honest about what it captured."),
                ],
                player: PlayerDisplay(
                    durationMs: 33 * 60_000 + 12_000, missingTickFractions: [0.42]),
                provenanceProvider: "Soniox", provenanceDate: today(10, 49)
            ),
            MockConversation(
                id: "tv-household",
                title: "TV and household plans",
                summary: "Sorting the week — groceries, the broken hallway light, show queue.",
                start: yesterday(18, 10), end: yesterday(18, 41),
                transcript: [
                    turn("tv1", "S1", "Roger", .you,
                         "Groceries Saturday, and the hallway light is broken again — I'll grab a bulb."),
                    turn("tv2", "S2", "Sam", .other,
                         "Add the show queue too. We're two behind on everything."),
                ],
                player: PlayerDisplay(durationMs: 31 * 60_000),
                provenanceProvider: "Soniox", provenanceDate: yesterday(18, 44)
            ),

            // The reminders review's day (`docs/mockups/reminders/reminders-v4.html`): three
            // conversations each leaving one follow-up the app was unsure of. Clear of
            // "long-day" (9:44–10:48), whose middle the History moment test opens.
            MockConversation(
                id: "cabin-catchup",
                title: "Catching up about the cabin",
                summary: "When the lake cabin is free, and who to ask about the dates.",
                start: today(10, 50), end: today(11, 8),
                tags: [ConversationTag(id: "tag-travel", name: "travel", source: "ai")],
                transcript: [
                    turn("vn1", "S1", "Roger", .you,
                         "I should ask his sister when the cabin is actually free."),
                ],
                player: PlayerDisplay(durationMs: 19 * 60_000),
                provenanceProvider: "Soniox", provenanceDate: today(11, 9)
            ),
            MockConversation(
                id: "framer-call",
                title: "Call about the picture frame",
                summary: "Confirming today's picture frame pickup and how to pay.",
                start: today(11, 18), end: today(11, 26),
                transcript: [
                    turn("cc1", "S1", "Roger", .you,
                         "I'll pay the framer when I'm there on the twenty-second."),
                ],
                player: PlayerDisplay(durationMs: 8 * 60_000),
                provenanceProvider: "Soniox", provenanceDate: today(11, 27)
            ),
            MockConversation(
                id: "picnic",
                title: "Planning the picnic",
                summary: "What to bring for the picnic: a plain white tablecloth.",
                start: today(13, 28), end: today(13, 41),
                transcript: [
                    turn("sb1", "S1", "Roger", .you,
                         "Plain white, no print, nothing that shows every crease."),
                ],
                player: PlayerDisplay(durationMs: 13 * 60_000),
                provenanceProvider: "Soniox", provenanceDate: today(13, 42)
            ),
        ]

        // ── Follow-ups ──────────────────────────────────────────────────────
        // The sample exercises every state the list can be in — overdue, due today, due this
        // week, undated, hand-written, ticked, filed away — because a mock that only shows the
        // happy row is a mock that lets an empty section header or a missing strikethrough
        // ship. Same reason `ComponentGallery` renders each component in every state.
        //
        // Times are OFFSETS FROM NOW, never a clock time like "today at 11:15": run the app
        // before 11:15 and that fixture is in the future, and a follow-up completed in the
        // future renders as "Done just now" — which is how this sample first read.
        let day: TimeInterval = 86_400
        let startOfToday = cal.startOfDay(for: now)
        func ago(_ interval: TimeInterval) -> Int64 { ms(now.addingTimeInterval(-interval)) }
        func startOfDay(_ offsetDays: Int) -> Int64 {
            ms(cal.date(byAdding: .day, value: offsetDays, to: startOfToday)!)
        }
        followUps = [
            FollowUp(
                id: "fu-firmware", text: "Send Dana the new firmware build", done: false,
                sourceConversationId: "coffee-dana", sourceSegmentId: "seg-coffee-1",
                createdAtMs: ago(3 * 3_600),
                quote: "I'll get the new build over to Dana before she leaves on Friday.",
                why: "Dana is blocked on it",
                dueAtMs: startOfDay(-1), priority: .high, sourceStartMs: 42_000),
            FollowUp(
                id: "fu-walkthrough", text: "Book the studio walkthrough for Tuesday",
                done: false, sourceConversationId: "coffee-dana",
                sourceSegmentId: "seg-coffee-1", createdAtMs: ago(3 * 3_600 + 60),
                quote: "We should get the walkthrough booked for Tuesday.",
                why: "the Tuesday slot goes to someone else",
                dueAtMs: startOfDay(0)),
            FollowUp(
                id: "fu-ferry", text: "Book the ferry for the travel weekend", done: false,
                sourceConversationId: "coffee-dana", sourceSegmentId: "seg-coffee-1",
                createdAtMs: ago(3 * 3_600 + 120),
                quote: "Let's book the ferry for the weekend before the prices go up.",
                why: "the crossing sells out",
                dueAtMs: startOfDay(3)),
            FollowUp(
                id: "fu-lease", text: "Reply to Owen about the lease paperwork", done: false,
                sourceConversationId: "evening-home", sourceSegmentId: "seg-evening-1",
                createdAtMs: ago(2 * day),
                quote: "I still owe Owen an answer on the lease.",
                why: "Owen is waiting on the signature"),
            FollowUp(
                id: "fu-straps", text: "Order spare straps for the Pebble", done: false,
                sourceConversationId: nil, sourceSegmentId: nil,
                createdAtMs: ago(5 * 3_600), origin: .user),
            FollowUp(
                id: "fu-charge", text: "Charge the watch before the demo", done: true,
                sourceConversationId: "planning-work", sourceSegmentId: "seg-planning-1",
                createdAtMs: ago(6 * 3_600),
                quote: "Remember to charge the watch before the demo.",
                why: "the demo runs out of battery",
                completedAtMs: ago(75 * 60)),
            FollowUp(
                id: "fu-dashboard", text: "Check the Soniox usage dashboard", done: false,
                sourceConversationId: "planning-work", sourceSegmentId: "seg-planning-1",
                createdAtMs: ago(20 * day),
                quote: "I should check what the Soniox dashboard says this month.",
                why: "the bill is a surprise otherwise",
                archivedAtMs: ago(6 * day)),
        ]

        // The History tab's demo follow-ups, so a follow-up line tapped on a demo day opens a
        // real demo follow-up rather than "This follow-up is gone".
        followUps += MockHistory.demoFollowUps(now: now)
        followUps += Self.reviewDay(now: now, today: today)

        // ── Ask history (Q18 — up to 5, newest first) ───────────────────────
        askEntries = [
            AskEntry(
                id: "ask-trip",
                question: "What did we decide about the trip?",
                answerText: "You decided to take the ferry Saturday morning instead of driving [1], "
                    + "and to book the studio walkthrough for Tuesday so the trip doesn't collide "
                    + "with it [2]. Packing was left open — Sam offered to handle it Friday evening [2].",
                citations: [
                    AskCitation(segmentId: Self.member("coffee-dana", 1), number: 1),
                    AskCitation(segmentId: Self.member("evening-home", 2), number: 2),
                ],
                scopeDescription: Copy.Ask.scopeLastDays(2),
                createdAtMs: ms(now.addingTimeInterval(-2 * 3600))),
            AskEntry(
                id: "ask-walkthrough",
                question: "When is the studio walkthrough?",
                answerText: "Tuesday afternoon — you set it so the ferry weekend stays clear [1].",
                citations: [AskCitation(segmentId: Self.member("coffee-dana", 2), number: 1)],
                scopeDescription: Copy.Ask.scopeLast7Days,
                createdAtMs: ms(now.addingTimeInterval(-26 * 3600))),
            AskEntry(
                id: "ask-house",
                question: "Did anything need fixing at home?",
                answerText: "The hallway light is broken; you added a bulb to the weekend list [1].",
                citations: [AskCitation(segmentId: Self.member("tv-household", 1), number: 1)],
                scopeDescription: Copy.Ask.scopeEverything,
                createdAtMs: ms(now.addingTimeInterval(-2 * 86_400))),
        ]

        // ── Saved notes (NotesView artboard) ────────────────────────────────
        noteRecords = [
            NoteDisplay(
                id: "meeting-notes",
                conversationId: "planning-work",
                conversationTitle: "Planning the next workday",
                title: Copy.Notes.templateMeetingNotes,
                provenance: Copy.Notes.generatedLine(
                    time: TimeFmt.time(yesterday(21, 54)), model: "GPT-5.6 Luna"),
                body: "Stop for the night; plan and finish the remaining work tomorrow [1].\n"
                    + "Roger sends the notes plus the extra slide so it can go faster [2].\n"
                    + "Sam stays in; errands and the soup run wait for lunchtime [2].",
                momentsLabel: Copy.Ask.moments(
                    2, "\(TimeFmt.time(yesterday(21, 36))), \(TimeFmt.time(yesterday(21, 51)))"),
                citations: [
                    AskCitation(segmentId: Self.member("planning-work", 1), number: 1),
                    AskCitation(segmentId: Self.member("planning-work", 2), number: 2),
                ]),
        ]

        peopleRegistry = [
            Person(id: "person-roger", name: "Roger", isCurrentUser: true),
            Person(id: "person-sam", name: "Sam"),
            Person(id: "person-dana", name: "Dana"),
        ]
        // These are explicit fixture identities, not inference from somebody's display name.
        for conversation in conversations {
            for item in conversation.transcript {
                guard case .turn(let turn) = item, turn.role != .unresolved,
                    let person = peopleRegistry.first(where: { $0.name == turn.name }) else { continue }
                speakerAssignments[Self.assignmentKey(conversation.id, turn.speakerLabel)] = person.id
            }
        }
    }

    // MARK: - Internals

    private func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    private func bump() {
        for continuation in updateContinuations.values { continuation.yield() }
    }

    /// The same signal, reachable from `MockFollowUps` — which lives beside this class rather
    /// than inside it, so it cannot use a private method.
    func notifyChanged() { bump() }

    private func index(of id: String) -> Int? { conversations.firstIndex { $0.id == id } }

    private func listRow(_ conversation: MockConversation) -> LibraryRow {
        let zone = TimeZone.current.identifier
        let startMs = ms(conversation.start)
        let lifecycle: ConversationLifecycle
        switch conversation.lifecycle {
        case .complete: lifecycle = .complete
        case .capturedWaiting: lifecycle = .capturedWaiting
        case .transcribing: lifecycle = .transcribing
        case .failed: lifecycle = .failed
        // Enrichment states are conversation-level only: transcription itself is finished.
        case .summaryComing, .noSummary: lifecycle = .complete
        }
        let total = followUps.filter { $0.sourceConversationId == conversation.id }
        let awaiting: Bool = if case .summaryComing = conversation.lifecycle { true } else { false }
        return LibraryRow(
            id: conversation.id,
            // An empty mock title stands for "AI has not written one yet".
            title: conversation.title.isEmpty ? nil : conversation.title,
            summary: conversation.summary,
            startMs: startMs,
            endMs: ms(conversation.end),
            isLive: conversation.isLive,
            tags: conversation.tags.map(\.name),
            lifecycle: lifecycle,
            followUpCount: max(total.count, conversation.followUpCount),
            dateKey: LogicalDay.dateKey(forMs: startMs, timeZoneID: zone),
            awaitingAnnotation: awaiting
        )
    }

    private func displayModel(_ conversation: MockConversation) -> ConversationDisplay {
        var provenance: String?
        if let provider = conversation.provenanceProvider, let date = conversation.provenanceDate {
            provenance = Copy.Conversation.provenance(
                provider: provider,
                when: "\(TimeFmt.dayLabel(for: date).lowercased()) \(TimeFmt.time(date))")
        }
        var meta = TimeFmt.conversationMeta(start: conversation.start, end: conversation.end)
        if conversation.isLive {
            meta = "\(TimeFmt.time(conversation.start)) · "
                + Formatting.duration(ms(Date()) - ms(conversation.start)) + " so far"
        }
        return ConversationDisplay(
            id: conversation.id,
            title: conversation.title,
            metaLine: meta,
            summary: conversation.detailSummary ?? conversation.summary,
            tags: conversation.tags,
            lifecycle: conversation.lifecycle,
            player: conversation.player,
            transcript: resolvingIdentities(Self.stamped(
                conversation.transcript,
                conversationId: conversation.id,
                from: conversation.start,
                to: conversation.isLive ? Date() : conversation.end,
                mediaDurationMs: conversation.player?.durationMs ?? 0), conversationId: conversation.id),
            provenance: provenance,
            followUps: followUps.filter { $0.sourceConversationId == conversation.id },
            startedAt: conversation.start,
            endedAt: conversation.isLive ? nil : conversation.end,
            voiceMatches: Self.sampleVoiceMatches(conversation)
        )
    }

    /// Voice identification samples for `-demo-data` review: one conversation carries a
    /// recognized, a chosen and an explicitly unnamed clip that the transcript can't place.
    private static func sampleVoiceMatches(_ conversation: MockConversation) -> [ConversationVoiceMatch] {
        guard conversation.id == "coffee-dana" else { return [] }
        func clip(_ id: String, _ person: Person?, automatic: Bool, atSeconds start: Int64, seconds: Int64)
            -> ConversationVoiceMatch {
            ConversationVoiceMatch(id: id, person: person, segmentId: "cd-seg-a",
                sourceStartMs: start * 1_000, sourceEndMs: (start + seconds) * 1_000,
                playbackStartMs: start * 1_000, playbackEndMs: (start + seconds) * 1_000, isAutomatic: automatic)
        }
        return [
            clip("cd-v1", Person(id: "person-dana", name: "Dana"), automatic: false, atSeconds: 192, seconds: 8),
            clip("cd-v2", Person(id: "person-sam", name: "Sam"), automatic: true, atSeconds: 305, seconds: 6),
            clip("cd-v3", nil, automatic: false, atSeconds: 611, seconds: 5),
        ]
    }

    /// The artboard fixtures carry no per-row times, so the mock world spreads them evenly
    /// across the conversation — enough for the stamps beside each speaker to look and behave
    /// like real ones in demo builds and previews. The same pass splits the rows into the two
    /// members the mock's citations name, and puts each row where it would sit on the
    /// scrubber, so the cited highlight and "Play from here" are exercisable here too.
    private static func stamped(
        _ transcript: [TranscriptItem],
        conversationId: String,
        from start: Date,
        to end: Date,
        mediaDurationMs: Int64
    ) -> [TranscriptItem] {
        guard !transcript.isEmpty, end > start else { return transcript }
        let step = end.timeIntervalSince(start) / Double(transcript.count)
        let half = (transcript.count + 1) / 2
        return transcript.enumerated().map { offset, item in
            let at = start.addingTimeInterval(step * Double(offset))
            switch item {
            case .turn(var turn):
                turn.startedAt = at
                turn.segmentId = member(conversationId, offset < half ? 1 : 2)
                turn.mediaOffsetMs = mediaDurationMs > 0
                    ? mediaDurationMs * Int64(offset) / Int64(transcript.count) : nil
                turn.mediaEndMs = mediaDurationMs > 0
                    ? mediaDurationMs * Int64(offset + 1) / Int64(transcript.count) : nil
                let memberStart = offset < half ? 0
                    : mediaDurationMs * Int64(half) / Int64(transcript.count)
                turn.sourceStartMs = turn.mediaOffsetMs.map { $0 - memberStart }
                turn.sourceEndMs = turn.mediaEndMs.map { $0 - memberStart }
                // Even word timings, so the follow-along highlight and tap-to-seek are
                // exercisable in previews and `-demo-data` too. A real provider's timings are
                // uneven; these are not pretending to be real, they are pretending to exist.
                if let from = turn.mediaOffsetMs, let until = turn.mediaEndMs {
                    turn.words = evenWordSpans(turn.text, fromMs: from, toMs: until)
                }
                return .turn(turn)
            case .quiet(var marker):
                marker.startedAt = at
                marker.segmentId = member(conversationId, offset < half ? 1 : 2)
                return .quiet(marker)
            case .missing(var marker):
                marker.startedAt = at
                marker.segmentId = member(conversationId, offset < half ? 1 : 2)
                return .missing(marker)
            case .moment(var marker):
                marker.startedAt = at
                marker.segmentId = member(conversationId, offset < half ? 1 : 2)
                return .moment(marker)
            case .pending(var marker):
                marker.startedAt = at
                marker.segmentId = member(conversationId, offset < half ? 1 : 2)
                return .pending(marker)
            }
        }
    }

    /// Whitespace-delimited words of a fixture line, spread evenly across the span it occupies
    /// on the scrubber. Character offsets index the rendered text, exactly as the real aligner
    /// in `TranscriptItems` produces them.
    private static func evenWordSpans(
        _ text: String, fromMs: Int64, toMs: Int64
    ) -> [TranscriptWordSpan] {
        let characters = Array(text)
        var tokens: [(start: Int, end: Int)] = []
        var index = 0
        while index < characters.count {
            while index < characters.count, characters[index].isWhitespace { index += 1 }
            guard index < characters.count else { break }
            let start = index
            while index < characters.count, !characters[index].isWhitespace { index += 1 }
            tokens.append((start, index))
        }
        guard !tokens.isEmpty, toMs > fromMs else { return [] }
        let span = toMs - fromMs
        return tokens.enumerated().map { offset, token in
            TranscriptWordSpan(
                start: token.start, end: token.end,
                mediaStartMs: fromMs + span * Int64(offset) / Int64(tokens.count),
                mediaEndMs: fromMs + span * Int64(offset + 1) / Int64(tokens.count))
        }
    }

    private func searchableText(_ conversation: MockConversation) -> String {
        var pieces = [conversation.title]
        if let summary = conversation.summary { pieces.append(summary) }
        pieces.append(contentsOf: conversation.tags.map(\.name))
        for item in conversation.transcript {
            if case .turn(let turn) = item { pieces.append(turn.text) }
        }
        return pieces.joined(separator: " ")
    }

    /// Local snippet builder (TranscriptFormatting-style) — replace with SearchKit when ported.
    private func snippet(for query: String, in conversation: MockConversation) -> String? {
        let lowered = query.lowercased()
        for item in conversation.transcript {
            guard case .turn(let turn) = item,
                  let range = turn.text.lowercased().range(of: lowered) else { continue }
            let text = turn.text
            let leadStart = text.index(
                range.lowerBound, offsetBy: -34, limitedBy: text.startIndex) ?? text.startIndex
            let tailEnd = text.index(
                range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
            var core = String(text[leadStart..<tailEnd]).trimmingCharacters(in: .whitespaces)
            if leadStart > text.startIndex { core = "…" + core }
            if tailEnd < text.endIndex { core += "…" }
            return "“\(core)”"
        }
        if let summary = conversation.summary, summary.lowercased().contains(lowered) {
            return "“\(summary)”"
        }
        return nil
    }
}

// MARK: - LibraryDataSource

extension MockWorld: LibraryDataSource {
    func library(filter: LibraryFilter, tag: String?) async throws -> [LibraryDayGroup] {
        let rows = conversations.map(listRow(_:)).filter { row in
            if let tag, !row.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                return false
            }
            switch filter {
            case .all: return true
            case .untranscribed: return row.lifecycle != .complete
            case .withFollowUps: return row.followUpCount > 0
            }
        }
        var sections: [String: [LibraryRow]] = [:]
        for row in rows { sections[row.dateKey, default: []].append(row) }
        return sections.keys.sorted(by: >).map { key in
            LibraryDayGroup(
                dateKey: key,
                rows: sections[key]!.sorted { $0.startMs > $1.startMs })
        }
    }

    func tags() async throws -> [TagWithCount] {
        // The artboard counts are the sample truth; conversation tags add any missing names.
        var counts: [String: Int] = extraTagCounts
        for conversation in conversations {
            for tag in conversation.tags where counts[tag.name] == nil {
                counts[tag.name] = conversations.filter {
                    $0.tags.contains { $0.name == tag.name }
                }.count
            }
        }
        return counts
            .map { TagWithCount(id: "tag-\($0.key)", name: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name < rhs.name
            }
    }

    func updates() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let id = UUID()
            updateContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.updateContinuations[id] = nil }
            }
        }
    }
}

// MARK: - SearchDataSource

extension MockWorld: SearchDataSource {
    /// The mock honours `scope` for the same reason the live source now does: while BOTH sides
    /// ignored it, a test for scoped search would have passed against a broken app, so nobody
    /// ever wrote one. Narrowing here is what makes `searchNarrowsToTheScopedDay` able to fail.
    func search(query: String, scope: AskScope) async throws -> SearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return SearchResults() }
        let lowered = trimmed.lowercased()

        // nil for `.everything` — no window, so nothing below is filtered out.
        let window = askScopeDateKeyRange(
            scope.kitScope,
            nowMs: ms(Date()),
            timeZoneID: TimeZone.current.identifier
        )
        let inScope: (String) -> Bool = { [weak self] conversationId in
            guard let window else { return true }
            guard let self, let index = self.index(of: conversationId) else { return false }
            return window.contains(
                LogicalDay.dateKey(
                    forMs: self.ms(self.conversations[index].start),
                    timeZoneID: TimeZone.current.identifier))
        }

        let allTags = try await tags()
        let tagHits = allTags.filter { $0.name.lowercased().contains(lowered) }

        var conversationHits: [SearchConversationHit] = []
        // The artboard "travel" snippets come from conversations whose transcripts are not in
        // the sample set — surface them verbatim for that query.
        if lowered == "travel" {
            conversationHits = [
                SearchConversationHit(
                    id: "coffee-dana", title: "Coffee with Dana",
                    whenLabel: whenLabel("coffee-dana"),
                    snippet: "“…before any long travel we should book the ferry and sort the studio dates…”"),
                SearchConversationHit(
                    id: "planning-work", title: "Planning the next workday",
                    whenLabel: whenLabel("planning-work"),
                    snippet: "“…finish the app before the travel plans firm up…”"),
            ]
        } else {
            for conversation in conversations where !conversation.isLive {
                guard searchableText(conversation).lowercased().contains(lowered) else { continue }
                conversationHits.append(
                    SearchConversationHit(
                        id: conversation.id, title: conversation.title,
                        whenLabel: whenLabel(conversation.id),
                        snippet: snippet(for: trimmed, in: conversation)
                            ?? "“\(conversation.title)”"))
            }
        }

        conversationHits = conversationHits.filter { inScope($0.id) }
        let followUpHits = followUps.filter {
            guard $0.text.lowercased().contains(lowered) else { return false }
            guard let conversationId = $0.sourceConversationId else { return window == nil }
            return inScope(conversationId)
        }
        return SearchResults(
            tags: tagHits, conversations: conversationHits, followUps: followUpHits)
    }

    private func whenLabel(_ id: String) -> String {
        guard let index = index(of: id) else { return "" }
        let conversation = conversations[index]
        return "\(TimeFmt.dayLabel(for: conversation.start)) · \(TimeFmt.time(conversation.start))"
    }
}

// MARK: - ConversationDataSource

extension MockWorld: ConversationDataSource {
    func display(id: String) async throws -> ConversationDisplay? {
        guard let index = index(of: id) else { return nil }
        return displayModel(conversations[index])
    }

    /// Every mutation in the mock world calls `bump()`, so the same continuation set the
    /// library screens use is the right (and only) change signal here too.
    func updates(conversationId: String) -> AsyncStream<Void> { updates() }

    /// The mock world holds no audio, so there is nothing to play: the card falls back to its
    /// simulated scrub rather than pretending a decoder is running.
    func playback(id: String) async throws -> (any ConversationPlayback)? { nil }

    /// The mock world's audio is wherever the artboard says; a fetch is instant.
    func fetchAudio(id: String) async throws {}

    func rename(id: String, to title: String) async throws {
        guard let index = index(of: id) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        conversations[index].title = trimmed
        for noteIndex in noteRecords.indices where noteRecords[noteIndex].conversationId == id {
            noteRecords[noteIndex].conversationTitle = trimmed
        }
        bump()
    }

    func retranscribe(id: String) async throws {
        try await runTranscription(id: id)
    }

    func transcribeNow(id: String) async throws {
        try await runTranscription(id: id)
    }

    func retryNow(id: String) async throws {
        try await runTranscription(id: id)
    }

    /// Mock pipeline: Transcribing… (progress) then complete. "evening-home" gains its
    /// first transcript; others keep theirs.
    private func runTranscription(id: String) async throws {
        guard let start = index(of: id) else { return }
        conversations[start].lifecycle = .transcribing(
            progress: 0.55,
            line: Copy.Conversation.transcribingLine(provider: "Soniox", remaining: "a minute"))
        bump()
        try? await Task.sleep(for: .seconds(3))
        guard let done = index(of: id) else { return }
        var conversation = conversations[done]
        conversation.lifecycle = .complete
        if conversation.transcript.isEmpty, id == "evening-home" {
            conversation.transcript = [
                .turn(TranscriptTurn(
                    id: "eh1", speakerLabel: "S2", name: "Sam", role: .other,
                    text: "Leftovers are in the fridge if you're up late.")),
                .quiet(TranscriptMarker(id: "eh2", text: Copy.Conversation.quietFor("25 min"))),
                .turn(TranscriptTurn(
                    id: "eh3", speakerLabel: "S1", name: "Roger", role: .you,
                    text: "Heading up — lights on a timer tonight.")),
            ]
            conversation.summary = "A quiet evening — dinner logistics before an early night."
            conversation.provenanceProvider = "Soniox"
            conversation.provenanceDate = Date()
        }
        conversations[done] = conversation
        bump()
    }

    func exportAudio(id: String) async throws -> Int {
        try? await Task.sleep(for: .seconds(1.2))
        // One file per member segment, same as the live path. Counted off the DISPLAYED
        // transcript, because that is where the mock world's member ids are stamped on — the
        // raw fixture carries none, so counting there reported one file for every conversation
        // no matter how many segments the screen had just shown.
        guard let display = try await self.display(id: id) else { return 0 }
        let segments = Set(
            display.transcript.compactMap { item -> String? in
                guard case .turn(let turn) = item else { return nil }
                return turn.segmentId.isEmpty ? nil : turn.segmentId
            })
        return max(1, segments.count)
    }

    func delete(id: String) async throws {
        guard let index = index(of: id) else { return }
        deleted.append((index, conversations.remove(at: index)))
        bump()
    }

    func undoDelete(id: String) async throws {
        guard let stashIndex = deleted.lastIndex(where: { $0.conversation.id == id }) else { return }
        let entry = deleted.remove(at: stashIndex)
        conversations.insert(entry.conversation, at: min(entry.index, conversations.count))
        bump()
    }

    func toggleFollowUp(id: String) async throws {
        guard let index = followUps.firstIndex(where: { $0.id == id }) else { return }
        followUps[index].done.toggle()
        bump()
    }

    // --- boundaries (split / join) ---------------------------------------------------------

    /// Real enough to work in previews and `-demo-data`. The mock cannot regroup, so it shows
    /// the two lists behaving the way the real ones do instead: a place that has been split at
    /// leaves the list (it would now start another conversation), and the join where the
    /// artboard conversation's two stand-in recordings meet can be taken back.
    func boundaries(id: String) async throws -> ConversationBoundariesDisplay {
        guard let conversation = conversations.first(where: { $0.id == id }),
            let display = try await display(id: id)
        else { return .none }
        // The stamped rows: the fixtures carry no times of their own (`stamped`).
        let turns: [TranscriptTurn] = display.transcript.compactMap { item in
            if case .turn(let turn) = item { return turn }
            return nil
        }
        let startMs = Int64(conversation.start.timeIntervalSince1970 * 1000)
        func point(_ turn: TranscriptTurn, pauseMs: Int64) -> ConversationBoundaryPoint? {
            guard let startedAt = turn.startedAt else { return nil }
            let atMs = Int64(startedAt.timeIntervalSince1970 * 1000)
            return ConversationBoundaryPoint(
                // A position per row: the row's place on the scrubber, or — a fixture with no
                // player — how far into the conversation it is.
                cut: ConversationCut(
                    segmentId: turn.segmentId,
                    mediaMs: max(turn.mediaOffsetMs ?? (atMs - startMs), 0)),
                startedAt: startedAt,
                offsetMs: max(0, atMs - startMs),
                pauseMs: pauseMs,
                opening: ConversationSplitPoints.opening(of: turn.text))
        }
        // Where the second stand-in recording begins: the mock's one "joined by you".
        let seam = turns.first { $0.segmentId == MockWorld.member(id, 2) }
        let points = turns.dropFirst().enumerated().compactMap {
            (offset, turn) -> ConversationBoundaryPoint? in
            guard turn.id != seam?.id else { return nil }
            // Fixture breaks: long enough to be on the list, and not all the same.
            return point(turn, pauseMs: Int64(25 + 20 * (offset % 4)) * 1000)
        }
        let joins = [seam.flatMap { point($0, pauseMs: 0) }].compactMap { $0 }
        return ConversationBoundariesDisplay(
            startReason: .quiet,
            canJoinWithPrevious: true,
            isJoinedWithPrevious: mockJoinedConversations.contains(id),
            points: Array(
                points.filter { !mockSplits.contains($0.id) }
                    .prefix(ConversationSplitPoints.limit)),
            joins: joins.filter { !mockSeparated.contains($0.id) }
        )
    }

    func split(at cut: ConversationCut) async throws {
        mockSplits.insert("\(cut.segmentId)@\(cut.mediaMs)")
        bump()
    }

    func setJoinWithPrevious(conversationId: String, on: Bool) async throws {
        if on {
            mockJoinedConversations.insert(conversationId)
        } else {
            mockJoinedConversations.remove(conversationId)
        }
        bump()
    }

    func separate(at cut: ConversationCut) async throws {
        mockSeparated.insert("\(cut.segmentId)@\(cut.mediaMs)")
        bump()
    }

    /// Each artboard conversation stands in for two recordings, split where `stamped` splits
    /// its rows, so a moment resolves through the live world's own rule
    /// (`MomentResolver.segment`) and History can be driven in previews and `-demo-data`. The
    /// scrubber position is proportional, as the mock's row positions are.
    func momentTarget(atWallMs wallMs: Int64, inConversation pinned: String?) async
        -> CitationTarget?
    {
        func extent(_ conversation: MockConversation) -> (start: Int64, end: Int64) {
            let start = ms(conversation.start)
            return (start, max(ms(conversation.isLive ? Date() : conversation.end), start))
        }
        var spans: [MomentResolver.Span] = []
        for conversation in conversations where pinned == nil || conversation.id == pinned {
            let (start, end) = extent(conversation)
            let rows = conversation.transcript.count
            let half = Int64((rows + 1) / 2)
            let split = rows > 1 ? start + (end - start) * half / Int64(rows) : (start + end) / 2
            let hasFrames = (conversation.player?.durationMs ?? 0) > 0
            spans.append(
                MomentResolver.Span(
                    segmentId: Self.member(conversation.id, 1), conversationId: conversation.id,
                    startMs: start, endMs: split, hasFrames: hasFrames))
            spans.append(
                MomentResolver.Span(
                    segmentId: Self.member(conversation.id, 2), conversationId: conversation.id,
                    startMs: split, endMs: end, hasFrames: hasFrames))
        }
        let windows = conversations.filter { pinned == nil || $0.id == pinned }.map { conversation in
            let (start, end) = extent(conversation)
            return MomentResolver.Window(conversationId: conversation.id, range: start..<end)
        }
        guard let segment = MomentResolver.segment(atWallMs: wallMs, in: spans, windows: windows),
            let index = index(of: segment.conversationId)
        else { return nil }
        let conversation = conversations[index]
        let (start, end) = extent(conversation)
        let duration = conversation.player?.durationMs ?? 0
        let into = min(max(wallMs - start, 0), end - start)
        return CitationTarget(
            conversationId: conversation.id,
            conversationTitle: conversation.title.isEmpty ? "Conversation" : conversation.title,
            focus: .moment(segmentId: segment.segmentId, atWallMs: wallMs),
            mediaOffsetMs: duration > 0 && end > start ? duration * into / (end - start) : nil,
            startedAt: Date(timeIntervalSince1970: Double(wallMs) / 1000))
    }
}

// MARK: - AskDataSource

extension MockWorld: AskDataSource {
    func recentThreads() async throws -> [AskThread] {
        Array(AskThread.group(askEntries).prefix(5))
    }

    /// The artboard world keeps no transcripts apart from its summaries, so the same canned
    /// answers serve both corpora.
    func askFromSummaries(question: String, scope: AskScope) async throws -> AskEntry {
        try await ask(question: question, thread: nil, scope: scope)
    }

    func ask(question: String, thread: AskThread?, scope: AskScope) async throws -> AskEntry {
        try? await Task.sleep(for: .seconds(1.2))
        let lowered = question.lowercased()
        let id = UUID().uuidString
        let threadId = thread?.id
        let entry: AskEntry
        if case .conversation(let conversationId, _) = scope, let index = index(of: conversationId) {
            let conversation = conversations[index]
            entry = AskEntry(
                id: id,
                threadId: threadId,
                question: question,
                answerText: "You decided to stop for the night and finish the plan tomorrow [1]. "
                    + "Roger sends the notes so the work can go faster [1].",
                citations: [AskCitation(segmentId: Self.member(conversation.id, 1), number: 1)],
                scopeDescription: scope.label,
                createdAtMs: ms(Date()))
        } else if lowered.contains("trip") || lowered.contains("ferry") {
            entry = AskEntry(
                id: id,
                threadId: threadId,
                question: question,
                answerText: askEntries.first { $0.id == "ask-trip" }?.answerText
                    ?? "You decided to take the ferry Saturday morning instead of driving [1].",
                citations: [
                    AskCitation(segmentId: Self.member("coffee-dana", 1), number: 1),
                    AskCitation(segmentId: Self.member("evening-home", 2), number: 2),
                ],
                scopeDescription: scope.label,
                createdAtMs: ms(Date()))
        } else if lowered.contains("travel") {
            entry = AskEntry(
                id: id,
                threadId: threadId,
                question: question,
                answerText: "Travel came up twice: the ferry booking for Saturday [1] and keeping "
                    + "the studio walkthrough clear of the trip [1].",
                citations: [AskCitation(segmentId: Self.member("coffee-dana", 1), number: 1)],
                scopeDescription: scope.label,
                createdAtMs: ms(Date()))
        } else if thread != nil {
            // A follow-up the mock has no canned answer for still reads as part of the
            // conversation rather than as a fresh, contextless miss.
            entry = AskEntry(
                id: id,
                threadId: threadId,
                question: question,
                answerText: "Nothing more about that in the recordings for this range.",
                citations: [],
                scopeDescription: scope.label,
                createdAtMs: ms(Date()))
        } else {
            entry = AskEntry(
                id: id,
                threadId: threadId,
                question: question,
                answerText: "Nothing about that in the recordings for this range.",
                citations: [],
                scopeDescription: scope.label,
                createdAtMs: ms(Date()))
        }
        askEntries.insert(entry, at: 0)
        // Trim by conversation, never mid-thread.
        let kept = Set(AskThread.group(askEntries).prefix(5).map(\.id))
        askEntries = askEntries.filter { kept.contains($0.threadId) }
        bump()
        return entry
    }

    func clearHistory() async throws {
        askEntries = []
        bump()
    }

    func conversationTitle(citedId: String) -> String? {
        index(of: MockWorld.conversation(ofMember: citedId)).map { conversations[$0].title }
    }

    func citationTitles(for citations: [AskCitation]) async -> [String: String] {
        var titles: [String: String] = [:]
        for citation in citations {
            if let title = conversationTitle(citedId: citation.segmentId) {
                titles[citation.momentKey] = title
            }
        }
        return titles
    }

    /// The artboard conversations each stand in for a two-member recording, so a mock citation
    /// names a PART of one exactly the way a real one does — which is what makes the cited
    /// highlight, the scroll and "Play from here" demonstrable without a watch in the room.
    func citationTarget(for citation: AskCitation) async -> CitationTarget? {
        let conversationId = MockWorld.conversation(ofMember: citation.segmentId)
        guard let index = index(of: conversationId) else { return nil }
        let conversation = conversations[index]
        let rows = conversation.transcript.count
        guard rows > 0 else { return nil }
        let ordinal = MockWorld.memberOrdinal(citation.segmentId)
        // The mock's fixtures carry no timings, so the cited stretch is derived the same way
        // `stamped` derives the row times: two rows, at the head of the named member. Enough
        // to show a citation landing on a couple of lines rather than half a conversation.
        let firstRow = ordinal == 2 ? (rows + 1) / 2 : 0
        let lastRow = min(firstRow + 1, rows - 1)
        let step = conversation.end.timeIntervalSince(conversation.start) / Double(rows)
        func rowStart(_ row: Int) -> Date {
            conversation.start.addingTimeInterval(step * Double(row))
        }
        let duration = conversation.player?.durationMs ?? 0
        return CitationTarget(
            conversationId: conversationId,
            conversationTitle: conversation.title,
            focus: TranscriptFocus(
                segmentId: MockWorld.member(conversationId, ordinal),
                startMs: ms(rowStart(firstRow)),
                endMs: ms(rowStart(lastRow))),
            mediaOffsetMs: duration > 0 ? duration * Int64(firstRow) / Int64(rows) : nil,
            startedAt: rowStart(firstRow))
    }

    /// "<conversationId>#<ordinal>" — the mock's stand-in for a real segment id.
    static func member(_ conversationId: String, _ ordinal: Int) -> String {
        "\(conversationId)#\(ordinal)"
    }

    static func conversation(ofMember memberId: String) -> String {
        memberId.split(separator: "#").first.map(String.init) ?? memberId
    }

    static func memberOrdinal(_ memberId: String) -> Int {
        memberId.split(separator: "#").last.flatMap { Int($0) } ?? 1
    }
}

// MARK: - NotesDataSource

extension MockWorld: NotesDataSource {
    func notes(conversationId: String) async throws -> [NoteDisplay] {
        noteRecords.filter { $0.conversationId == conversationId }
    }

    func note(id: String) async throws -> NoteDisplay? {
        noteRecords.first { $0.id == id }
    }

    func templates() async throws -> [NoteTemplate] {
        NoteTemplate.builtIns + customTemplates
    }

    func generate(
        conversationId: String, template: NoteTemplate, customPrompt: String?
    ) async throws -> NoteDisplay {
        try? await Task.sleep(for: .seconds(1.5))
        if let existing = noteRecords.first(where: {
            $0.conversationId == conversationId && $0.title == template.title
        }) {
            return existing
        }
        guard let index = index(of: conversationId) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let conversation = conversations[index]
        let note = NoteDisplay(
            id: UUID().uuidString.lowercased(),
            conversationId: conversationId,
            conversationTitle: conversation.title,
            title: template.title,
            provenance: Copy.Notes.generatedLine(
                time: TimeFmt.time(Date()), model: "GPT-5.6 Luna"),
            body: (conversation.summary ?? conversation.title) + " [1].",
            momentsLabel: Copy.Ask.moments(1, TimeFmt.time(conversation.start)),
            citations: [
                AskCitation(segmentId: Self.member(conversationId, 1), number: 1)
            ])
        noteRecords.append(note)
        bump()
        return note
    }

    func regenerate(noteId: String) async throws -> NoteDisplay {
        try? await Task.sleep(for: .seconds(1.5))
        guard let index = noteRecords.firstIndex(where: { $0.id == noteId }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        noteRecords[index].provenance = Copy.Notes.generatedLine(
            time: TimeFmt.time(Date()), model: "GPT-5.6 Luna")
        bump()
        return noteRecords[index]
    }

    func saveEdit(noteId: String, title: String, body: String) async throws {
        guard let index = noteRecords.firstIndex(where: { $0.id == noteId }) else { return }
        noteRecords[index].title = title
        noteRecords[index].body = body
        bump()
    }

    func saveTemplate(title: String, prompt: String) async throws {
        customTemplates.append(
            NoteTemplate(
                id: UUID().uuidString.lowercased(), title: title, isCustom: true, prompt: prompt))
        bump()
    }

    func deleteTemplate(id: String) async throws {
        customTemplates.removeAll { $0.id == id }
        bump()
    }

    func deleteNote(id: String) async throws {
        noteRecords.removeAll { $0.id == id }
        bump()
    }
}

// MARK: - TagEditorDataSource

extension MockWorld: TagEditorDataSource {
    func tags(forConversation id: String) async throws -> [ConversationTag] {
        guard let index = index(of: id) else { return [] }
        return conversations[index].tags
    }

    func suggestions(forConversation id: String) async throws -> [String] {
        guard let index = index(of: id) else { return [] }
        let present = Set(conversations[index].tags.map { $0.name.lowercased() })
        return ["budget", "evening", "family"].filter { !present.contains($0) }
    }

    func addTag(conversationId: String, name: String) async throws {
        guard let index = index(of: conversationId) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              !conversations[index].tags.contains(where: {
                  $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
              })
        else { return }
        conversations[index].tags.append(
            ConversationTag(id: "tag-\(trimmed.lowercased())", name: trimmed, source: "user"))
        bump()
    }

    func removeTag(conversationId: String, tagId: String) async throws {
        guard let index = index(of: conversationId) else { return }
        conversations[index].tags.removeAll { $0.id == tagId }
        bump()
    }

    func renameTag(tagId: String, to newName: String) async throws {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // Global rename (Q10): every conversation carrying the tag updates.
        for index in conversations.indices {
            for tagIndex in conversations[index].tags.indices
            where conversations[index].tags[tagIndex].id == tagId {
                let old = conversations[index].tags[tagIndex].name
                conversations[index].tags[tagIndex].name = trimmed
                if let count = extraTagCounts.removeValue(forKey: old) {
                    extraTagCounts[trimmed] = count
                }
            }
        }
        bump()
    }
}

// MARK: - PeopleDataSource

extension MockWorld: PeopleDataSource {
    func people() async throws -> [Person] { peopleRegistry }

    func createPerson(name: String) async throws -> Person {
        let person = Person(id: UUID().uuidString.lowercased(),
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        peopleRegistry.append(person)
        bump()
        return person
    }

    func assignPassage(_ turn: TranscriptTurn, personId: String?, makeCurrentUser: Bool) async throws {
        guard turn.canIdentifyPassage, let start = turn.sourceStartMs, let end = turn.sourceEndMs else {
            throw SpeakerEditorError.timingUnavailable
        }
        let person = peopleRegistry.first { $0.id == personId }
        if personId != nil && person == nil { throw SpeakerCorrectionError.missingCurrentUser }
        if makeCurrentUser && personId == nil { throw SpeakerCorrectionError.missingCurrentUser }
        var remaining: [SpeakerCorrection] = []
        for var old in speakerCorrections {
            guard old.segmentId == turn.segmentId, old.startMediaMs < end, old.endMediaMs > start else {
                remaining.append(old)
                continue
            }
            let oldEnd = old.endMediaMs
            if old.startMediaMs < start {
                old.endMediaMs = start
                remaining.append(old)
            }
            if oldEnd > end {
                old.id = UUID().uuidString.lowercased()
                old.startMediaMs = end
                old.endMediaMs = oldEnd
                remaining.append(old)
            }
        }
        remaining.append(SpeakerCorrection(id: UUID().uuidString.lowercased(), segmentId: turn.segmentId,
                                           startMediaMs: start, endMediaMs: end, person: person,
                                           createdAtMs: Int64(Date().timeIntervalSince1970 * 1000)))
        speakerCorrections = remaining
        if makeCurrentUser { try await setCurrentUser(personId: personId) }
        bump()
    }

    func assignCurrentUserPassage(_ turn: TranscriptTurn, displayName: String) async throws -> Person {
        let person: Person
        if let current = peopleRegistry.first(where: \.isCurrentUser) { person = current }
        else { person = try await createPerson(name: displayName) }
        try await assignPassage(turn, personId: person.id, makeCurrentUser: true)
        return peopleRegistry.first { $0.id == person.id } ?? person
    }

    func assignedPerson(conversationId: String, turn: TranscriptTurn) async throws -> Person? {
        if let start = turn.sourceStartMs, let end = turn.sourceEndMs {
            switch identitySnapshot.resolve(segmentId: turn.segmentId, startMediaMs: start, endMediaMs: end) {
            case .named(let person): return person
            case .unnamed, .partial: return nil
            case nil: break
            }
        }
        return try await assignedPerson(conversationId: conversationId, label: turn.speakerLabel)
    }

    func setCurrentUser(personId: String?) async throws {
        if let personId, !peopleRegistry.contains(where: { $0.id == personId }) {
            throw SpeakerCorrectionError.missingCurrentUser
        }
        currentUserPersonId = personId
        for index in peopleRegistry.indices { peopleRegistry[index].isCurrentUser = peopleRegistry[index].id == personId }
        applyAssignmentsToTranscripts()
        bump()
    }

    func assign(conversationId: String, label: String, personName: String) async throws {
        let trimmed = personName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let person =
            peopleRegistry.first { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
            ?? {
                let created = Person(id: UUID().uuidString.lowercased(), name: trimmed)
                peopleRegistry.append(created)
                return created
            }()
        speakerAssignments[Self.assignmentKey(conversationId, label)] = person.id
        rename(label: label, in: conversationId, to: trimmed)
        bump()
    }

    func assignedPerson(conversationId: String, label: String) async throws -> Person? {
        guard let personId = speakerAssignments[Self.assignmentKey(conversationId, label)]
        else { return nil }
        return peopleRegistry.first { $0.id == personId }
    }

    /// Q17 in miniature: the registry is the only place the name lives, so renaming it here
    /// rewrites every conversation that points at this person.
    func renamePerson(id: String, to newName: String) async throws {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        guard let index = peopleRegistry.firstIndex(where: { $0.id == id }) else { return }
        peopleRegistry[index].name = trimmed
        applyAssignmentsToTranscripts()
        bump()
    }

    func unassign(conversationId: String, label: String) async throws {
        speakerAssignments.removeValue(forKey: Self.assignmentKey(conversationId, label))
        rename(label: label, in: conversationId, to: nil)
        bump()
    }

    func deletePerson(id: String) async throws {
        peopleRegistry.removeAll { $0.id == id }
        if currentUserPersonId == id { currentUserPersonId = nil }
        // Keep unnamed locks so deleting a person cannot reveal an older broad assignment.
        for index in speakerCorrections.indices where speakerCorrections[index].person?.id == id {
            speakerCorrections[index].person = nil
        }
        for (key, personId) in speakerAssignments where personId == id {
            speakerAssignments.removeValue(forKey: key)
        }
        applyAssignmentsToTranscripts()
        bump()
    }

    private static func assignmentKey(_ conversationId: String, _ label: String) -> String {
        "\(conversationId)|\(label)"
    }

    private var identitySnapshot: SpeakerIdentitySnapshot {
        let current = speakerCorrections.map { correction in
            var copy = correction
            copy.person = peopleRegistry.first { $0.id == correction.person?.id }
            return copy
        }
        return SpeakerIdentitySnapshot(currentUserPersonId: currentUserPersonId, corrections: current)
    }

    private func resolvingIdentities(_ items: [TranscriptItem], conversationId: String) -> [TranscriptItem] {
        let snapshot = identitySnapshot
        return items.map { item in
            guard case .turn(var turn) = item else { return item }
            var person = speakerAssignments[Self.assignmentKey(conversationId, turn.speakerLabel)]
                .flatMap { id in peopleRegistry.first { $0.id == id } }
            if let start = turn.sourceStartMs, let end = turn.sourceEndMs {
                switch snapshot.resolve(segmentId: turn.segmentId, startMediaMs: start, endMediaMs: end) {
                case .named(let named): person = named
                case .unnamed, .partial: person = nil
                case nil: break
                }
            }
            turn.personId = person?.id
            turn.name = person?.name ?? Self.unresolvedName(for: turn.speakerLabel)
            turn.role = person.map { $0.isCurrentUser ? .you : .other } ?? .unresolved
            return .turn(turn)
        }
    }

    /// Writes `name` onto every turn carrying `label`; nil restores the diarizer's own
    /// "Speaker N" and the unresolved role.
    private func rename(label: String, in conversationId: String, to name: String?) {
        guard let index = index(of: conversationId) else { return }
        conversations[index].transcript = conversations[index].transcript.map { item in
            guard case .turn(var turn) = item, turn.speakerLabel == label else { return item }
            turn.name = name ?? Self.unresolvedName(for: label)
            turn.role = name == nil ? .unresolved : (turn.role == .unresolved ? .other : turn.role)
            return .turn(turn)
        }
    }

    private func applyAssignmentsToTranscripts() {
        for conversation in conversations {
            let labels = Set(
                conversation.transcript.compactMap { item -> String? in
                    guard case .turn(let turn) = item else { return nil }
                    return turn.speakerLabel
                })
            for label in labels {
                let personId = speakerAssignments[Self.assignmentKey(conversation.id, label)]
                let name = peopleRegistry.first { $0.id == personId }?.name
                rename(label: label, in: conversation.id, to: name)
            }
        }
    }

    /// "S2" -> "Speaker 2"; anything unrecognised keeps its raw label rather than inventing one.
    private static func unresolvedName(for label: String) -> String {
        let digits = label.filter(\.isNumber)
        return digits.isEmpty ? label : "Speaker \(digits)"
    }
}


// MARK: - The reminders review's day

extension MockWorld {
    /// Today as `reminders-v4.html` has it: four follow-ups that became reminders on their own
    /// (asked for out loud, or marked on the watch) and three the app was unsure of, waiting
    /// for review. Said at the mockup's clock times; decided a few minutes ago, so they are
    /// always in today's summary whatever time the demo runs.
    static func reviewDay(now: Date, today: (Int, Int) -> Date) -> [FollowUp] {
        func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
        let decided = ms(now.addingTimeInterval(-15 * 60))
        let startOfToday = ms(Calendar.current.startOfDay(for: now))
        func said(_ hour: Int, _ minute: Int, _ seconds: Int64) -> SegmentWallRange {
            let start = ms(today(hour, minute))
            return SegmentWallRange(startMs: start, endMs: start + seconds * 1000, isApproximate: false)
        }
        func item(
            _ id: String, _ text: String, conversation: String, at wall: SegmentWallRange,
            quote: String, why: String? = nil, due: Int64? = nil, stage: FollowUpStage
        ) -> FollowUp {
            FollowUp(
                id: id, text: text, done: false, sourceConversationId: conversation,
                sourceSegmentId: "seg-\(conversation)", createdAtMs: wall.endMs + 60_000,
                quote: quote, why: why, dueAtMs: due, sourceStartMs: 30_000,
                sourceEndMs: 30_000 + (wall.endMs - wall.startMs), sourceWall: wall,
                stage: stage, decidedAtMs: stage == .suggested ? nil : decided)
        }
        return [
            item(
                "fu-timer",
                "Fix the kitchen timer: a quick press should just stop the sound and keep the time that is left",
                conversation: "app-redesign", at: said(6, 15, 9),
                quote: "Create a follow-up for this. A quick press should just stop the sound.",
                stage: .reminder),
            item(
                "fu-meal-plan",
                "Send the weekly meal plan from the shared notes to the family calendar",
                conversation: "app-redesign", at: said(6, 15, 40),
                quote: "Remind me to send the meal plan to the family calendar.",
                stage: .reminder),
            item(
                "fu-shelf", "Add a second pantry shelf to keep the tall jars together",
                conversation: "app-redesign", at: said(6, 16, 7),
                quote: "Remind me to add a second shelf for the tall jars.", stage: .reminder),
            item(
                "fu-cabin", "Ask Oliver’s sister about when the lake cabin is free",
                conversation: "cabin-catchup", at: said(10, 55, 11),
                quote: "I should ask his sister when the cabin is actually free.",
                why: "the weekend gets planned without the dates that work", stage: .suggested),
            item(
                "fu-framer", "Pay the framer at the October 22 picture pickup",
                conversation: "framer-call", at: said(11, 20, 14),
                quote: "I’ll pay the framer when I’m there on the twenty-second.",
                why: "you’ll have to settle the bill separately later", due: startOfToday,
                stage: .suggested),
            item(
                "fu-tablecloth", "Buy a plain white tablecloth without a print for the picnic",
                conversation: "picnic", at: said(13, 30, 6),
                quote: "Plain white, no print, nothing that shows every crease.", stage: .suggested),
            item(
                "fu-bike", "Look up bike shops and their weekend opening hours",
                conversation: "app-redesign", at: said(14, 41, 5),
                quote: "Mark this one: bike shops and their weekend opening hours.", stage: .reminder),
        ]
    }
}

// MARK: - FollowUpsDataSource

/// Mirrors `LiveFollowUps`: its own object over the same sample data, for the same reason.
@MainActor
final class MockFollowUps {
    private let world: MockWorld

    init(world: MockWorld) { self.world = world }

    fileprivate var followUps: [FollowUp] {
        get { world.followUps }
        set { world.followUps = newValue }
    }

    fileprivate var conversations: [MockWorld.MockConversation] { world.conversations }

    fileprivate func changed() { world.notifyChanged() }
}

extension MockFollowUps: FollowUpsDataSource {
    func items(scope: FollowUpListScope) async throws -> [FollowUpItem] {
        let now = Date().timeIntervalSince1970 * 1000
        let matching = followUps.filter { row in
            switch scope {
            case .open:
                // Snoozed rows are INCLUDED, exactly as `FollowUpStore` has it. A mock that
                // hides them is a mock that cannot show the bug where they belonged to no list
                // at all.
                return !row.done && row.archivedAtMs == nil && row.stage == .reminder
            case .completed:
                return row.done && row.archivedAtMs == nil && row.stage == .reminder
            case .archived:
                return row.archivedAtMs != nil
            }
        }
        return matching.map(mockItem(_:)).sorted { a, b in
            let aSnoozed = a.snoozedUntilMs.map { Double($0) > now } ?? false
            let bSnoozed = b.snoozedUntilMs.map { Double($0) > now } ?? false
            if aSnoozed != bSnoozed { return !aSnoozed }
            switch (a.dueAtMs, b.dueAtMs) {
            case let (lhs?, rhs?) where lhs != rhs: return lhs < rhs
            case (nil, _?): return false
            case (_?, nil): return true
            default: break
            }
            if a.priority != b.priority { return a.priority.rawValue > b.priority.rawValue }
            return a.createdAtMs > b.createdAtMs
        }
    }

    func item(id: String) async throws -> FollowUpItem? {
        followUps.first { $0.id == id }.map(mockItem(_:))
    }

    private func mockItem(_ row: FollowUp) -> FollowUpItem {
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
            sourceConversationTitle: row.sourceConversationId.flatMap { id in
                conversations.first { $0.id == id }?.title
            },
            sourceSegmentId: row.sourceSegmentId,
            sourceStartMs: row.sourceStartMs,
            sourceEndMs: row.sourceEndMs,
            stage: row.stage,
            decidedAtMs: row.decidedAtMs,
            saidAtMs: row.sourceWall?.startMs,
            appleId: row.appleId
                ?? (ReminderHomeSources.current.preferences.home == .apple && row.stage == .reminder
                    ? "demo-\(row.id)" : nil))
    }

    /// Oldest first, as `FollowUpStore` orders the review queue.
    func reviewQueue() async throws -> [FollowUpItem] {
        followUps
            .filter { $0.stage == .suggested && $0.archivedAtMs == nil && !$0.done }
            .map(mockItem(_:))
            .sorted { ($0.saidAtMs ?? $0.createdAtMs) < ($1.saidAtMs ?? $1.createdAtMs) }
    }

    func decided(fromMs: Int64, toMs: Int64) async throws -> [FollowUpItem] {
        followUps
            .filter { row in
                guard let decided = row.decidedAtMs, row.stage != .suggested, row.origin == .ai
                else { return false }
                return decided >= fromMs && decided < toMs
            }
            .map(mockItem(_:))
            .sorted { ($0.saidAtMs ?? $0.createdAtMs) < ($1.saidAtMs ?? $1.createdAtMs) }
    }

    func items(conversationId: String) async throws -> [FollowUpItem] {
        followUps.filter { $0.sourceConversationId == conversationId }.map(mockItem(_:))
    }

    func setStage(id: String, stage: FollowUpStage) async throws {
        mutate(id) {
            $0.stage = stage
            $0.decidedAtMs = stage == .suggested ? nil : Int64(Date().timeIntervalSince1970 * 1000)
            $0.archivedAtMs = nil
        }
    }

    @discardableResult
    func add(text: String, dueAtMs: Int64?) async throws -> String {
        let id = UUID().uuidString.lowercased()
        followUps.append(
            FollowUp(
                id: id, text: text, done: false, sourceConversationId: nil,
                sourceSegmentId: nil, createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                dueAtMs: dueAtMs, origin: .user))
        changed()
        return id
    }

    func setDone(id: String, done: Bool) async throws {
        mutate(id) {
            $0.done = done
            $0.completedAtMs = done ? Int64(Date().timeIntervalSince1970 * 1000) : nil
            $0.archivedAtMs = nil
        }
    }

    func setText(id: String, text: String) async throws {
        mutate(id) {
            $0.text = text
            $0.editedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        }
    }

    func setDue(id: String, dueAtMs: Int64?) async throws {
        mutate(id) { $0.dueAtMs = dueAtMs }
    }

    func setReviewDetails(id: String, text: String, dueAtMs: Int64?, priority: FollowUpPriority) async throws {
        guard followUps.contains(where: { $0.id == id && $0.stage == .suggested }) else {
            throw FollowUpReviewEditError.unavailable
        }
        mutate(id) {
            $0.text = text
            $0.dueAtMs = dueAtMs
            $0.priority = priority
            $0.editedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        }
    }

    func setPriority(id: String, priority: FollowUpPriority) async throws {
        mutate(id) { $0.priority = priority }
    }

    func snooze(id: String, untilMs: Int64?) async throws {
        mutate(id) {
            $0.snoozedUntilMs = untilMs
            $0.archivedAtMs = nil
        }
    }

    func setArchived(id: String, archived: Bool) async throws {
        mutate(id) {
            $0.archivedAtMs = archived ? Int64(Date().timeIntervalSince1970 * 1000) : nil
        }
    }

    func delete(id: String) async throws {
        followUps.removeAll { $0.id == id }
        changed()
    }

    func restore(_ item: FollowUpItem) async throws {
        followUps.removeAll { $0.id == item.id }
        followUps.append(
            FollowUp(
                id: item.id, text: item.text, done: item.done,
                sourceConversationId: item.sourceConversationId,
                sourceSegmentId: item.sourceSegmentId, createdAtMs: item.createdAtMs,
                quote: item.quote, why: item.why, dueAtMs: item.dueAtMs,
                priority: item.priority, sourceStartMs: item.sourceStartMs,
                sourceEndMs: item.sourceEndMs, completedAtMs: item.completedAtMs,
                archivedAtMs: item.archivedAtMs, snoozedUntilMs: item.snoozedUntilMs,
                origin: item.origin, stage: item.stage, decidedAtMs: item.decidedAtMs))
        changed()
    }

    func source(of id: String) async -> CitationTarget? {
        guard let row = followUps.first(where: { $0.id == id }),
            let conversationId = row.sourceConversationId,
            let conversation = conversations.first(where: { $0.id == conversationId })
        else { return nil }
        return CitationTarget(
            conversationId: conversationId,
            conversationTitle: conversation.title,
            focus: TranscriptFocus(segmentId: row.sourceSegmentId ?? conversationId),
            mediaOffsetMs: row.sourceStartMs,
            startedAt: conversation.start)
    }

    func followUpUpdates() -> AsyncStream<Void> { world.updates() }

    var automaticProposalsEnabled: Bool { true }

    /// The artboard shows the cloud case; the on-device banner has its own preview rather than
    /// being the default every screenshot inherits.
    var proposalsAreOnDevice: Bool { false }

    private func mutate(_ id: String, _ change: (inout FollowUp) -> Void) {
        guard let index = followUps.firstIndex(where: { $0.id == id }) else { return }
        change(&followUps[index])
        changed()
    }
}
