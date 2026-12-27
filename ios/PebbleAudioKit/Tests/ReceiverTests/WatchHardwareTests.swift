import Foundation
import SegmentStore
import Testing

@testable import Receiver

/// Which board a watch is decides which firmware it is offered, so a wrong answer is worse than
/// none.
@Suite struct WatchHardwareTests {
    @Test("a watch says its own board, and its shape follows")
    func theWatchSaysItsBoard() {
        for (revision, shape) in [("obelix_pvt", WatchShape.rectangular), ("getafix_dvt2", .round)] {
            var hardware = WatchHardware()
            hardware.note(revision: revision)
            #expect(hardware.revision == revision)
            #expect(hardware.shape == shape)
        }
        var other = WatchHardware()
        other.note(revision: "somethingnew_evt")
        #expect(other.revision == "somethingnew_evt" && other.shape == nil)
    }

    @Test("a watch whose audio firmware does not say is the one board it was published for")
    func anUnnamedBoard() {
        for text in [nil, ""] as [String?] {
            var hardware = WatchHardware()
            hardware.note(revision: text)
            #expect(hardware.revision == "obelix_pvt")
        }
    }

    /// Official firmware leaves the revision empty on every watch and gives only the factory's model
    /// number. The empty revision must not make a round watch the other board.
    @Test("a watch on official firmware is known by its model number alone")
    func officialFirmware() {
        for (model, shape) in [("obelix", WatchShape.rectangular), ("getafix", .round)] {
            var hardware = WatchHardware(modelNumber: model)
            hardware.note(revision: "", offersAudio: false)
            #expect(hardware.revision == nil)
            #expect(hardware.shape == shape)
        }
        var silent = WatchHardware()
        silent.note(revision: nil, offersAudio: false)
        #expect(silent == WatchHardware())
    }

    /// iOS can answer from what it saved before a flash. An empty answer from there must not turn
    /// a round watch into one that is offered the other's firmware.
    @Test("saying nothing never overrules what the watch has said")
    func silenceOverrulesNothing() {
        var named = WatchHardware(revision: "getafix_dvt2")
        named.note(revision: nil)
        #expect(named.revision == "getafix_dvt2")
        for platform in [19, 20, 21] as [UInt8] {
            var advertised = WatchHardware(platform: platform)
            advertised.note(revision: "")
            #expect(advertised.revision == nil)
            #expect(advertised.shape == .round)
        }
        var assumed = WatchHardware(revision: "obelix_pvt")
        assumed.note(revision: "getafix_dvt2")
        #expect(assumed.revision == "getafix_dvt2")
    }

    /// The bytes the firmware's own advertising test expects, with this board's number.
    private func scanResponse(platform: UInt8, serial: String = "Q123456789AB") -> Data {
        Data([0xEA, 0x0E, 0x00] + Array(serial.utf8) + [platform, 1, 9, 8, 7, 0])
    }

    @Test("the advertisement gives the platform and tells two watches apart")
    func theAdvertisement() throws {
        let round = try #require(WatchHardware(manufacturerData: scanResponse(platform: 21)))
        #expect(round.platform == 21 && round.shape == .round)
        #expect(round.serialHash == WatchHardware.hash(serial: "Q123456789AB"))
        #expect(round.serialHash?.contains("Q123") == false)
        let square = try #require(
            WatchHardware(manufacturerData: scanResponse(platform: 18, serial: "Q123456789AC")))
        #expect(square.shape == .rectangular)
        #expect(square.serialHash != round.serialHash)
    }

    @Test("anything that is not ours is left alone")
    func otherAdvertisements() {
        let ours = scanResponse(platform: 21)
        #expect(WatchHardware(manufacturerData: ours.prefix(15)) == nil)
        #expect(WatchHardware(manufacturerData: Data([0x4C, 0x00]) + ours.dropFirst(2)) == nil)
        #expect(WatchHardware(manufacturerData: ours.prefix(2) + Data([1]) + ours.dropFirst(3)) == nil)
        #expect(WatchHardware(manufacturerData: Data()) == nil)
        // A watch that was never given a serial number says this, and so does the next one.
        #expect(WatchHardware.hash(serial: "XXXXXXXXXXXX") == nil)
        #expect(WatchHardware.hash(serial: " ") == nil)
    }

    @Test("a serial number settles whether two watches are the same one")
    func serialsDecide() {
        let mine = WatchPeer(id: UUID(), name: "Dana's Watch", serialHash: "aa")
        #expect(!WatchPeerChoice.accepts(
            WatchPeer(id: UUID(), name: "Dana's Watch", serialHash: "bb"), bound: mine))
        #expect(WatchPeerChoice.accepts(
            WatchPeer(id: UUID(), name: "Renamed", serialHash: "aa"), bound: mine))
        #expect(WatchPeerChoice.accepts(WatchPeer(id: UUID(), name: "Dana's Watch"), bound: mine))
        #expect(WatchPeerChoice.accepts(WatchPeer(id: mine.id, name: "Renamed"), bound: mine))
    }

    @Test("what a watch said is kept with it, and dropped with it")
    func keptInTheList() throws {
        let suite = "watch-hardware-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = WatchRegistry(defaults: defaults)
        let id = UUID()
        let hardware = WatchHardware(revision: "obelix_pvt", modelNumber: "V1", platform: 18, serialHash: "aa")
        registry.update(.first) { $0.peripheralId = id; $0.hardware = hardware }
        #expect(WatchRegistry(defaults: defaults).watch(.first)?.hardware == hardware)
        #expect(registry.watch(.first)?.peer == WatchPeer(id: id, serialHash: "aa"))

        // An older build moved the first place to another watch.
        defaults.set(UUID().uuidString, forKey: "ios_audio_companion_peripheral_identifier")
        #expect(WatchRegistry(defaults: defaults).watch(.first)?.hardware == nil)
    }
}
