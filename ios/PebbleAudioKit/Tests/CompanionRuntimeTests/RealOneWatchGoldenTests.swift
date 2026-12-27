import CryptoKit
import Foundation
import SegmentStore
import StatusUI
import Testing

@testable import AppDB
@testable import CompanionRuntime

// One watch's library, written out as text: what the grouper makes of it, what each day's
// coverage says, how every gap record is classified and described, and which holes the archive
// exports. Run on two builds over the same backup and compare the files: a change meant for a
// second watch must leave every line as it was.
//
//   PEBBLE_GOLDEN_BACKUP=<backup root>  PEBBLE_GOLDEN_OUT=<file to write>
//
// The output is a person's library, so it is written only where the caller says.

private let goldenEnv = ProcessInfo.processInfo.environment
private let goldenBackup = goldenEnv["PEBBLE_GOLDEN_BACKUP"]
private let goldenOut = goldenEnv["PEBBLE_GOLDEN_OUT"]

private struct GoldenTranscript: Decodable {
    struct Turn: Decodable {
        var startMs: Int64
        var endMs: Int64
        var text: String?
        var speaker: String?
    }
    var segments: [Turn]?
}

@Suite(
    "One watch's library, written out for comparison",
    .enabled(if: goldenBackup != nil && goldenOut != nil, "set PEBBLE_GOLDEN_BACKUP and PEBBLE_GOLDEN_OUT"))
struct RealOneWatchGoldenTests {
    @Test func writeTheLibraryOut() async throws {
        let root = URL(fileURLWithPath: try #require(goldenBackup))
        let out = URL(fileURLWithPath: try #require(goldenOut))
        let metas = SegmentFileReader(root: root).listSegments()
        try #require(!metas.isEmpty)
        let decoder = JSONDecoder()
        var evidence: [String: SegmentSpeechEvidence] = [:]
        for meta in metas {
            let url = root.appendingPathComponent(
                "transcription/transcripts/\(meta.segmentId).transcript.json")
            let speech = (try? Data(contentsOf: url))
                .flatMap { try? decoder.decode(GoldenTranscript.self, from: $0) }
                .map {
                    ($0.segments ?? []).map {
                        SpeechSpan(startMs: $0.startMs, endMs: $0.endMs, text: $0.text ?? "", speaker: $0.speaker)
                    }
                }
            evidence[meta.segmentId] = SegmentSpeechEvidence.of(meta, transcriptSpeech: speech)
        }
        var lines: [String] = ["segments \(metas.count)"]

        for policy in [("default", BoundaryPolicy.default), ("structural", .structuralOnly), ("quiet", .quietOnly)] {
            let grouped = ConversationGrouper.group(
                segments: metas, pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC",
                evidence: evidence, policy: policy.1)
            lines.append("grouping \(policy.0) \(grouped.count)")
            for conversation in grouped {
                let pieces = conversation.members.map {
                    "\($0.segmentId)[\($0.startMediaMs.map(String.init) ?? "")..\($0.endMediaMs.map(String.init) ?? "")]"
                }.joined(separator: ",")
                lines.append(
                    "  \(conversation.id) \(conversation.startMs) \(conversation.endMs) \(conversation.timeZoneID) "
                        + "\(conversation.isLive) \(conversation.isProvisional) "
                        + "\(conversation.startReason?.rawValue ?? "-") \(pieces)")
            }
        }

        for meta in metas {
            let classifier = GapClassifier(meta.gaps)
            for gap in meta.gaps {
                lines.append(
                    "gap \(meta.segmentId) \(gap.firstMissingSampleIndex) \(gap.missingFrameCount) "
                        + "\(gap.origin) \(classifier.classify(gap)) \(gapDescription(gap))")
            }
            lines.append("placed \(meta.segmentId) \(meta.startWallMs)")
        }

        let zone = metas.compactMap(\.recordedTimeZone).last ?? "UTC"
        let inputs = metas.map { SegmentCoverageInput(meta: $0) }
        let starts = metas.map(\.startWallMs)
        let keys = Set(starts.map { LogicalDay.dateKey(forMs: $0, timeZoneID: zone) }).sorted()
        for key in keys {
            guard let bounds = LogicalDay.bounds(ofDateKey: key, timeZoneID: zone) else { continue }
            let near = inputs.filter { abs($0.meta.startWallMs - bounds.startMs) < 4 * 86_400_000 }
            let day = CoverageComputer.computeAttributed(
                dateKey: key, timeZoneID: zone, segments: near, pauses: [], nowMs: nil)
            lines.append("coverage \(key) \(day.coverage.totalRecordedMs) \(day.coverage.totalMissingMs)")
            lines += day.spansWithWatchQuiet.map { "  \($0.kind.rawValue) \($0.startMs) \($0.endMs)" }
            lines += day.lossRecords.map { "  loss \($0.segmentId) \($0.range)" }
            lines += day.watchPauseRecords.map { "  watchpause \($0.segmentId) \($0.range)" }
        }

        let byId = Dictionary(uniqueKeysWithValues: metas.map { ($0.segmentId, $0) })
        for conversation in ConversationGrouper.group(
            segments: metas, pauses: [], openSegmentIds: [], fallbackTimeZoneID: "UTC", evidence: evidence)
        {
            let pieces = conversation.members.compactMap { member in
                byId[member.segmentId].map { ArchiveExport.Piece(member: member, meta: $0, transcript: nil) }
            }
            guard conversation.endMs > conversation.startMs else { continue }
            for hole in ArchiveExport.holes(pieces, window: conversation.startMs..<conversation.endMs) {
                lines.append(
                    "hole \(conversation.id) \(hole.startMs) \(hole.endMs) \(hole.kind) \(hole.origin ?? "-")")
            }
        }
        try lines.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
        print("golden: \(lines.count) lines")
    }
}
