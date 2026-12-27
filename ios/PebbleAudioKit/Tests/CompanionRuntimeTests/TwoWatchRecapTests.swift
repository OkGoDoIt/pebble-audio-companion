import AppDB
import Foundation
import Intelligence
import SegmentStore
import Testing
import Transcription

// A day two watches recorded is told once: the recap reads the part of each recording the
// conversations are made from.

@Suite("The recap of a day two watches recorded")
struct TwoWatchRecapTests {
    private func at(_ minutes: Double) -> Int64 {
        TwoWatch.morning + Int64(minutes * Double(TwoWatch.minute))
    }

    /// The day as the engine sees it, and what it was asked to read.
    private final class Day: @unchecked Sendable {
        private let lock = NSLock()
        private var _segments: [SegmentMeta] = []
        private var _use = WatchUseTimeline.firstWatchOnly
        private var _deleted: [DeletedMinutes] = []
        private var _read: [[TranscriptExcerpt]] = []
        private var _nowMs: Int64 = TwoWatch.morning + 2 * TwoWatch.hour

        var segments: [SegmentMeta] {
            get { lock.withLock { _segments } }
            set { lock.withLock { _segments = newValue } }
        }
        var use: WatchUseTimeline {
            get { lock.withLock { _use } }
            set { lock.withLock { _use = newValue } }
        }
        var deleted: [DeletedMinutes] {
            get { lock.withLock { _deleted } }
            set { lock.withLock { _deleted = newValue } }
        }
        var nowMs: Int64 {
            get { lock.withLock { _nowMs } }
            set { lock.withLock { _nowMs = newValue } }
        }
        var read: [[TranscriptExcerpt]] { lock.withLock { _read } }

        /// One turn at the top of every wall minute, saying which: what both watches hear.
        func transcript(_ member: ConversationMember) -> String? {
            guard let meta = segments.first(where: { $0.segmentId == member.segmentId }) else {
                return nil
            }
            let first = (meta.startWallMs - TwoWatch.morning) / TwoWatch.minute
            let minutes = SegmentMediaClock(meta).wallSpanMs / TwoWatch.minute
            let turns = (0..<minutes).map { minute in
                TranscriptSegment(
                    text: "m\(first + minute)", startMs: minute * TwoWatch.minute,
                    endMs: minute * TwoWatch.minute + 8_000)
            }
            return SegmentTranscript(
                segmentId: meta.segmentId, text: turns.map(\.text).joined(separator: " "),
                modeUsed: .remoteOnly, providerId: "fake", createdAtMs: 0, segments: turns
            ).piece(member).text
        }

        func run(_ request: AiRunRequest) -> RoutedAiResult {
            lock.withLock {
                _read.append(request.transcripts)
                return RoutedAiResult(
                    text: "Recap \(_read.count)", modeUsed: .localOnly, providerId: "fake",
                    modelUsed: "fake", inputTokens: nil, outputTokens: nil)
            }
        }
    }

    private func engine(_ day: Day) throws -> DailyRecapEngine {
        DailyRecapEngine(
            listSegments: { day.segments },
            transcriptTextOf: { day.transcript($0) },
            contributions: {
                SourceOverlap.contributions(
                    segments: day.segments, use: day.use, deleted: day.deleted)
            },
            store: DailyRecapStore(db: try AppDatabase.inMemory(), nowMs: { day.nowMs }),
            run: { day.run($0) },
            prompt: AiPromptTemplates.dailySummary,
            fallbackTimeZoneID: "UTC",
            nowMs: { day.nowMs })
    }

    /// Every minute the recap was given, in the order it was given them.
    private func minutes(_ excerpts: [TranscriptExcerpt]?) -> [Int] {
        (excerpts ?? []).flatMap { $0.text.split(separator: " ") }.compactMap { Int($0.dropFirst()) }
    }

    @Test("minutes both watches recorded around a swap are read once, in order")
    func swap() async throws {
        let day = Day()
        day.segments = [
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(20)),
            TwoWatch.recording("b", watch: "w2", from: at(10), to: at(30)),
        ]
        day.use = WatchUseTimeline([
            WatchUseInterval(id: 1, watchId: "w2", startMs: at(15), reason: "test")
        ])
        try await engine(day).refreshDigests()
        #expect(minutes(day.read.first) == Array(0..<30))
        #expect(day.read.first?.map(\.timeLabel) == ["2026-06-10 09:00", "2026-06-10 09:15"])
    }

    @Test("the other watch's minutes are read where the loss they fill is")
    func filledLoss() async throws {
        let day = Day()
        day.segments = [
            TwoWatch.recording(
                "a", watch: nil, from: at(0), to: at(20), holes: [.lost(at(5), at(8))]),
            TwoWatch.recording("b", watch: "w2", from: at(0), to: at(20)),
        ]
        try await engine(day).refreshDigests()
        #expect(day.read.first?.map(\.segmentId) == ["a", "b", "a"])
    }

    @Test("minutes deleted from one watch are not read from the other")
    func deleted() async throws {
        let day = Day()
        day.segments = [TwoWatch.recording("b", watch: "w2", from: at(0), to: at(20))]
        day.deleted = [DeletedMinutes(watchId: "w1", startMs: at(5), endMs: at(10))]
        try await engine(day).refreshDigests()
        let read = minutes(day.read.first)
        #expect(!read.isEmpty)
        #expect(read.allSatisfy { !(5..<10).contains($0) })
    }

    @Test("a covered recording asks for no new recap, and one that comes back does")
    func comesBack() async throws {
        let day = Day()
        let a = TwoWatch.recording("a", watch: nil, from: at(0), to: at(20))
        let b = TwoWatch.recording("b", watch: "w2", from: at(5), to: at(15))
        day.segments = [a]
        let engine = try engine(day)
        try await engine.refreshDigests()
        #expect(day.read.count == 1)

        day.segments = [a, b]
        day.nowMs += TwoWatch.hour
        try await engine.refreshDigests()
        #expect(day.read.count == 1)

        day.use = WatchUseTimeline([
            WatchUseInterval(id: 1, watchId: "w2", startMs: at(0), reason: "test")
        ])
        day.nowMs += TwoWatch.hour
        try await engine.refreshDigests()
        #expect(day.read.count == 2)
        #expect(minutes(day.read.last) == Array(0..<20))
    }
}
