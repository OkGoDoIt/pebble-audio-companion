import AudioCodec
import Foundation
import Receiver
import WireProtocol

/// What a two-microphone clip was a recording of. The raw value is the clip's `condition`, in its
/// file name and its JSON, so it never changes.
public enum DualMicCondition: String, CaseIterable, Codable, Sendable, Identifiable {
    case quietRoom = "quiet_room"
    case noisyRoom = "noisy_room"
    case walking
    case acrossRoom = "across_the_room"
    case conversation
    case speakerPlayback = "speaker_playback"
    case findMicrophones = "find_the_microphones"

    public var id: String { rawValue }

    /// How long a recording runs unless it is ended early.
    public var seconds: Int {
        switch self {
        case .quietRoom, .noisyRoom, .walking, .acrossRoom, .conversation, .speakerPlayback:
            // All the watch will take: a passage is about 40 seconds of reading, and a slow
            // reader is not cut off. Done ends it early.
            ProtocolConstants.dualMicTestMaxSeconds
        case .findMicrophones: 30
        }
    }

    /// Whether there is something to read aloud.
    public var hasPassage: Bool {
        switch self {
        case .quietRoom, .noisyRoom, .walking, .acrossRoom: true
        case .conversation, .speakerPlayback, .findMicrophones: false
        }
    }

    /// Whether clips can be recorded one after another until stopped.
    public var canRepeat: Bool {
        switch self {
        case .conversation, .speakerPlayback: true
        case .quietRoom, .noisyRoom, .walking, .acrossRoom, .findMicrophones: false
        }
    }

    /// The passage to read next: the first one with the fewest clips under this condition, so
    /// each is read once before any is read twice, and a deleted clip's passage comes back.
    public func nextPassage(after clips: [DualMicClip]) -> DualMicPassage? {
        guard hasPassage else { return nil }
        var reads: [String: Int] = [:]
        for clip in clips where clip.info.condition == rawValue {
            if let id = clip.info.passageId { reads[id, default: 0] += 1 }
        }
        // `min` keeps the first of equals.
        return DualMicPassage.all.min { reads[$0.id, default: 0] < reads[$1.id, default: 0] }
    }
}

/// The JSON beside a clip's WAV: everything needed to use the sound without this app.
public struct DualMicClipInfo: Codable, Equatable, Sendable {
    public var schema = 1
    public var clipId: UInt32
    public var condition: String
    public var passageId: String?
    /// The exact words that were on the screen.
    public var referenceText: String?
    public var channels: Int
    public var sampleRateHz: Int
    /// Samples per channel.
    public var frames: Int
    public var gainMdb: Int
    public var droppedMs: Int
    public var overruns: Int
    /// `DUAL_MIC_STATE.detail` of the finished clip (spec 4.9).
    public var endDetail: Int
    /// What the watch said the clip's CRC-32 is.
    public var crc32: UInt32
    /// Whether the audio in the WAV has it.
    public var crcOk: Bool
    public var startWallMs: UInt64
    public var watchFirmware: String?
    /// Which model: each has its microphones in other places.
    public var watchHardware: String?
    public var appBuild: String

    enum CodingKeys: String, CodingKey {
        case schema
        case clipId = "clip_id"
        case condition
        case passageId = "passage_id"
        case referenceText = "reference_text"
        case channels
        case sampleRateHz = "sample_rate_hz"
        case frames
        case gainMdb = "gain_mdb"
        case droppedMs = "dropped_ms"
        case overruns
        case endDetail = "end_detail"
        case crc32
        case crcOk = "crc_ok"
        case startWallMs = "start_wall_ms"
        case watchFirmware = "watch_firmware"
        case watchHardware = "watch_hardware"
        case appBuild = "app_build"
    }

    /// Written out so that an absent passage or firmware is an explicit null, not a missing key.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(clipId, forKey: .clipId)
        try c.encode(condition, forKey: .condition)
        try c.encode(passageId, forKey: .passageId)
        try c.encode(referenceText, forKey: .referenceText)
        try c.encode(channels, forKey: .channels)
        try c.encode(sampleRateHz, forKey: .sampleRateHz)
        try c.encode(frames, forKey: .frames)
        try c.encode(gainMdb, forKey: .gainMdb)
        try c.encode(droppedMs, forKey: .droppedMs)
        try c.encode(overruns, forKey: .overruns)
        try c.encode(endDetail, forKey: .endDetail)
        try c.encode(crc32, forKey: .crc32)
        try c.encode(crcOk, forKey: .crcOk)
        try c.encode(startWallMs, forKey: .startWallMs)
        try c.encode(watchFirmware, forKey: .watchFirmware)
        try c.encode(watchHardware, forKey: .watchHardware)
        try c.encode(appBuild, forKey: .appBuild)
    }

    public init(
        clipId: UInt32, condition: DualMicCondition, passage: DualMicPassage?, channels: Int,
        sampleRateHz: Int, frames: Int, gainMdb: Int, droppedMs: Int, overruns: Int,
        endDetail: Int, crc32: UInt32, crcOk: Bool, startWallMs: UInt64, watchFirmware: String?,
        watchHardware: String? = nil, appBuild: String
    ) {
        self.clipId = clipId
        self.condition = condition.rawValue
        passageId = passage?.id
        referenceText = passage?.text
        self.channels = channels
        self.sampleRateHz = sampleRateHz
        self.frames = frames
        self.gainMdb = gainMdb
        self.droppedMs = droppedMs
        self.overruns = overruns
        self.endDetail = endDetail
        self.crc32 = crc32
        self.crcOk = crcOk
        self.startWallMs = startWallMs
        self.watchFirmware = watchFirmware
        self.watchHardware = watchHardware
        self.appBuild = appBuild
    }
}

/// A clip on this phone: a WAV and the JSON of the same name.
public struct DualMicClip: Equatable, Sendable, Identifiable {
    public let name: String
    public let info: DualMicClipInfo
    public let wav: URL
    public let json: URL
    /// When it was recorded, by this phone's clock.
    public let recordedAt: Date

    public var id: String { name }
    public var condition: DualMicCondition? { DualMicCondition(rawValue: info.condition) }
    public var seconds: Double {
        info.sampleRateHz > 0 ? Double(info.frames) / Double(info.sampleRateHz) : 0
    }
    /// Audio went missing inside the clip, so its timing cannot be trusted.
    public var lostAudio: Bool { info.droppedMs > 0 || info.overruns > 0 }

    public init(name: String, info: DualMicClipInfo, wav: URL, json: URL, recordedAt: Date) {
        self.name = name
        self.info = info
        self.wav = wav
        self.json = json
        self.recordedAt = recordedAt
    }
}

/// The two-microphone clips, in a folder of their own (`Documents/MicTests`) that nothing else in
/// the app reads: they never enter the library and are never transcribed or uploaded. Protected
/// like the recordings are, and left out of iCloud and Finder backups.
public final class DualMicClipStore: @unchecked Sendable {
    public let directory: URL
    /// Newest first.
    public let clips = StateSubject<[DualMicClip]>([])

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return documents.appendingPathComponent("MicTests", isDirectory: true)
    }

    /// Reads the folder again. A WAV without its JSON was never finished and is not listed.
    public func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        clips.value = files.filter { $0.pathExtension == "json" }
            .compactMap(clip(at:))
            .sorted { $0.name > $1.name }
    }

    private func clip(at json: URL) -> DualMicClip? {
        let name = json.deletingPathExtension().lastPathComponent
        let wav = directory.appendingPathComponent(name + ".wav")
        guard FileManager.default.fileExists(atPath: wav.path),
            let data = try? Data(contentsOf: json),
            let info = try? JSONDecoder().decode(DualMicClipInfo.self, from: data),
            let recordedAt = Self.nameDates.date(from: String(name.prefix(15)))
        else { return nil }
        return DualMicClip(name: name, info: info, wav: wav, json: json, recordedAt: recordedAt)
    }

    /// `pcm` is interleaved s16le, as the watch sent it.
    @discardableResult
    public func save(pcm: Data, info: DualMicClipInfo, recordedAt: Date) throws -> DualMicClip {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        Self.leaveOutOfBackup(directory)
        let name = Self.nameDates.string(from: recordedAt) + "-\(info.condition)-"
            + String(format: "%08x", info.clipId)
        let wav = directory.appendingPathComponent(name + ".wav")
        let json = directory.appendingPathComponent(name + ".json")
        let options: Data.WritingOptions = [
            .atomic, .completeFileProtectionUntilFirstUserAuthentication,
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try PcmWav.encode16(
                pcm: pcm, sampleRateHz: info.sampleRateHz, channels: info.channels
            ).write(to: wav, options: options)
            Self.leaveOutOfBackup(wav)
            // Last, because it is what makes the clip count.
            try encoder.encode(info).write(to: json, options: options)
            Self.leaveOutOfBackup(json)
        } catch {
            try? FileManager.default.removeItem(at: wav)
            throw error
        }
        reload()
        return clip(at: json)
            ?? DualMicClip(name: name, info: info, wav: wav, json: json, recordedAt: recordedAt)
    }

    public func delete(_ clip: DualMicClip) {
        // The JSON first: without it the clip is gone from every list, whatever happens next.
        try? FileManager.default.removeItem(at: clip.json)
        try? FileManager.default.removeItem(at: clip.wav)
        reload()
    }

    public func deleteAll() {
        try? FileManager.default.removeItem(at: directory)
        reload()
    }

    private static func leaveOutOfBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private static let nameDates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}
