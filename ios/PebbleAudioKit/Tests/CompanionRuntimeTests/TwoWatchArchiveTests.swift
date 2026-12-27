import AppDB
import CompanionRuntime
import Foundation
import SegmentStore
import Testing

// What the archive says about a conversation two watches recorded: a hole one of them had and the
// other filled is not missing.

@Suite("Exporting a conversation two watches recorded")
struct TwoWatchArchiveTests {
    private func at(_ minutes: Double) -> Int64 {
        TwoWatch.morning + Int64(minutes * Double(TwoWatch.minute))
    }

    private func holes(_ segments: [SegmentMeta]) throws -> [ArchiveGap] {
        let grouping = ConversationGrouper.groupDetailed(
            segments: segments, pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC",
            contributions: SourceOverlap.contributions(segments: segments, use: .firstWatchOnly))
        #expect(grouping.conversations.count == 1)
        let byId = Dictionary(uniqueKeysWithValues: segments.map { ($0.segmentId, $0) })
        let pieces = try #require(grouping.conversations.first).members.compactMap { member in
            byId[member.segmentId].map {
                ArchiveExport.Piece(member: member, meta: $0, transcript: nil)
            }
        }
        return ArchiveExport.holes(pieces, window: at(0)..<at(20))
    }

    @Test("a hole the other watch filled is not missing, and its own holes say nothing where it was not needed")
    func filled() throws {
        let a = TwoWatch.recording(
            "a", watch: nil, from: at(0), to: at(20), holes: [.lost(at(5), at(7))])
        let b = TwoWatch.recording(
            "b", watch: "w2", from: at(4), to: at(9),
            holes: [.lost(at(4.2), at(4.5)), .quiet(at(8), at(8.5))])
        #expect(try holes([a]).map(\.kind) == [.lost])
        #expect(try holes([a, b]).isEmpty)
    }

    @Test("what neither watch heard is missing, and only that")
    func partlyFilled() throws {
        let a = TwoWatch.recording(
            "a", watch: nil, from: at(0), to: at(20), holes: [.lost(at(5), at(8))])
        let b = TwoWatch.recording("b", watch: "w2", from: at(4), to: at(7))
        let left = try holes([a, b])
        #expect(left.map(\.kind) == [.lost])
        #expect(left.map(\.startMs) == [at(7)])
        #expect(left.map(\.endMs) == [at(8)])
    }
}
