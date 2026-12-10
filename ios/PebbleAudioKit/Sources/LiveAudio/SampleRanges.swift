import Foundation

/// A set of stream sample positions, kept as sorted, disjoint, non-adjacent half-open ranges.
///
/// The live transcribers used to record how far they had got as ONE number — a frame count or
/// an exclusive sample index — on the assumption that audio arrives in order and is heard in
/// order. Neither holds any more: the watch holds audio while the app is in the background and
/// sends it later in a burst, the realtime socket closes in the background and reopens on
/// whatever arrives next, and a relaunch starts both paths over in the middle of a recording. A
/// single cursor then claimed everything below it, and the stretch nobody had heard was skipped
/// for good. Coverage is a set of ranges so a hole in the middle is representable at all.
public struct SampleRanges: Sendable, Equatable {
    public private(set) var ranges: [Range<UInt64>]

    public init() { ranges = [] }

    public init(_ ranges: [Range<UInt64>]) {
        self.ranges = []
        for range in ranges { insert(range) }
    }

    public var isEmpty: Bool { ranges.isEmpty }
    public var lowerBound: UInt64? { ranges.first?.lowerBound }
    public var upperBound: UInt64? { ranges.last?.upperBound }

    /// Samples covered in total.
    public var count: UInt64 { ranges.reduce(0) { $0 + UInt64($1.count) } }

    public mutating func insert(_ range: Range<UInt64>) {
        guard !range.isEmpty else { return }
        // First range that ends at or after the new start (touching ranges merge).
        var index = firstIndex(endingAtOrAfter: range.lowerBound)
        var lower = range.lowerBound
        var upper = range.upperBound
        while index < ranges.count, ranges[index].lowerBound <= upper {
            lower = min(lower, ranges[index].lowerBound)
            upper = max(upper, ranges[index].upperBound)
            ranges.remove(at: index)
        }
        index = firstIndex(endingAtOrAfter: lower)
        ranges.insert(lower..<upper, at: index)
    }

    public mutating func formUnion(_ other: SampleRanges) {
        for range in other.ranges { insert(range) }
    }

    public func union(_ other: SampleRanges) -> SampleRanges {
        var result = self
        result.formUnion(other)
        return result
    }

    /// What of `self` is not in `other`.
    public func subtracting(_ other: SampleRanges) -> SampleRanges {
        guard !other.isEmpty else { return self }
        var result: [Range<UInt64>] = []
        for range in ranges {
            var cursor = range.lowerBound
            for cut in other.ranges where cut.upperBound > cursor {
                if cut.lowerBound >= range.upperBound { break }
                if cut.lowerBound > cursor { result.append(cursor..<cut.lowerBound) }
                cursor = max(cursor, cut.upperBound)
                if cursor >= range.upperBound { break }
            }
            if cursor < range.upperBound { result.append(cursor..<range.upperBound) }
        }
        var set = SampleRanges()
        set.ranges = result
        return set
    }

    /// The part of `self` inside `window`.
    public func clamped(to window: Range<UInt64>) -> SampleRanges {
        var set = SampleRanges()
        set.ranges = ranges.compactMap { range in
            let lower = max(range.lowerBound, window.lowerBound)
            let upper = min(range.upperBound, window.upperBound)
            return lower < upper ? lower..<upper : nil
        }
        return set
    }

    public func contains(_ sample: UInt64) -> Bool {
        let index = firstIndex(endingAtOrAfter: sample)
        guard index < ranges.count else { return false }
        return ranges[index].contains(sample)
    }

    /// True when any sample of `range` is covered.
    public func overlaps(_ range: Range<UInt64>) -> Bool {
        guard !range.isEmpty else { return false }
        let index = firstIndex(endingAtOrAfter: range.lowerBound + 1)
        guard index < ranges.count else { return false }
        return ranges[index].lowerBound < range.upperBound
    }

    /// True when every sample of `range` is covered.
    public func covers(_ range: Range<UInt64>) -> Bool {
        guard !range.isEmpty else { return true }
        let index = firstIndex(endingAtOrAfter: range.lowerBound + 1)
        guard index < ranges.count else { return false }
        return ranges[index].lowerBound <= range.lowerBound
            && ranges[index].upperBound >= range.upperBound
    }

    /// Index of the first range whose upper bound is >= `sample` (binary search).
    private func firstIndex(endingAtOrAfter sample: UInt64) -> Int {
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].upperBound < sample { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// Where each sample of a stream of decoded PCM came from in the watch's sample clock.
///
/// Both live paths hand a provider decoded frames back to back, so the provider's timings are
/// offsets into THAT stream — which has no holes in it, while the recording does: the silence
/// the watch skipped, a stretch another path covered, the audio before a socket reopened. Adding
/// the provider's offset to the first frame's position put every word after the first hole too
/// early, and put a reopened socket's words at the start of the recording. This keeps one entry
/// per contiguous run of frames so an offset into the stream maps back to the sample it was.
public struct PcmSampleMap: Sendable, Equatable {
    private struct Run: Sendable, Equatable {
        /// Samples of PCM produced before this run.
        var pcmStart: UInt64
        /// Stream sample index of the run's first sample.
        var sampleStart: UInt64
        var length: UInt64
    }

    private var runs: [Run] = []
    /// Samples of PCM covered so far.
    public private(set) var pcmCount: UInt64 = 0

    public init() {}

    public init(frames: [(sampleIndex: UInt64, samples: Int)]) {
        for frame in frames { append(sampleIndex: frame.sampleIndex, samples: frame.samples) }
    }

    public var isEmpty: Bool { runs.isEmpty }
    public var firstSample: UInt64? { runs.first?.sampleStart }

    /// Records one frame of `samples` PCM samples recorded at `sampleIndex`.
    public mutating func append(sampleIndex: UInt64, samples: Int) {
        let length = UInt64(max(samples, 0))
        guard length > 0 else { return }
        if var last = runs.last, last.sampleStart + last.length == sampleIndex {
            last.length += length
            runs[runs.count - 1] = last
        } else {
            runs.append(Run(pcmStart: pcmCount, sampleStart: sampleIndex, length: length))
        }
        pcmCount += length
    }

    /// The stream sample at `pcmSample` samples into the PCM. Past the end, extrapolated from
    /// the last run (a provider may time a word a few ms beyond the audio it was given).
    public func sampleIndex(atPcmSample pcmSample: UInt64) -> UInt64? {
        guard !runs.isEmpty else { return nil }
        var low = 0
        var high = runs.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if runs[mid].pcmStart <= pcmSample { low = mid } else { high = mid - 1 }
        }
        let run = runs[low]
        guard pcmSample >= run.pcmStart else { return run.sampleStart }
        return run.sampleStart + (pcmSample - run.pcmStart)
    }

    /// The stream ranges behind the first `pcmSamples` samples of PCM.
    public func ranges(throughPcmSample pcmSamples: UInt64) -> SampleRanges {
        var set = SampleRanges()
        for run in runs {
            guard run.pcmStart < pcmSamples else { break }
            let length = min(run.length, pcmSamples - run.pcmStart)
            set.insert(run.sampleStart..<(run.sampleStart + length))
        }
        return set
    }

    /// Every stream range in the map.
    public var allRanges: SampleRanges { ranges(throughPcmSample: pcmCount) }
}
