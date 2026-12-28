#if os(macOS)
import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

// The firmware's own recording service as a process on this Mac, and the bridge from it to a
// receiver session: `pebble/tests/unit/services/test_audio_companion_virtual_watch.c` in PebbleOS
// says what it understands. Every frame it sends names the watch that heard it and the moment it
// did, so a rehearsal can account for all of the audio instead of trusting either side.
//
// Set VIRTUAL_WATCH_BIN to the built program to run the suites that use it; without it they skip.
// Set VIRTUAL_WATCH_BIN_1 as well to have the first watch run another build, so that a watch on
// older firmware is rehearsed next to one on new.

/// One frame's own account of itself.
struct HeardFrame: Hashable {
    let watch: UInt8
    let restarts: UInt8
    let capturedAtMs: Int64
    /// The watch's running count of frames, never repeated, across restarts too.
    let number: UInt32

    /// `second`: what the second microphone heard. A watch that records both sends real frames'
    /// mode bits in front, which is what the two are told apart by; an older one does not.
    init?(payload entry: [UInt8], second: Bool = false) {
        let payload = entry.first == 0x20 ? Array(entry.dropFirst()) : entry
        guard payload.count >= 16, payload[0] == 0x56, payload[1] == (second ? 0x32 : 0x57)
        else { return nil }
        watch = payload[2]
        restarts = payload[3]
        capturedAtMs = payload[4..<12].reversed().reduce(0) { $0 << 8 | Int64($1) }
        number = payload[12..<16].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }
}

final class VirtualWatch {
    static var program: String? { ProcessInfo.processInfo.environment["VIRTUAL_WATCH_BIN"] }
    private static func program(for number: UInt8) -> String? {
        ProcessInfo.processInfo.environment["VIRTUAL_WATCH_BIN_\(number)"] ?? program
    }

    struct State {
        var microphoneOn = false
        var captured: UInt32 = 0
        var nowMs: Int64 = 0
    }

    let number: UInt8
    private(set) var state = State()
    /// Its firmware can record both microphones, and says so.
    var recordsBothMicrophones: Bool { can(ProtocolConstants.capabilitySecondMic) }
    /// Its firmware can say whether anyone touched it.
    var tellsWhenUsed: Bool { can(ProtocolConstants.capabilityPresence) }
    private func can(_ capability: UInt32) -> Bool {
        guard case .decoded(let message) = AudioCompanionProtocol.decodeInfo(link.infoBytes),
            let info = message as? InfoSnapshot
        else { return false }
        return info.watchCapabilities & capability != 0
    }
    /// Whether Quiet Time is on for the phone's sake.
    private(set) var phoneFocus = false
    private(set) var askedForConsent = 0
    private(set) var linked = false
    /// The service's own log, newest last.
    private(set) var log: [String] = []

    private let process = Process()
    private let input: FileHandle
    private let output: UnsafeMutablePointer<FILE>
    private let link: FakeAudioGattLink
    private var writesTaken = 0
    /// Keeps what the phone asks of its delivery (RECEIVER_OPTIONS) from the watch until cleared.
    var optionsAreLate = false
    private var lateOptions: [[UInt8]] = []
    private var resyncsTaken = 0

    init(number: UInt8, link: FakeAudioGattLink, clockMs: Int64) throws {
        self.number = number
        self.link = link
        let toWatch = Pipe()
        let fromWatch = Pipe()
        process.executableURL = URL(fileURLWithPath: try #require(Self.program(for: number)))
        process.arguments = ["audio_companion.serve"]
        process.environment = ["VIRTUAL_WATCH": "\(number)"]
        process.standardInput = toWatch
        process.standardOutput = fromWatch
        input = toWatch.fileHandleForWriting
        output = try #require(fdopen(dup(fromWatch.fileHandleForReading.fileDescriptor), "r"))
        try process.run()
        try say("T \(clockMs)")
        try say("A 500")
        try say("E 1")
    }

    deinit {
        try? input.close()
        // Its output ends when it does. `waitUntilExit()` can miss an exit off the main thread, and
        // then never returns.
        while readLine() != nil {}
        fclose(output)
    }

    // --- what happens to the watch ------------------------------------------------------------

    func say(_ command: String) throws {
        try input.write(contentsOf: Data((command + "\n").utf8))
        while let line = readLine() {
            let rest = String(line.dropFirst(2))
            switch line.prefix(2) {
            case "D ": link.pushDataBytes(Self.bytes(rest))
            case "C ": link.pushControlBytes(Self.bytes(rest))
            case "I ": link.infoBytes = Self.bytes(rest)
            case "F ": phoneFocus = rest == "1"
            case "Q ": askedForConsent += 1
            case ". ":
                for field in rest.split(separator: " ") {
                    let pair = field.split(separator: "=")
                    switch pair[0] {
                    case "mic": state.microphoneOn = pair[1] == "1"
                    case "captured": state.captured = UInt32(pair[1]) ?? 0
                    case "now": state.nowMs = Int64(pair[1]) ?? 0
                    default: break
                    }
                }
                return
            default: log.append(line)
            }
        }
        throw Failure.stopped(after: command, log: log.suffix(5).joined(separator: "\n"))
    }

    enum Failure: Error { case stopped(after: String, log: String) }

    func comesIntoReach() throws {
        guard !linked else { return }
        linked = true
        writesTaken = link.controlWrites.count
        resyncsTaken = link.resyncCount
        try say("L")
        try say("S 1 1")
        try say("I")
        link.linkState.value = .ready
    }

    func goesOutOfReach() throws {
        guard linked else { return }
        linked = false
        try say("X")
        link.linkState.value = .disconnected
    }

    /// The battery died, or it reset, and it was off for this long.
    func restarts(offForMs: Int64) throws {
        linked = false
        try say("R \(offForMs)")
        link.linkState.value = .disconnected
    }

    /// Hands the watch what the phone has written since, as the radio would.
    func takeWrites() throws {
        guard linked else { return }
        let writes = link.controlWrites
        for write in lateOptions + writes[writesTaken...] {
            if optionsAreLate, write.first == UInt8(MessageId.receiverOptions) {
                if !lateOptions.contains(write) { lateOptions.append(write) }
                continue
            }
            try say("W " + write.map { String(format: "%02x", $0) }.joined())
        }
        if !optionsAreLate { lateOptions = [] }
        writesTaken = writes.count
        try say("I")
    }

    /// The session gave up on the link and asked for a new one.
    var wantsNewLink: Bool {
        guard link.resyncCount > resyncsTaken else { return false }
        resyncsTaken = link.resyncCount
        return true
    }

    // --- reading ------------------------------------------------------------------------------

    private func readLine() -> String? {
        var buffer: UnsafeMutablePointer<CChar>?
        var size = 0
        defer { free(buffer) }
        let length = getline(&buffer, &size, output)
        guard length > 0, let buffer else { return nil }
        return String(cString: buffer).trimmingCharacters(in: .newlines)
    }

    private static func bytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for c in hex.utf8 {
            let digit = c >= 97 ? c - 87 : c - 48
            if let h = high {
                out.append(h << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return out
    }
}
#endif
