import Testing
import WireProtocol

/// Telling one microphone's frame from two (Section 5.1). A wrong split would cut a recording's
/// audio short or play the second microphone into it, so anything not exactly two frames is one.
@Suite struct SpeexFramePairTests {
    /// A frame of these modes over filler, padded to a whole byte as the encoder does.
    private func frame(narrowband: Int, wideband: Int, _ fill: UInt8 = 0x5A) -> [UInt8] {
        let narrow = [0, 43, 119, 160, 220, 300, 364, 492, 79][narrowband]
        let total = narrow + [4, 36, 112, 192, 352][wideband]
        var bytes = [UInt8](repeating: fill, count: (total + 7) / 8)
        func set(_ position: Int, _ count: Int, _ value: Int) {
            for i in 0..<count {
                let mask = UInt8(0x80) >> ((position + i) % 8)
                bytes[(position + i) / 8] &= ~mask
                if value >> (count - 1 - i) & 1 == 1 { bytes[(position + i) / 8] |= mask }
            }
        }
        set(0, 5, narrowband)
        set(narrow, 4, 8 | wideband)
        return bytes
    }

    @Test func everyModeTheEncoderHasIsMeasured() {
        for a in 1...8 {
            for b in 0...4 {
                let first = frame(narrowband: a, wideband: b)
                let second = frame(narrowband: 5, wideband: 1, 0xC3)
                #expect(SpeexFramePair.split(first).second.isEmpty, "\(a) \(b)")
                let both = SpeexFramePair.split(first + second)
                #expect(both.first == first && both.second == second, "\(a) \(b)")
            }
        }
        #expect(frame(narrowband: 5, wideband: 1).count == 42)
        #expect(frame(narrowband: 3, wideband: 1).count == 25)
    }

    @Test func anythingElseIsOneMicrophone() {
        let good = frame(narrowband: 5, wideband: 1)
        for entry in [
            [], [0x28], Array(good.dropLast()), good + [0], good + good.dropLast(), good + good + [0],
            good + [UInt8](repeating: 0, count: 42), [UInt8](repeating: 0xFF, count: 84),
        ] {
            let split = SpeexFramePair.split(entry)
            #expect(split.first == entry && split.second.isEmpty)
        }
    }
}
