import Foundation
import SegmentStore
import Testing
import Transcription

@testable import LiveAudio

// Audio that reaches the phone late — held on the watch while the app is in the background and
// sent in a burst, or stored while the realtime socket was closed — and how the live preview and
// the live waveform treat it.
//
// The case these are built on (2026-12-10, 20:11–20:22): the person talked for several minutes
// with the app in the background, then opened "Recording now". It showed one short block
// stamped 8:11 PM, then "quiet for 5 min", then nothing — over a recording whose every frame was
// on the phone. The socket had reopened on the burst and its words were stamped at the top of
// the recording; the chunk path had marked everything stored as covered because the socket was
// delivering; and the stretch nobody had transcribed read as quiet.

/// A realtime provider that actually drains the PCM it is handed (so the transcriber's record
/// of what each stream consumed fills in) and answers with whatever the test broadcasts.
private final class DrainingStreamingProvider: StreamingTranscriptionProvider, @unchecked Sendable {
    let id = "soniox-realtime"
    let updates = Broadcast<StreamingTranscriptUpdate>()
    private let lock = NSLock()
    private var _consumed = 0
    /// PCM chunks consumed across every stream — one per frame with the passthrough decoder.
    var consumed: Int { lock.withLock { _consumed } }

    func isAvailable() async -> Bool { true }

    func transcribeStream(
        pcm: AsyncThrowingStream<Data, Error>, sampleRateHz: Int
    ) -> AsyncThrowingStream<StreamingTranscriptUpdate, Error> {
        let updates = updates
        return AsyncThrowingStream { continuation in
            let drain = Task {
                do {
                    for try await _ in pcm { self.lock.withLock { self._consumed += 1 } }
                } catch {}
            }
            let forward = Task {
                for await update in updates.subscribe() { continuation.yield(update) }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                drain.cancel()
                forward.cancel()
            }
        }
    }
}

/// The chunk path's engine: one fixed line per call, untimed, like the on-device recognizer.
private final class LineProvider: TranscriptionProvider, @unchecked Sendable {
    let id = "speechanalyzer"
    private let lock = NSLock()
    private var lines: [String]
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }

    init(_ lines: [String]) { self.lines = lines }

    func isAvailable() async -> Bool { true }

    func transcribe(
        pcmChunks: AsyncThrowingStream<Data, Error>, sampleRateHz: Int
    ) async throws -> TranscriptionResult {
        for try await _ in pcmChunks {}
        let line: String = lock.withLock {
            _calls += 1
            return lines.isEmpty ? "words" : lines.removeFirst()
        }
        return TranscriptionResult(text: line, providerId: id, modelUsed: nil)
    }
}

private func frames(from first: Int, count: Int, loud: Bool = true) -> [SegmentFrame] {
    (first..<(first + count)).map { index in
        SegmentFrame(
            sequence: UInt32(index), sampleIndex: UInt64(index) * 320,
            payload: [UInt8](repeating: loud ? 1 : 0, count: 25))
    }
}

private func records(from first: Int, count: Int) -> [FrameRecord] {
    (first..<(first + count)).map { index in
        FrameRecord(
            sequence: UInt32(index), sampleIndex: UInt64(index) * 320,
            payload: [UInt8](repeating: 1, count: 25))
    }
}

private func opened(_ segmentId: String) -> LiveAudioEvent {
    .segmentOpened(
        LiveAudioEvent.SegmentOpened(
            segmentId: segmentId, sampleRateHz: 16_000, bitRateBps: 9_800, frameSamples: 320))
}

private func turn(_ text: String, _ startMs: Int64, _ endMs: Int64) -> TranscriptSegment {
    TranscriptSegment(text: text, startMs: startMs, endMs: endMs, speaker: "1")
}

/// An open segment's sidecar: frames `0..<frameCount` from sample zero, plus the watch's records.
private func openMeta(frameCount: Int, gaps: [GapMeta] = []) -> SegmentMeta {
    SegmentMeta(
        segmentId: "seg-1", streamId: 7, protocolVersion: 1, codecIdRaw: 1, channels: 1,
        frameSamples: 320, sampleRateHz: 16_000, bitRateBps: 9_800, frameDurationMs: 20,
        startTimeMs: 0, startMonotonicMs: 0, receivedAtMs: 1_000,
        firstSampleIndex: 0, lastSampleIndexExclusive: UInt64(frameCount) * 320,
        frameCount: Int64(frameCount) - Int64(gaps.reduce(0) { $0 + Int($1.missingFrameCount) }),
        gaps: gaps)
}

private func quietRecord(atFrame frame: Int, frames count: Int) -> GapMeta {
    GapMeta(
        firstMissingSequence: UInt32(frame), missingFrameCount: UInt32(count),
        firstMissingSampleIndex: UInt64(frame) * 320, origin: GapMeta.originWatch,
        reasonRaw: 8)
}

@Suite struct LateAudioTests {

    /// The socket closes in the background and reopens on what arrives next. Its first session's
    /// words used to be replaced by the second's, and the second's were timed from the top of
    /// the recording — the "8:11 PM" on words spoken minutes later.
    @Test func aRestartedSessionKeepsEarlierWordsAndPlacesItsOwnWhereTheyWereSaid() async throws {
        let tap = LiveAudioTap()
        let provider = DrainingStreamingProvider()
        let transcriber = CloudLiveTranscriber(
            tap: tap, provider: provider, enabled: { true }, nowMs: { 123_000 },
            segmentFirstSample: { _ in 0 }, backgroundStopGraceMs: 0,
            decodePcm: { _, encoded in passthrough(encoded) })
        let job = await transcriber.start()

        tap.emit(opened("seg-1"))
        #expect(await waitUntil { provider.updates.subscriberCount == 1 })
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 0, count: 50)))
        #expect(await waitUntil { provider.consumed == 50 })
        provider.updates.send(
            StreamingTranscriptUpdate(
                finalText: "before I left", segments: [turn("before I left", 0, 900)]))
        #expect(await waitUntil { await transcriber.previews["seg-1"]?.text == "before I left" })

        // The app goes to the background; the socket closes.
        await transcriber.setForeground(false)
        #expect(await waitUntil { await transcriber.activeSegmentIdForTesting() == nil })
        #expect(await waitUntil { provider.updates.subscriberCount == 0 })
        // A minute is stored meanwhile (frames 50..<3000) and reaches no socket.
        let handled = await transcriber.eventsHandledForTesting()
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 50, count: 2_950)))
        #expect(await waitUntil { await transcriber.eventsHandledForTesting() == handled + 1 })

        // Back on screen: the next frames open a new session, a minute into the recording.
        await transcriber.setForeground(true)
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 3_000, count: 50)))
        #expect(await waitUntil { provider.updates.subscriberCount == 1 })
        #expect(await waitUntil { provider.consumed == 100 })
        // The new stream times its words from ITS first sample, as every provider does.
        provider.updates.send(
            StreamingTranscriptUpdate(
                finalText: "and back again", segments: [turn("and back again", 0, 900)]))
        #expect(await waitUntil { await transcriber.previews["seg-1"]?.segments.count == 2 })

        let preview = try #require(await transcriber.previews["seg-1"])
        #expect(preview.text == "before I left and back again")
        // Placed by the sample offset of each session's first frame: 0 s and 60 s in.
        #expect(preview.segments.map(\.startMs) == [0, 60_000])
        #expect(preview.segments.map(\.endMs) == [900, 60_900])
        // What it heard, holes and all: each stream through the end of its finished words.
        #expect(preview.coverage == SampleRanges([0..<14_400, 960_000..<974_400]))

        tap.emit(.segmentClosed(segmentId: "seg-1"))
        job.cancel()
        await job.value
    }

    /// The minute stored while the socket was closed is transcribed by the chunk path even
    /// though the socket is now delivering — and nothing the socket carried is sent again.
    @Test func theStretchNoSocketHeardIsTranscribedByTheChunkPathAndOnlyThat() async throws {
        let tap = LiveAudioTap()
        let streaming = DrainingStreamingProvider()
        let clock = ClockBox(123_000)
        let socket = CloudLiveTranscriber(
            tap: tap, provider: streaming, enabled: { true }, nowMs: { clock.now },
            segmentFirstSample: { _ in 0 }, backgroundStopGraceMs: 0,
            decodePcm: { _, encoded in passthrough(encoded) })
        let job = await socket.start()

        tap.emit(opened("seg-1"))
        #expect(await waitUntil { streaming.updates.subscriberCount == 1 })
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 0, count: 50)))
        #expect(await waitUntil { streaming.consumed == 50 })
        streaming.updates.send(
            StreamingTranscriptUpdate(
                finalText: "before I left", segments: [turn("before I left", 0, 900)]))
        #expect(await waitUntil { await socket.previews["seg-1"] != nil })
        await socket.setForeground(false)
        #expect(await waitUntil { streaming.updates.subscriberCount == 0 })
        let handled = await socket.eventsHandledForTesting()
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 50, count: 2_950)))
        #expect(await waitUntil { await socket.eventsHandledForTesting() == handled + 1 })
        await socket.setForeground(true)
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 3_000, count: 50)))
        #expect(await waitUntil { streaming.consumed == 100 })
        streaming.updates.send(
            StreamingTranscriptUpdate(
                finalText: "and back again", segments: [turn("and back again", 0, 900)]))
        #expect(await waitUntil { await socket.deliveringSegmentId() == "seg-1" })

        // What the socket took: the first session up to its last words, and everything the
        // delivering session has been sent. Not the minute in between.
        let claimed = await socket.claim(for: "seg-1")
        #expect(claimed == SampleRanges([0..<16_000, 960_000..<976_000]))

        let engine = LineProvider(["the minute nobody streamed"])
        let chunkSizes = Box<[Int]>([])
        let log = records(from: 0, count: 3_050)
        let chunkPath = LiveTranscriber(
            openSegmentId: { "seg-1" },
            readMeta: { _ in openMeta(frameCount: 3_050) },
            readFrames: { _ in log },
            router: TranscriptionModeRouter(local: engine, remote: nil, mode: { .localOnly }),
            nowMs: { clock.now },
            decodePcm: { _, chunk in
                chunkSizes.mutate { $0.append(chunk.count) }
                return flowOf(Data(count: 4))
            })

        #expect(try await chunkPath.processOnce(excluding: claimed))
        // Exactly the held stretch, in one chunk: closed off by the socket's audio after it,
        // so it does not wait for the live edge.
        #expect(chunkSizes.value == [2_950])
        // And nothing more: the rest is the socket's.
        #expect(try await chunkPath.processOnce(excluding: claimed) == false)
        #expect(engine.calls == 1)

        let local = try #require(await chunkPath.previewFor("seg-1"))
        #expect(local.segments.map(\.startMs) == [1_000])
        #expect(local.coverage == SampleRanges([16_000..<960_000]))

        // On screen: all three stretches, in the order they were said, nothing twice.
        let merged = try #require(
            LiveTranscriptPreview.merged(cloud: await socket.previews["seg-1"], local: local))
        #expect(merged.text == "before I left the minute nobody streamed and back again")
        #expect(merged.segments.map(\.startMs) == [0, 1_000, 60_000])
        // And nothing stored is left unheard.
        #expect(
            LiveTranscriptPreview.unheardWallMs(
                meta: openMeta(frameCount: 3_050), heard: merged.coverage) == [])

        tap.emit(.segmentClosed(segmentId: "seg-1"))
        job.cancel()
        await job.value
    }

    /// The merge used to keep the socket's text and only the chunk text AFTER the socket's last
    /// word, so a hole the chunk path filled in the middle could not be shown at all.
    @Test func theMergeFillsAHoleInTheMiddleWithoutSayingAnythingTwice() throws {
        let cloud = LiveTranscriptPreview(
            segmentId: "seg-1", text: "first part last part",
            segments: [turn("first part", 0, 900), turn("last part", 60_000, 60_900)],
            transcribedFrameCount: 100, lastSampleIndexExclusive: 976_000, updatedAtMs: 200,
            providerId: "soniox-realtime",
            coverage: SampleRanges([0..<16_000, 960_000..<976_000]), firstSampleIndex: 0)
        let local = LiveTranscriptPreview(
            segmentId: "seg-1", text: "first part again the middle",
            segments: [
                // The chunk path heard the socket's opening second too, before the socket's
                // first words claimed it: that text is the socket's to say.
                turn("first part again", 200, 900),
                turn("the middle", 1_000, 59_000),
            ],
            transcribedFrameCount: 2_950, lastSampleIndexExclusive: 960_000, updatedAtMs: 300,
            providerId: "speechanalyzer",
            coverage: SampleRanges([0..<960_000]), firstSampleIndex: 0)

        let merged = try #require(LiveTranscriptPreview.merged(cloud: cloud, local: local))
        #expect(merged.text == "first part the middle last part")
        #expect(merged.segments.map(\.startMs) == [0, 1_000, 60_000])
        #expect(merged.coverage == SampleRanges([0..<976_000]))
        #expect(merged.providerId == "speechanalyzer")
    }

    /// The third state: stored audio nobody has heard. Joined across the watch's quiet records
    /// inside it (until it is heard there is nothing to say about them), and only once it is
    /// long enough to be more than the live edge catching up.
    @Test func storedAudioNobodyHeardIsReportedAsOneStretch() {
        // 61 s of audio; the watch withheld two seconds of quiet twice in the middle minute.
        let meta = openMeta(
            frameCount: 3_050,
            gaps: [quietRecord(atFrame: 500, frames: 100), quietRecord(atFrame: 1_500, frames: 100)])
        let socketHeard = SampleRanges([0..<16_000, 960_000..<976_000])

        #expect(
            LiveTranscriptPreview.unheardWallMs(meta: meta, heard: socketHeard) == [1_000..<60_000])
        // Nothing heard at all — straight after a relaunch: the whole recording, as one stretch.
        #expect(LiveTranscriptPreview.unheardWallMs(meta: meta, heard: nil) == [0..<61_000])
        // All of it heard: nothing to say.
        #expect(
            LiveTranscriptPreview.unheardWallMs(
                meta: meta, heard: socketHeard.union(SampleRanges([16_000..<960_000]))) == [])
        // A few seconds behind at the live edge is how live transcription always runs.
        #expect(
            LiveTranscriptPreview.unheardWallMs(
                meta: meta, heard: SampleRanges([0..<(2_800 * 320)])) == [])
        // Half a minute behind is worth saying (from the end of the watch's quiet at 30 s).
        #expect(
            LiveTranscriptPreview.unheardWallMs(
                meta: meta, heard: SampleRanges([0..<(1_500 * 320)])) == [32_000..<61_000])
    }

    /// Back on screen, the watch sends what it held at several times real time and the socket
    /// reopens on it. A realtime endpoint hears audio at its own pace, and whatever the socket
    /// is sent it claims — so a held five minutes streamed into it could take five minutes to
    /// appear with nothing else allowed to help. Only audio recorded close to now goes to the
    /// socket; the held stretch is the chunk path's, in minute-long chunks.
    @Test func aHeldBurstGoesToTheChunkPathNotTheReopenedSocket() async throws {
        let tap = LiveAudioTap()
        let provider = DrainingStreamingProvider()
        let clock = ClockBox(100_000)
        let socket = CloudLiveTranscriber(
            tap: tap, provider: provider, enabled: { true }, nowMs: { clock.now },
            segmentFirstSample: { _ in 0 }, backgroundStopGraceMs: 0,
            decodePcm: { _, encoded in passthrough(encoded) })
        let job = await socket.start()

        // Live: one second recorded and received as it happens, ending at 100.0 s.
        tap.emit(opened("seg-1"))
        #expect(await waitUntil { provider.updates.subscriberCount == 1 })
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 0, count: 50)))
        #expect(await waitUntil { provider.consumed == 50 })
        await socket.setForeground(false)
        #expect(await waitUntil { provider.updates.subscriberCount == 0 })

        // The watch holds the next 30 s and sends them, from 131 s, at eight times real time.
        await socket.setForeground(true)
        for batch in 0..<30 {
            clock.now = 131_000 + Int64(batch) * 125
            let handled = await socket.eventsHandledForTesting()
            tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 50 + batch * 50, count: 50)))
            #expect(await waitUntil { await socket.eventsHandledForTesting() == handled + 1 })
        }

        // Only the last stretch of the burst — recorded within `lateAudioMs` of now — reached the
        // reopened socket.
        let streamed = await socket.streamedFrameCountForTesting()
        #expect(streamed > 0 && streamed < 700, "\(streamed) of 1,500 held frames streamed")
        let claimed = await socket.claim(for: "seg-1")
        let firstLive = try #require(claimed.lowerBound) / 320
        // One unbroken run to the newest frame: no frame of the burst is left out of the middle.
        #expect(
            claimed == SampleRanges([(firstLive * 320)..<(1_550 * 320)]),
            "frames \(claimed.ranges.map { ($0.lowerBound / 320)..<($0.upperBound / 320) })")

        // Everything before it is the chunk path's: one chunk, from where the live audio ended.
        let chunkSizes = Box<[Int]>([])
        let log = records(from: 0, count: 1_550)
        let chunkPath = LiveTranscriber(
            openSegmentId: { "seg-1" }, readMeta: { _ in openMeta(frameCount: 1_550) },
            readFrames: { _ in log },
            router: TranscriptionModeRouter(
                local: LineProvider(["held words"]), remote: nil, mode: { .localOnly }),
            nowMs: { clock.now },
            decodePcm: { _, chunk in
                chunkSizes.mutate { $0.append(chunk.count) }
                return flowOf(Data(count: 4))
            })
        #expect(try await chunkPath.processOnce(excluding: claimed))
        #expect(chunkSizes.value == [Int(firstLive)])
        #expect(try await chunkPath.processOnce(excluding: claimed) == false)

        tap.emit(.segmentClosed(segmentId: "seg-1"))
        job.cancel()
        await job.value
    }

    /// A stream that says nothing new for a while still tells us how far it has got, and a
    /// stretch it has heard and found silent is not "transcribing".
    @Test func whatTheSocketHasFinishedWithIsHeardEvenWithoutNewWords() async throws {
        let tap = LiveAudioTap()
        let provider = DrainingStreamingProvider()
        let transcriber = CloudLiveTranscriber(
            tap: tap, provider: provider, enabled: { true }, nowMs: { 123_000 },
            segmentFirstSample: { _ in 0 }, decodePcm: { _, encoded in passthrough(encoded) })
        let job = await transcriber.start()

        tap.emit(opened("seg-1"))
        #expect(await waitUntil { provider.updates.subscriberCount == 1 })
        tap.emit(.framesAppended(segmentId: "seg-1", frames: frames(from: 0, count: 100)))
        #expect(await waitUntil { provider.consumed == 100 })
        provider.updates.send(
            StreamingTranscriptUpdate(finalText: "hello", segments: [turn("hello", 0, 400)]))
        #expect(await waitUntil { await transcriber.previews["seg-1"] != nil })
        // Two seconds in, nothing more said: Soniox repeats what it has and says how far it got.
        provider.updates.send(
            StreamingTranscriptUpdate(
                finalText: "hello", segments: [turn("hello", 0, 400)], audioProcessedMs: 2_000))
        #expect(
            await waitUntil {
                await transcriber.previews["seg-1"]?.coverage == SampleRanges([0..<32_000])
            })

        tap.emit(.segmentClosed(segmentId: "seg-1"))
        job.cancel()
        await job.value
    }
}

// MARK: - The live waveform

private struct LoudDecoder: LiveFrameDecoder {
    func decode(_ frames: [[UInt8]]) async -> [Int16] {
        var out = [Int16](repeating: 0, count: frames.count * 320)
        for (index, payload) in frames.enumerated() where payload.first == 1 {
            for i in 0..<320 {
                out[index * 320 + i] = Int16(sin(2 * Double.pi * Double(i) / 32.0) * 8_000)
            }
        }
        return out
    }
}

@Suite struct LateAudioWaveformTests {

    /// Thirty seconds the watch held arrive as a burst at eight times real time. Laid back from
    /// each batch's arrival they were crushed into the four seconds they took to arrive, and the
    /// stretch they were recorded in stayed dotted as skipped silence.
    @Test func aBurstIsDrawnWhenItWasRecordedNotWhenItArrived() async {
        let clock = ClockBox(100_000)
        let monitor = LiveAudioMonitor(decoder: LoudDecoder(), nowMs: { clock.now })
        await monitor.setStreamLive(true)
        // Live: one second of audio arriving as it is recorded, ending at 100.0 s.
        await monitor.onFrames(
            segmentId: "seg-1", frames: frames(from: 0, count: 50), receivedAtMs: 100_000)
        await monitor.processPending()

        // The watch holds the next 30 s; nothing arrives, and the row advances as it must.
        clock.now = 130_000
        await monitor.processPending()

        // The held 30 s, in 30 batches of 50 frames, every 125 ms from 131.0 s.
        for batch in 0..<30 {
            clock.now = 131_000 + Int64(batch) * 125
            await monitor.onFrames(
                segmentId: "seg-1", frames: frames(from: 50 + batch * 50, count: 50),
                receivedAtMs: clock.now)
        }
        for _ in 0..<20 { await monitor.processPending() }

        let bars = await monitor.bars
        let held = bars.filter { (100_000..<130_000).contains($0.timeMs) }
        #expect(held.count == 120, "30 s at 250 ms a bar: \(held.count)")
        #expect(held.allSatisfy { $0.state == .recorded }, "never dotted where audio is stored")
        // Sample 50*320 is one second in; the anchor put sample 0 at 99.02 s.
        #expect(held.first?.maxSampleIndex != nil)
        #expect(bars.allSatisfy { $0.timeMs <= clock.now }, "nothing dated into the future")
    }

    /// Audio that arrived while the screen was off is decoded when it comes back on — the whole
    /// window, not the last ten seconds of it.
    @Test func comingBackDecodesTheWholeWindowNotItsLastTenSeconds() async {
        let clock = ClockBox(160_000)
        let monitor = LiveAudioMonitor(decoder: LoudDecoder(), nowMs: { clock.now })
        await monitor.onFrames(
            segmentId: "seg-1", frames: frames(from: 0, count: 2_500), receivedAtMs: 160_000)
        await monitor.setActive(true)
        // Preparing bars appear immediately, before the decoder has finished.
        #expect(await waitUntil {
            await monitor.bars.filter { $0.state == .recorded }.count >= 199
        })
        await monitor.setActive(false)
        let recorded = await monitor.bars.filter { $0.state == .recorded }
        #expect(recorded.count >= 199, "50 s of audio at 250 ms a bar: \(recorded.count)")
    }
}
