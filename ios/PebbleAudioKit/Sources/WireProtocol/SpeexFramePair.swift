/// The one or two Speex frames of a STREAM_DATA frame entry (Section 5.1). A watch that records
/// its second microphone too puts that microphone's frame right after the first's, and each frame
/// says how long it is, so nothing else marks where one ends.
///
/// `SpeexFramePair.split` is the only place that decides. Everything that listens to a recording
/// (playback, transcription, uploads, voices) reads the first microphone, and only code that asks
/// for the second sees it.
public enum SpeexFramePair {
    /// `second` is empty when the entry holds one microphone.
    public static func split(_ entry: [UInt8]) -> (first: [UInt8], second: [UInt8]) {
        guard let length = widebandFrameBytes(entry, at: 0), length < entry.count,
            let rest = widebandFrameBytes(entry, at: length), length + rest == entry.count
        else { return (entry, []) }
        return (Array(entry[..<length]), Array(entry[length...]))
    }

    /// Bits of a narrowband part by its mode, the wideband flag and the mode included; 0 is not a
    /// mode the watch's encoder uses.
    private static let narrowbandBits = [0, 43, 119, 160, 220, 300, 364, 492, 79]
    /// Bits of a wideband part by its mode, the flag and the mode included.
    private static let widebandBits = [4, 36, 112, 192, 352]

    /// How many bytes the wideband frame that starts at `start` takes, by its own mode bits; nil
    /// when what is there is not one, or is cut short.
    static func widebandFrameBytes(_ bytes: [UInt8], at start: Int) -> Int? {
        func bits(_ position: Int, _ count: Int) -> Int? {
            guard start * 8 + position + count <= bytes.count * 8 else { return nil }
            return (position..<position + count).reduce(0) { value, bit in
                value << 1 | Int(bytes[start + bit / 8] >> (7 - bit % 8) & 1)
            }
        }
        guard bits(0, 1) == 0, let narrowband = bits(1, 4), narrowbandBits.indices.contains(narrowband),
            narrowbandBits[narrowband] > 0
        else { return nil }
        let narrow = narrowbandBits[narrowband]
        guard bits(narrow, 1) == 1, let wideband = bits(narrow + 1, 3),
            widebandBits.indices.contains(wideband)
        else { return nil }
        let length = (narrow + widebandBits[wideband] + 7) / 8
        return start + length <= bytes.count ? length : nil
    }
}
