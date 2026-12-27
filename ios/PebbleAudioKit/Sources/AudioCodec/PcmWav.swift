import Foundation

/// Standard 44-byte RIFF/WAVE wrapping for s16le PCM. Port of the KMP `PcmWav` object, which is
/// mono; `channels` is for the two-microphone test, whose clips interleave both microphones.
public enum PcmWav {
    public static let headerBytes = 44
    private static let pcmFormat: UInt16 = 1

    public static func encodeMono16(pcm: Data, sampleRateHz: Int) -> Data {
        var out = headerMono16(pcmSizeBytes: pcm.count, sampleRateHz: sampleRateHz)
        out.append(pcm)
        return out
    }

    /// The PCM payload of a canonical `PcmWav` body, without copying.
    ///
    /// Mirrors the header sniff `SegmentEnergy.profile(wav:)` already does: anything shorter than
    /// the header, or not starting with `RIFF`, is treated as raw PCM. Callers that hold an
    /// assembled upload body (`SegmentAudio.wav`) and need the samples back — the FLAC re-encode
    /// in `CloudAudioBody` — go through here rather than re-deriving the offset.
    public static func pcmBody(of wav: Data) -> Data {
        guard wav.count > headerBytes, wav.prefix(4).elementsEqual("RIFF".utf8) else { return wav }
        return wav.dropFirst(headerBytes)
    }

    public static func headerMono16(pcmSizeBytes: Int, sampleRateHz: Int) -> Data {
        header16(pcmSizeBytes: pcmSizeBytes, sampleRateHz: sampleRateHz, channels: 1)
    }

    /// `pcm` holds `channels` samples per frame, interleaved.
    public static func encode16(pcm: Data, sampleRateHz: Int, channels: Int) -> Data {
        var out = header16(pcmSizeBytes: pcm.count, sampleRateHz: sampleRateHz, channels: channels)
        out.append(pcm)
        return out
    }

    public static func header16(pcmSizeBytes: Int, sampleRateHz: Int, channels: Int) -> Data {
        precondition(sampleRateHz > 0, "sampleRateHz must be positive")
        precondition(channels > 0, "channels must be positive")
        precondition(pcmSizeBytes >= 0, "pcmSizeBytes must be non-negative")
        var out = [UInt8](repeating: 0, count: headerBytes)
        writeAscii(&out, at: 0, "RIFF")
        writeU32Le(&out, at: 4, UInt32(truncatingIfNeeded: 36 + pcmSizeBytes))
        writeAscii(&out, at: 8, "WAVE")
        writeAscii(&out, at: 12, "fmt ")
        writeU32Le(&out, at: 16, 16)
        writeU16Le(&out, at: 20, pcmFormat)
        writeU16Le(&out, at: 22, UInt16(truncatingIfNeeded: channels))
        writeU32Le(&out, at: 24, UInt32(truncatingIfNeeded: sampleRateHz))
        writeU32Le(&out, at: 28, UInt32(truncatingIfNeeded: sampleRateHz * channels * 2)) // byte rate
        writeU16Le(&out, at: 32, UInt16(truncatingIfNeeded: channels * 2)) // block align
        writeU16Le(&out, at: 34, 16) // bits per sample
        writeAscii(&out, at: 36, "data")
        writeU32Le(&out, at: 40, UInt32(truncatingIfNeeded: pcmSizeBytes))
        return Data(out)
    }

    private static func writeAscii(_ out: inout [UInt8], at offset: Int, _ value: String) {
        for (i, byte) in value.utf8.enumerated() {
            out[offset + i] = byte
        }
    }

    private static func writeU16Le(_ out: inout [UInt8], at offset: Int, _ value: UInt16) {
        out[offset] = UInt8(value & 0xFF)
        out[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeU32Le(_ out: inout [UInt8], at offset: Int, _ value: UInt32) {
        out[offset] = UInt8(value & 0xFF)
        out[offset + 1] = UInt8((value >> 8) & 0xFF)
        out[offset + 2] = UInt8((value >> 16) & 0xFF)
        out[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}
