import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

/// The first launch on a phone that used the build before there could be two watches. What that
/// build left behind is written here as it wrote it: two preferences, one resume file, and
/// sidecars that name no watch.
@Suite struct UpgradeTests {
    private static let start: Int64 = 1_781_082_000_000
    private let stream: UInt32 = 0x5EED_0001
    private let peer = UUID()

    /// A recording interrupted a minute before the upgrade, by the app being replaced.
    private func leftBehind() async throws -> (root: URL, defaults: UserDefaults, suite: String, segment: String) {
        let suite = "upgrade-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(peer.uuidString, forKey: "ios_audio_companion_peripheral_identifier")
        defaults.set("Pebble 4F21", forKey: "ios_audio_companion_peripheral_name")

        let store = SegmentStore(root: root, nowMs: { Self.start - 60_000 })
        let sink = store.sink(for: .first)
        try await sink.openSegment(
            start: StreamStart(
                protocolVersion: 1, streamId: stream, codecIdRaw: 1, channels: 1, frameSamples: 320,
                sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
                startTimeMs: UInt64(Self.start - 120_000), startMonotonicMs: 1, flags: 0),
            receivedAtMs: Self.start - 120_000,
            provenance: SegmentProvenance(
                fwVersionPacked: FakeAudioGattLink.defaultInfo().fwVersionPacked, protocolVersion: 1))
        _ = try await sink.appendFrames(streamId: stream, frames: (0..<8).map {
            SegmentFrame(
                sequence: $0, sampleIndex: UInt64($0) * 320, payload: [UInt8](repeating: 0x21, count: 12))
        })
        try await sink.closeSegment(reason: .interrupted)
        try Data(#"{"lastContiguousSequence":7,"lastSampleIndex":2560,"lastStreamId":1592590337}"#.utf8)
            .write(to: root.appendingPathComponent("receiver_state.json"))
        let id = try #require(await store.listSegments().first?.segmentId)
        return (root, defaults, suite, id)
    }

    @Test("the watch, its place in its stream, and its recordings are the first watch's, and nothing is asked again")
    func carriesOver() async throws {
        let left = try await leftBehind()
        defer { left.defaults.removePersistentDomain(forName: left.suite) }
        let sidecars = left.root.appendingPathComponent("segments", isDirectory: true)
        for file in try FileManager.default.contentsOfDirectory(at: sidecars, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" {
            #expect(try !String(contentsOf: file, encoding: .utf8).contains("watchId"))
        }

        let phone = try TwoWatchPhone(
            relaunching: left.defaults, root: left.root,
            resumeStore: { FileReceiverResumeStore(root: $0, watch: $1) }, startingAtMs: Self.start)
        #expect(phone.registry.watches.value == [
            KnownWatch(id: .first, peripheralId: peer, name: "Pebble 4F21", hasAccepted: true)
        ])
        #expect(phone.registry.active.value == ActiveWatch(id: .first))
        #expect(await FileReceiverResumeStore(root: left.root).load()
            == ReceiverResumeState(lastStreamId: stream, lastContiguousSequence: 7, lastSampleIndex: 2_560))
        #expect(await phone.stored(.first) == 8)

        // The watch comes back with the stream it had, and goes on in the same recording.
        let watch = phone.watch(.first)
        phone.links.link(.first).watchHardware.value.note(revision: "")
        phone.links.link(.first).watchFirmwareRevision.value = "v4.48.0-1590-g874d13f3d"
        watch.isMidStream(at: 8)
        await phone.watches.start()
        watch.comesIntoReach()
        await phone.pass(2_000)
        watch.sends(4)
        await phone.pass(1_000)
        #expect(phone.watches.list.value.map(\.id) == [.first])
        #expect(phone.row(.first)?.isRecording == true)
        #expect(await phone.recordings(.first).map(\.segmentId) == [left.segment])
        #expect(await phone.stored(.first) == 12)
        #expect(await phone.recordings(.first).first?.gaps.isEmpty == true)
        #expect(await phone.recordings(.first).first?.capturedBy
            == CapturedByMeta(hardware: "obelix_pvt", firmware: "v4.48.0-1590-g874d13f3d"))
        #expect(watch.requests.compactMap { ($0 as? AuthRequest)?.receiverId }
            == [Array(repeating: 7, count: 32)], "one receiver key for every watch, the one it had")
        #expect(watch.count(of: EnableRequest.self) == 0)
        #expect(watch.count(of: PauseRequest.self) == 0)
        #expect(phone.onRecord.value.isEmpty)
        #expect(phone.links.link(.first).forgets == 0)
    }
}
