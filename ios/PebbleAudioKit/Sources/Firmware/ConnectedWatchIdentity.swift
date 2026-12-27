import Foundation

/// The hardware a firmware build is for, spelled the way the build's own manifest spells it
/// (`obelix_pvt`): the board, an underscore, and the board revision.
///
/// The revision counts. The official Pebble app installs a bundle only when its manifest names
/// exactly the watch's hardware, and refuses any other without saying so, so two revisions of one
/// watch are two different things to offer firmware to. A string, not an enum, for the same
/// reason as `FirmwareBoard`: the set is upstream's to change.
public struct FirmwareHardware: Sendable, Hashable, CustomStringConvertible {
    public let hwrev: String

    /// Nil for blank text: a watch that serves an empty Hardware Revision has not named itself.
    public init?(_ text: String?) {
        let hwrev = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !hwrev.isEmpty else { return nil }
        self.hwrev = hwrev
    }

    private init(known: String) { hwrev = known }

    public var description: String { hwrev }

    /// The model's name on the box, when we know one. The revision is never part of it: nothing a
    /// person can see tells two revisions apart.
    public var displayName: String? {
        FirmwareBoard(String(hwrev.prefix { $0 != "_" })).displayName
    }

    /// Pebble Time 2.
    public static let obelixPVT = FirmwareHardware(known: "obelix_pvt")
    /// Pebble Round 2, as sold.
    public static let getafixDVT2 = FirmwareHardware(known: "getafix_dvt2")
    /// An earlier Pebble Round 2. Nothing is built for it, so it is recognised only to keep the
    /// other Round 2's build away from it.
    public static let getafixDVT = FirmwareHardware(known: "getafix_dvt")

    /// What someone can pick when their watch has not said what it is: the watches there is
    /// firmware for, by the name on the box.
    public static let choices: [FirmwareHardware] = [.obelixPVT, .getafixDVT2]

    /// The hardware behind a watch's model number, which is what a watch on official firmware says.
    /// The factory writes the board alone, and each of these was sold in one revision only. Any
    /// other number is not a guess worth making.
    public init?(modelNumber: String?) {
        switch FirmwareHardware(modelNumber)?.hwrev {
        case "obelix": self = .obelixPVT
        case "getafix": self = .getafixDVT2
        default: return nil
        }
    }

    /// The hardware named by the platform byte a discoverable watch puts in its scan response.
    public init?(platformByte: UInt8) {
        switch platformByte {
        case 18: self = .obelixPVT
        case 20: self = .getafixDVT
        case 21: self = .getafixDVT2
        default: return nil
        }
    }
}

/// What the app can tell about the watch a firmware question is about.
///
/// The receiver fills in whatever it has; every field may be missing. It describes the watch the
/// screen is about even while that watch is away (restarting into a new build, say), and changes
/// when that watch does.
public struct ConnectedWatchIdentity: Sendable, Equatable {
    /// Tells this watch from every other, so what was sent to one is not remembered as sent to
    /// another. Stable across launches, and never shown.
    public var watchId: String?
    /// The Hardware Revision String of the watch's Device Information Service. Empty on builds
    /// from before our firmware served it, and on stock firmware.
    public var hardwareRevision: String?
    /// The hardware this watch named on an earlier connection.
    public var rememberedHardware: String?
    /// The platform byte of its scan response, when it was found by scanning.
    public var platformByte: UInt8?
    /// The Model Number String of its Device Information Service, which every firmware serves.
    public var modelNumber: String?
    /// The exact build, from the Firmware Revision String ("v4.41.0-678-g49b06928d").
    public var firmwareRevision: String?

    public init(
        watchId: String? = nil,
        hardwareRevision: String? = nil,
        rememberedHardware: String? = nil,
        platformByte: UInt8? = nil,
        modelNumber: String? = nil,
        firmwareRevision: String? = nil
    ) {
        self.watchId = watchId
        self.hardwareRevision = hardwareRevision
        self.rememberedHardware = rememberedHardware
        self.platformByte = platformByte
        self.modelNumber = modelNumber
        self.firmwareRevision = firmwareRevision
    }

    /// The hardware the watch itself has named, best evidence first. Nil when it has not: a
    /// build is then offered only once the person says which watch it is, never on a guess.
    public var hardware: FirmwareHardware? {
        FirmwareHardware(hardwareRevision)
            ?? FirmwareHardware(rememberedHardware)
            ?? platformByte.flatMap(FirmwareHardware.init(platformByte:))
            ?? FirmwareHardware(modelNumber: modelNumber)
    }
}
