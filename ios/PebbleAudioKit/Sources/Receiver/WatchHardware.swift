import CryptoKit
import Foundation

/// What a watch says about which watch it is: from its Device Information Service once connected,
/// and from its advertisement while it can be discovered.
public struct WatchHardware: Codable, Equatable, Sendable {
    /// The board its firmware is built for, spelled as a firmware bundle spells it
    /// (`obelix_pvt`, `getafix_dvt2`). What an update has to match.
    public var revision: String?
    /// The factory's model number: the board without its revision ("getafix"). The one thing a watch
    /// on official firmware says about its model once it is connected.
    public var modelNumber: String?
    /// The platform number in its advertisement. Known only if it was seen while discoverable.
    public var platform: UInt8?
    /// Stands for the serial number, which is not kept. See `hash(serial:)`.
    public var serialHash: String?

    public init(
        revision: String? = nil, modelNumber: String? = nil, platform: UInt8? = nil,
        serialHash: String? = nil
    ) {
        self.revision = revision
        self.modelNumber = modelNumber
        self.platform = platform
        self.serialHash = serialHash
    }

    /// The shape of its screen, or nil when nothing it said settles that.
    public var shape: WatchShape? {
        for board in [revision, modelNumber].compactMap({ $0?.lowercased() }) {
            if board.hasPrefix("getafix") { return .round }
            if board.hasPrefix("obelix") { return .rectangular }
        }
        return platform.flatMap(WatchShape.init(platform:))
    }

    /// Its battery is small enough for sending audio as it is heard to be felt. The Round 2's is.
    public var hasSmallBattery: Bool { shape == .round }

    /// The only board whose audio firmware was ever published without saying which board it is.
    static let unnamedRevision = "obelix_pvt"

    /// Takes in a Hardware Revision String read from a watch.
    ///
    /// Empty from one that offers the audio service means a build from before ours said, and every
    /// one of those was for this one board. From any other it means nothing: official firmware
    /// leaves it empty on every watch. And iOS can answer from a list of a watch's contents it saved before a flash, so an empty
    /// value never overrules anything the watch has said about itself.
    mutating func note(revision text: String?, offersAudio: Bool = true) {
        if let text, !text.isEmpty {
            revision = text
        } else if offersAudio, revision == nil, shape != .round {
            revision = Self.unnamedRevision
        }
    }

    /// A Device Information string: UTF-8, padded with NULs to the firmware's fixed field width.
    static func text(_ value: [UInt8]) -> String {
        String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A stand-in for a serial number that tells two watches apart without keeping the number.
    /// Nil for a watch that was never given one: it says the same letter twelve times.
    static func hash(serial: String) -> String? {
        let trimmed = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Set(trimmed).count > 1 else { return nil }
        return SHA256.hash(data: Data(trimmed.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The maker's part of the scan response: who (2), kind (1), serial (12), platform (1), color
    /// (1), version (3), flags (1). See `prv_set_discovery_fields` in the firmware.
    init?(manufacturerData data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 16, UInt16(bytes[0]) | UInt16(bytes[1]) << 8 == Self.vendorId,
            bytes[2] == 0
        else { return nil }
        self.init(
            platform: bytes[15],
            serialHash: Self.hash(serial: String(decoding: bytes[3..<15].prefix { $0 != 0 }, as: UTF8.self)))
    }

    static let vendorId: UInt16 = 0x0EEA
}

public enum WatchShape: String, Codable, Sendable {
    case rectangular
    case round

    /// By `FirmwareMetadataPlatform`: 15 to 18 are rectangular, 19 to 21 the round one.
    init?(platform: UInt8) {
        switch platform {
        case 15...18: self = .rectangular
        case 19...21: self = .round
        default: return nil
        }
    }
}
