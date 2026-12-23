import Foundation

/// A file's size and modification time, the two facts one directory listing yields for free
/// and that together say "nobody has written this since". Microseconds: `Date` cannot carry a
/// 2026 timestamp to the nanosecond, and the value only ever has to equal itself.
struct FileStamp: Codable, Equatable, Sendable {
    var bytes: Int64
    var modifiedUs: Int64
}

/// What `SegmentStore.recover()` leaves behind for the next launch: every sidecar as recovery
/// last left it, with what its files looked like then. A cache, never the truth.
///
/// Two halves in one file, because they are different kinds of data. The sidecars themselves are
/// JSON, so a field added to `SegmentMeta` is carried without anyone remembering to. Their gap
/// records are packed: on 2026-12-22 the phone's library held 220,000 of them, 32 of the 38 MB
/// this file had grown to as plain JSON, and every launch decoded all of it twice and wrote it
/// back once — slower than reading the 7,640 sidecars it exists to avoid, while the watch's held
/// audio arrived with nobody ready to store it.
struct RecoveryIndex: Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable {
        /// The sidecar as recovery last left it (reconciled and gap-normalized).
        var meta: SegmentMeta
        var metaStamp: FileStamp
        /// The log's size when the entry was recorded; nil for a sidecar whose log is gone.
        var logBytes: Int64?
    }

    var entries: [String: Entry]

    // --- the file: magic, version, lengths, checksum, JSON, packed gaps -------------------------

    static let magic: [UInt8] = Array("PASI".utf8)
    static let currentVersion: UInt8 = 2
    private static let headerBytes = 4 + 1 + 8 + 8 + 8

    private struct Head: Codable {
        var id: String
        var entry: Entry
        var gapCount: Int
    }

    /// Deterministic bytes: the same library produces the same file.
    func encoded() throws -> Data {
        var heads: [Head] = []
        heads.reserveCapacity(entries.count)
        var gaps = GapPacker()
        for id in entries.keys.sorted() {
            var entry = entries[id]!
            let own = entry.meta.gaps
            entry.meta.gaps = []
            heads.append(Head(id: id, entry: entry, gapCount: own.count))
            gaps.append(own)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(heads)

        var out = Data(capacity: Self.headerBytes + json.count + gaps.bytes.count)
        out.append(contentsOf: Self.magic)
        out.append(Self.currentVersion)
        for value in [UInt64(json.count), UInt64(gaps.bytes.count), Self.checksum(gaps.bytes)] {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(json)
        out.append(contentsOf: gaps.bytes)
        return out
    }

    init(entries: [String: Entry]) { self.entries = entries }

    /// Nil for anything that is not exactly a file this version wrote.
    init?(encoded data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.headerBytes, Array(bytes[0..<4]) == Self.magic,
            bytes[4] == Self.currentVersion
        else { return nil }
        func word(_ at: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << UInt64(8 * $1) }
        }
        let body = UInt64(bytes.count - Self.headerBytes)
        let jsonCount = word(5), gapBytes = word(13)
        guard jsonCount <= body, gapBytes == body - jsonCount else { return nil }
        let gapsStart = Self.headerBytes + Int(jsonCount)
        let packed = Array(bytes[gapsStart...])
        guard Self.checksum(packed) == word(21),
            let heads = try? JSONDecoder().decode(
                [Head].self, from: Data(bytes[Self.headerBytes..<gapsStart]))
        else { return nil }

        var reader = GapReader(bytes: packed)
        var entries: [String: Entry] = [:]
        entries.reserveCapacity(heads.count)
        for head in heads {
            guard let gaps = reader.take(head.gapCount) else { return nil }
            var entry = head.entry
            entry.meta.gaps = gaps
            entries[head.id] = entry
        }
        guard reader.isAtEnd, entries.count == heads.count else { return nil }
        self.entries = entries
    }

    /// The file builds before 2026-12-22 wrote (`segments_index.json`), read once so the first
    /// launch of this build does not have to open every sidecar.
    init?(legacyJSON data: Data) {
        struct Legacy: Decodable {
            var version: Int
            var entries: [String: Entry]
        }
        guard let legacy = try? JSONDecoder().decode(Legacy.self, from: data), legacy.version == 1
        else { return nil }
        entries = legacy.entries
    }

    /// FNV-1a. Guards the packed half, which unlike JSON has no syntax to fail on.
    private static func checksum(_ bytes: [UInt8]) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return hash
    }
}

// --- gap records, packed ------------------------------------------------------------------------

/// One record: a flags byte (origin, and which optionals are present), then variable-length
/// integers. Positions are stored as the difference from the previous record in the same sidecar,
/// which is what makes most of them one or two bytes.
private enum GapFlags {
    static let originMask: UInt8 = 0b11
    static let watch: UInt8 = 0
    static let sequenceSkip: UInt8 = 1
    static let otherOrigin: UInt8 = 2
    static let hasReason: UInt8 = 1 << 2
    static let hasDropCounter: UInt8 = 1 << 3
    static let known: UInt8 = 0b1111
}

private struct GapPacker {
    private(set) var bytes: [UInt8] = []

    mutating func append(_ gaps: [GapMeta]) {
        var sequence: UInt32 = 0
        var sample: UInt64 = 0
        var drops: UInt32 = 0
        for gap in gaps {
            var flags: UInt8
            switch gap.origin {
            case GapMeta.originWatch: flags = GapFlags.watch
            case GapMeta.originSequenceSkip: flags = GapFlags.sequenceSkip
            default: flags = GapFlags.otherOrigin
            }
            if gap.reasonRaw != nil { flags |= GapFlags.hasReason }
            if gap.watchDropCounter != nil { flags |= GapFlags.hasDropCounter }
            bytes.append(flags)
            if flags & GapFlags.originMask == GapFlags.otherOrigin {
                let text = Array(gap.origin.utf8)
                put(UInt64(text.count))
                bytes.append(contentsOf: text)
            }
            put(signed: Int64(Int32(bitPattern: gap.firstMissingSequence &- sequence)))
            put(UInt64(gap.missingFrameCount))
            put(signed: Int64(bitPattern: gap.firstMissingSampleIndex &- sample))
            if let reason = gap.reasonRaw { put(signed: Int64(reason)) }
            if let counter = gap.watchDropCounter {
                put(signed: Int64(Int32(bitPattern: counter &- drops)))
                drops = counter
            }
            sequence = gap.firstMissingSequence
            sample = gap.firstMissingSampleIndex
        }
    }

    private mutating func put(_ value: UInt64) {
        var rest = value
        while rest >= 0x80 {
            bytes.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        bytes.append(UInt8(rest))
    }

    private mutating func put(signed value: Int64) {
        put(UInt64(bitPattern: (value << 1) ^ (value >> 63)))
    }
}

private struct GapReader {
    let bytes: [UInt8]
    private var at = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { at == bytes.count }

    /// Nil when the bytes do not hold `count` whole records.
    mutating func take(_ count: Int) -> [GapMeta]? {
        // A record is at least four bytes, so an absurd count is refused before it is reserved.
        guard count >= 0, count <= (bytes.count - at) / 4 else { return nil }
        var gaps: [GapMeta] = []
        gaps.reserveCapacity(count)
        var sequence: UInt32 = 0
        var sample: UInt64 = 0
        var drops: UInt32 = 0
        for _ in 0..<count {
            guard let flags = byte(), flags & ~GapFlags.known == 0 else { return nil }
            let origin: String
            switch flags & GapFlags.originMask {
            case GapFlags.watch: origin = GapMeta.originWatch
            case GapFlags.sequenceSkip: origin = GapMeta.originSequenceSkip
            case GapFlags.otherOrigin:
                guard let length = number(), length <= UInt64(bytes.count - at) else { return nil }
                origin = String(decoding: bytes[at..<(at + Int(length))], as: UTF8.self)
                at += Int(length)
            default: return nil
            }
            guard let sequenceStep = signedNumber(), let missing = number(),
                let missingFrames = UInt32(exactly: missing), let sampleStep = signedNumber()
            else { return nil }
            sequence = sequence &+ UInt32(truncatingIfNeeded: sequenceStep)
            sample = sample &+ UInt64(bitPattern: sampleStep)
            var reason: Int?
            if flags & GapFlags.hasReason != 0 {
                guard let value = signedNumber() else { return nil }
                reason = Int(value)
            }
            var counter: UInt32?
            if flags & GapFlags.hasDropCounter != 0 {
                guard let step = signedNumber() else { return nil }
                drops = drops &+ UInt32(truncatingIfNeeded: step)
                counter = drops
            }
            gaps.append(
                GapMeta(
                    firstMissingSequence: sequence, missingFrameCount: missingFrames,
                    firstMissingSampleIndex: sample, origin: origin, reasonRaw: reason,
                    watchDropCounter: counter))
        }
        return gaps
    }

    private mutating func byte() -> UInt8? {
        guard at < bytes.count else { return nil }
        defer { at += 1 }
        return bytes[at]
    }

    private mutating func number() -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while shift < 64 {
            guard let next = byte() else { return nil }
            value |= UInt64(next & 0x7F) << shift
            if next & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    private mutating func signedNumber() -> Int64? {
        number().map { Int64(bitPattern: $0 >> 1) ^ -Int64(bitPattern: $0 & 1) }
    }
}
