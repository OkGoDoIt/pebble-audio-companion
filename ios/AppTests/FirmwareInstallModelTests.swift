import Firmware
import Foundation
import Testing

/// The install flow on a watch that has not said which one it is: nothing is offered, downloaded,
/// or sent until its owner answers, and a wrong answer can be taken back after the file was sent,
/// because the Pebble app refuses another watch's file without a word.
@Suite("firmware install flow") @MainActor
struct FirmwareInstallModelTests {

    private struct Feed: FirmwareFeedFetching {
        let feed: FirmwareFeed
        func fetch(from source: URL) async throws -> FirmwareFeed { feed }
    }

    private func release(_ hardware: FirmwareHardware, _ board: FirmwareBoard) throws -> FirmwareRelease {
        FirmwareRelease(
            version: try #require(FirmwareVersion("v4.48.0-1700-g1a2b3c4d5")), board: board,
            hardware: hardware, assetURL: URL(string: "https://example.invalid/fw.pbz")!,
            sizeBytes: 1_000, sha256: String(repeating: "a", count: 64)
        )
    }

    private func model(_ watch: ConnectedWatchIdentity) throws -> FirmwareInstallModel {
        let feed = FirmwareFeed(releases: [
            try release(.obelixPVT, .pebbleTime2), try release(.getafixDVT2, .pebbleRound2),
        ])
        return FirmwareInstallModel(
            firmware: FirmwareUpdateModel(
                source: URL(string: "https://example.invalid/firmware.json"),
                fetcher: Feed(feed: feed),
                handoffLog: UserDefaultsFirmwareHandoffLog(
                    defaults: UserDefaults(suiteName: "fw-install-\(UUID().uuidString)")!
                ),
                cache: nil, watch: { watch }
            )
        )
    }

    @Test func anUnknownWatchIsAskedAboutFirstAndTheAnswerCanBeTakenBack() async throws {
        let install = try model(ConnectedWatchIdentity(watchId: "quiet"))
        await install.prepare()
        #expect(install.stage == .askingWatch)
        #expect(install.release == nil)
        install.install()
        #expect(install.firmware.download == .idle, "nothing to download yet")

        install.firmware.chooseWatch(.obelixPVT)
        #expect(install.stage == .offer)
        #expect(install.release?.hardware == .obelixPVT)

        install.handle(.openedIn(bundleIdentifier: "com.example.files"))
        #expect(install.stage == .waiting)
        #expect(install.sentElsewhere)

        install.changeWatch()
        #expect(install.stage == .askingWatch)
        #expect(!install.sentElsewhere)
        install.firmware.chooseWatch(.getafixDVT2)
        #expect(install.stage == .offer)
        #expect(install.release?.hardware == .getafixDVT2)
    }

    @Test func aWatchThatNamesItselfIsNeverAsked() async throws {
        let install = try model(ConnectedWatchIdentity(hardwareRevision: "getafix_dvt2"))
        await install.prepare()
        #expect(install.stage == .offer)
        #expect(install.release?.hardware == .getafixDVT2)
        #expect(!install.firmware.isHardwareAnswered)
    }
}
