import Foundation
import Testing

@testable import Firmware

// The feed decoder is the app's border with a document it does not control. Its job is to be
// strict — a release it cannot fully vouch for is dropped, never softened into an offer.

struct FixtureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func firmwareFixture(_ name: String) throws -> Data {
    guard let resourceURL = Bundle.module.resourceURL else {
        throw FixtureError("Bundle.module has no resourceURL")
    }
    let url = resourceURL
        .appendingPathComponent("Fixtures", isDirectory: true)
        .appendingPathComponent(name, isDirectory: false)
    guard FileManager.default.fileExists(atPath: url.path) else {
        throw FixtureError("Fixture missing at \(url.path)")
    }
    return try Data(contentsOf: url)
}

@Suite("Firmware feed decoding")
struct FirmwareFeedTests {

    @Test("A sound feed decodes every release")
    func decodesValidFeed() throws {
        let feed = try FirmwareFeed.decode(firmwareFixture("feed_valid.json"))
        #expect(feed.schemaVersion == 1)
        #expect(feed.releases.count == 5)
        #expect(feed.rejected.isEmpty)
        // Entries from before the Round 2 name no hardware, and ours were all for the one Time 2.
        #expect(latestHardware(feed, board: "obelix") == [.obelixPVT])
        // Another board that does not say which revision it is for is offered to nobody.
        #expect(latestHardware(feed, board: "asterix") == [nil])

        let latest = try #require(feed.releases.first { $0.version.raw == "v4.36.1" && $0.board == .pebbleTime2 })
        #expect(latest.board.displayName == "Pebble Time 2")
        #expect(latest.sizeBytes == 1_245_184)
        #expect(latest.sha256 == String(repeating: "1", count: 64))
        #expect(latest.prerelease == false)
        #expect(latest.publishedAt != nil)
        #expect(latest.notes.hasPrefix("Upstream 4.36.1"))
    }

    @Test("Every unverifiable release is dropped, and the drops are counted")
    func dropsUnverifiableReleases() throws {
        let feed = try FirmwareFeed.decode(firmwareFixture("feed_hostile.json"))
        // Exactly one entry in that document is sound.
        #expect(feed.releases.count == 1)
        #expect(feed.rejectedCount(for: .obelixPVT) == 5)
        #expect(feed.rejectedCount(for: .getafixDVT2) == 0)
        #expect(feed.releases[0].version.raw == "v4.35.0")

        // Specifically: nothing plaintext, nothing digest-less, nothing unorderable survived.
        #expect(!feed.releases.contains { $0.assetURL.scheme != "https" })
        #expect(feed.releases.allSatisfy { FirmwareRelease.isSHA256Hex($0.sha256) })
        #expect(!feed.releases.contains { $0.version.raw == "latest" })
    }

    private func latestHardware(_ feed: FirmwareFeed, board: String) -> Set<FirmwareHardware?> {
        Set(feed.releases.filter { $0.board.id == board }.map(\.hardware))
    }

    @Test("Each watch's builds are told apart, and a bad entry is only its own watch's news")
    func twoBoards() throws {
        let feed = try FirmwareFeed.decode(firmwareFixture("feed_two_boards.json"))
        #expect(feed.releases.map(\.hardware) == [.obelixPVT, .getafixDVT2])
        let time2 = feed.releases[0]
        let round2 = feed.releases[1]
        #expect(round2.board.displayName == "Pebble Round 2")
        // The Time 2 keeps the names an earlier version of the app filed its builds under.
        #expect(time2.id == "obelix/v4.48.0-1700-g1a2b3c4d5")
        #expect(time2.suggestedFileName == "pebble-v4.48.0-1700-g1a2b3c4d5-obelix.pbz")
        #expect(round2.id == "getafix_dvt2/v4.48.0-1690-g5d4c3b2a1")
        #expect(round2.suggestedFileName == "pebble-v4.48.0-1690-g5d4c3b2a1-getafix_dvt2.pbz")
        // One entry without a digest, named as the Round 2's; one that names no hardware at all
        // and so could be anybody's.
        #expect(feed.rejectedCount(for: .getafixDVT2) == 2)
        #expect(feed.rejectedCount(for: .obelixPVT) == 1)
    }

    @Test("A watch is what it says, then what it said, then what it advertised")
    func watchIdentity() {
        var watch = ConnectedWatchIdentity(hardwareRevision: "", platformByte: 21)
        #expect(watch.hardware == .getafixDVT2)
        watch.platformByte = 20
        #expect(watch.hardware == .getafixDVT)
        watch.rememberedHardware = "obelix_pvt"
        #expect(watch.hardware == .obelixPVT)
        watch.hardwareRevision = "getafix_dvt2"
        #expect(watch.hardware == .getafixDVT2)
        // Neither a blank revision nor a watch this app has never heard of is a guess.
        #expect(ConnectedWatchIdentity(hardwareRevision: " ", platformByte: 9).hardware == nil)
    }

    @Test("A watch on official firmware is offered the build for its model number, or none")
    func modelNumberIdentity() {
        func hardware(_ model: String, platform: UInt8? = nil) -> FirmwareHardware? {
            ConnectedWatchIdentity(hardwareRevision: "", platformByte: platform, modelNumber: model)
                .hardware
        }
        #expect(hardware("obelix") == .obelixPVT)
        #expect(hardware("getafix") == .getafixDVT2)
        // The earlier Round 2 board carries the same number, and the build is not for it.
        #expect(hardware("getafix", platform: 20) == .getafixDVT)
        for other in ["", "asterix", "getafix_evt", "snowy"] { #expect(hardware(other) == nil) }
    }

    @Test("A newer schema is refused whole rather than guessed at")
    func refusesFutureSchema() throws {
        let data = try firmwareFixture("feed_future_schema.json")
        #expect(throws: FirmwareFeedError.self) { try FirmwareFeed.decode(data) }
    }

    @Test("A document that is not the feed at all is a clean error")
    func rejectsGarbage() {
        #expect(throws: FirmwareFeedError.self) { try FirmwareFeed.decode(Data("not json".utf8)) }
        #expect(throws: FirmwareFeedError.self) { try FirmwareFeed.decode(Data("{}".utf8)) }
    }

    @Test("Digest validation accepts exactly 64 lowercase hex characters")
    func digestShape() {
        #expect(FirmwareRelease.isSHA256Hex(String(repeating: "a", count: 64)))
        #expect(FirmwareRelease.isSHA256Hex(String(repeating: "0", count: 64)))
        #expect(!FirmwareRelease.isSHA256Hex(String(repeating: "A", count: 64)))  // uppercase
        #expect(!FirmwareRelease.isSHA256Hex(String(repeating: "a", count: 63)))
        #expect(!FirmwareRelease.isSHA256Hex(String(repeating: "a", count: 65)))
        #expect(!FirmwareRelease.isSHA256Hex("sha256:" + String(repeating: "a", count: 57)))
        #expect(!FirmwareRelease.isSHA256Hex(String(repeating: "g", count: 64)))  // not hex
        #expect(!FirmwareRelease.isSHA256Hex(""))
    }

    @Test("The download is named with the .pbz suffix the Pebble app routes on")
    func fileNameCarriesTheSuffix() throws {
        let feed = try FirmwareFeed.decode(firmwareFixture("feed_valid.json"))
        for release in feed.releases {
            #expect(release.suggestedFileName.hasSuffix(".pbz"))
            #expect(!release.suggestedFileName.contains("/"))
            #expect(!release.suggestedFileName.contains(" "))
        }
        let named = FirmwareRelease(
            version: try #require(FirmwareVersion("4.36.1+audio 3/beta")),
            board: FirmwareBoard("obelix"),
            assetURL: URL(string: "https://example.invalid/a.pbz")!,
            sha256: String(repeating: "a", count: 64)
        )
        // Path separators and spaces are scrubbed; the suffix survives.
        #expect(named.suggestedFileName == "pebble-4.36.1-audio-3-beta-obelix.pbz")
    }

    @Test("Boards normalise, so 'Obelix' and 'obelix ' are one board")
    func boardNormalisation() {
        #expect(FirmwareBoard("Obelix") == FirmwareBoard("obelix"))
        #expect(FirmwareBoard(" obelix ") == .pebbleTime2)
        #expect(FirmwareBoard("obelix").displayName == "Pebble Time 2")
        #expect(FirmwareBoard("something-new").displayName == nil)
    }

    @Test("A release round-trips through encode and decode")
    func roundTrip() throws {
        let feed = try FirmwareFeed.decode(firmwareFixture("feed_valid.json"))
        let boards = try FirmwareFeed.decode(firmwareFixture("feed_two_boards.json"))
        for original in feed.releases + boards.releases {
            let data = try JSONEncoder().encode(original)
            #expect(try JSONDecoder().decode(FirmwareRelease.self, from: data) == original)
        }
    }
}
