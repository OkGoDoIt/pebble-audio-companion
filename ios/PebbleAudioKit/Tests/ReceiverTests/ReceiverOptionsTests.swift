import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

// RECEIVER_OPTIONS, WATCH_STATS and STREAM_TIME (protocol Section 4.8). The options are sent only
// to a watch that advertises them, and nothing about them may disturb a working session: an
// unanswered one is a log line, a statistics message is a log line, and a stream time is a note
// on the recording that never touches the stream's contiguity or its checkpoints.
@Suite struct ReceiverOptionsTests {
    private let streamId: UInt32 = 0x5EED_0042

    private func withOptionsCapability(_ fx: FakeSinkSession) {
        fx.link.infoBytes = FakeAudioGattLink.defaultInfo(
            watchCapabilities: ProtocolConstants.capabilityReceiverOptions
        ).encode()
    }

    private func options(_ fx: FakeSinkSession) -> [ReceiverOptions] {
        fx.link.controlWrites.compactMap {
            if case .decoded(let m) = AudioCompanionProtocol.decodeControlIn($0) { return m as? ReceiverOptions }
            return nil
        }
    }

    private func optionLines(_ fx: FakeSinkSession) -> [String] {
        fx.lines.lines.filter { $0.hasPrefix("receiver options") }
    }

    /// The `watch_stats_v1` fixture's values (spec/fixtures/watch_stats_v1.json).
    static let fixtureStats = WatchStats(v1: WatchStats.V1(
        flags: 0x002B, uptimeS: 86_400, kernelHeapFreeBytes: 41_232,
        spoolCapacityBytes: 2_097_152, spoolBytes: 65_536, spoolHighWaterBytes: 1_048_576,
        spoolFramesQueued: 1_500, spoolFramesUnsent: 1_200, spoolDroppedFrames: 0,
        spoolCheckFailures: 0, capturedFrames: 2_500_000, sentFrames: 2_498_500,
        suppressedSilenceFrames: 120_000, sendBackpressureEvents: 17, micOnSeconds: 50_000,
        micQueueDroppedMs: 0, micOverruns: 0, receiverGoneCount: 3, bursts: 0, longestBurstMs: 0,
        longestHoldS: 0, memoryTrialSessions: 12, memoryTrialWrittenKib: 9_000,
        memoryTrialVerifiedKib: 17_000, memoryTrialBadWords: 0, batteryPercent: 87, reasonRaw: 2))

    static let fixtureStatsLine =
        "watch stats v1 reason=periodic flags=0x002b spool=ram trial=running capturing=1 holding=0"
        + " up_s=86400 heap_free=41232 spool_cap=2097152 spool_bytes=65536 spool_peak=1048576"
        + " spool_queued=1500 spool_unsent=1200 spool_dropped=0 spool_check_fail=0"
        + " captured=2500000 sent=2498500 silence=120000 backpressure=17 mic_s=50000"
        + " mic_drop_ms=0 mic_overruns=0 receiver_gone=3 bursts=0 burst_max_ms=0 hold_max_s=0"
        + " trial_sessions=12 trial_written_kib=9000 trial_verified_kib=17000 trial_bad_words=0"
        + " battery=87 both_mics=0"

    @Test func optionsAskForStatsAfterAuthorizationFromAWatchThatOffersThem() async {
        let fx = FakeSinkSession()
        withOptionsCapability(fx)
        let before = fx.link.controlWrites.count
        fx.link.linkState.value = .ready
        await fx.waitUntil { fx.link.controlWrites.count > before }
        #expect(options(fx).isEmpty, "nothing may be asked before the watch has accepted us")

        await fx.authorize()
        #expect(await fx.waitUntil { !options(fx).isEmpty })
        let sent = options(fx)
        #expect(sent.count == 1)
        #expect(sent.first?.features
            == ReceiverOptions.featureWatchStats | ReceiverOptions.featureStreamTime)
        #expect(sent.first?.maxHoldSeconds == 0)

        fx.link.pushControl(Ack(requestToken: sent.first?.requestToken ?? -1, statusRaw: 0))
        await fx.clock.advance(by: 3_000)
        #expect(optionLines(fx).isEmpty, "an acknowledged request needs no line")
        #expect(options(fx).count == 1)
    }

    // A watch that can record both microphones is asked to, and each frame reaches storage as the
    // recording and what the second microphone heard. The rest of the session sees one stream.
    @Test func bothMicrophonesAreAskedForAndStoredApart() async throws {
        let fx = FakeSinkSession()
        fx.link.infoBytes = FakeAudioGattLink.defaultInfo(
            watchCapabilities: ProtocolConstants.capabilityReceiverOptions
                | ProtocolConstants.capabilitySecondMic
        ).encode()
        await fx.authorize()
        #expect(await fx.waitUntil { !options(fx).isEmpty })
        #expect(options(fx).first?.features == 0x7)

        func speex(_ fill: UInt8) -> [UInt8] {
            var bytes = [UInt8](repeating: fill, count: 42)
            (bytes[0], bytes[37]) = (0b0010_1000, 0b1001)
            return bytes
        }
        fx.link.pushData(StreamStart(
            protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
            sampleRateHz: 16000, bitRateBps: 16_800, frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000, startMonotonicMs: 1, flags: 0))
        fx.link.pushData(StreamData(
            streamId: streamId, firstSequence: 0, firstSampleIndex: 0, flags: 0,
            frames: [speex(1) + speex(2), speex(3)]))
        #expect(await fx.waitUntil { !fx.sink.appends.isEmpty })
        #expect(fx.sink.appends.flatMap { $0 } == [
            SegmentFrame(sequence: 0, sampleIndex: 0, payload: speex(1), secondPayload: speex(2)),
            SegmentFrame(sequence: 1, sampleIndex: 320, payload: speex(3)),
        ])
        #expect(fx.sink.gaps.isEmpty)
    }

    @Test func aWatchWithoutTheCapabilityIsNeverSentOptions() async {
        let fx = FakeSinkSession()
        await fx.authorize()
        await fx.clock.advance(by: 3_000)
        #expect(fx.session.state.value == .authorized)
        #expect(options(fx).isEmpty)
        #expect(optionLines(fx).isEmpty)
    }

    // Unanswered: one line, no retry for a minute, and the session carries on. The keepalive allows two
    // unanswered pings before rebuilding the link; if the options' silence counted as one, the
    // first unanswered ping below would rebuild it.
    @Test func anUnansweredOptionsRequestIsHarmless() async {
        let fx = FakeSinkSession()
        withOptionsCapability(fx)
        await fx.authorize()
        #expect(await fx.waitUntil { !options(fx).isEmpty })

        await fx.clock.advance(by: 9_500)
        #expect(options(fx).count == 1, "not at once")
        #expect(optionLines(fx) == ["receiver options (features=0x3 hold_s=0) not acknowledged by the watch"])
        let pings = fx.link.controlWrites.filter { $0.first == UInt8(MessageId.receiverHealth) }
        #expect(pings.count == 1, "one keepalive ping went unanswered in the window")
        #expect(fx.link.resyncCount == 0)
        #expect(fx.session.state.value == .authorized)

        // The request slot was released: the next request goes out and is answered.
        let session = fx.session
        let pause = Task { await session.requestPause() }
        await fx.clock.settle()
        let request = fx.link.controlWrites.compactMap { bytes -> PauseRequest? in
            if case .decoded(let m) = AudioCompanionProtocol.decodeControlIn(bytes) { return m as? PauseRequest }
            return nil
        }.last
        fx.link.pushControl(Ack(requestToken: request?.requestToken ?? -1, statusRaw: 0))
        await fx.clock.settle()
        #expect(await pause.value)
    }

    // A watch that has just restarted has forgotten the second microphone, so the request has to
    // reach it; one that never answers is not asked for ever.
    @Test func anUnansweredOptionsRequestIsAskedAgainAFewTimes() async {
        func session(answeringThe answered: Int?) async -> Int {
            let fx = FakeSinkSession()
            withOptionsCapability(fx)
            await fx.authorize()
            #expect(await fx.waitUntil { !options(fx).isEmpty })
            for _ in 0..<80 {
                let sent = options(fx)
                if sent.count == answered {
                    fx.link.pushControl(Ack(requestToken: sent.last?.requestToken ?? -1, statusRaw: 0))
                }
                // Everything else is answered, so only the options are in question
                for write in fx.link.controlWrites.suffix(2) {
                    if case .decoded(let m) = AudioCompanionProtocol.decodeControlIn(write),
                        let ping = m as? ReceiverHealth {
                        fx.link.pushControl(Ack(requestToken: ping.requestToken, statusRaw: 0))
                    }
                }
                await fx.clock.advance(by: 5_000)
            }
            return options(fx).count
        }
        #expect(await session(answeringThe: 2) == 2)
        #expect(await session(answeringThe: nil) == 4)
    }

    @Test func aRefusedOptionsRequestIsLoggedOnce() async {
        let fx = FakeSinkSession()
        withOptionsCapability(fx)
        await fx.authorize()
        #expect(await fx.waitUntil { !options(fx).isEmpty })
        fx.link.pushControl(Ack(requestToken: options(fx).first?.requestToken ?? -1, statusRaw: 1))
        await fx.clock.advance(by: 3_000)
        #expect(optionLines(fx) == ["receiver options (features=0x3 hold_s=0) refused by the watch: status 1"])
        #expect(options(fx).count == 1)
        #expect(fx.link.resyncCount == 0)
    }

    @Test func watchStatsBecomeOneLineInTheLog() async {
        let fx = FakeSinkSession()
        await fx.authorize()
        fx.link.pushControl(Self.fixtureStats)
        fx.link.pushControlBytes([UInt8(MessageId.watchStats), 2, 0xAB, 0x01])
        await fx.clock.settle()
        let lines = fx.lines.lines.filter { $0.hasPrefix("watch stats") }
        #expect(lines == [Self.fixtureStatsLine, "watch stats v2 raw=4c02ab01"])
    }

    @Test func watchStatsCauseNoOutboundTraffic() async {
        let fx = FakeSinkSession()
        await fx.authorize()
        await fx.clock.settle()
        let before = fx.link.controlWrites.count
        for _ in 0..<3 { fx.link.pushControl(Self.fixtureStats) }
        await fx.clock.settle()
        #expect(fx.link.controlWrites.count == before)
        #expect(fx.session.state.value == .authorized)
    }

    // A STREAM_TIME naming a frame far ahead of the stream must not be read as a sequence jump, a
    // gap, or a reason to checkpoint further than what is stored. It goes to the sink as a clock
    // reading for its own stream only.
    @Test func aStreamTimeLeavesTheStreamAlone() async {
        let fx = FakeSinkSession()
        await fx.authorize()
        func data(_ first: UInt32, _ count: Int) -> StreamData {
            StreamData(
                streamId: streamId, firstSequence: first, firstSampleIndex: UInt64(first) * 320,
                flags: 0, frames: (0..<count).map { _ in [UInt8](repeating: 0x21, count: 12) })
        }
        fx.link.pushData(StreamStart(
            protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
            sampleRateHz: 16000, bitRateBps: 9800, frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000, startMonotonicMs: 1, flags: 0))
        fx.link.pushData(data(0, 8))
        fx.link.pushData(StreamTime(
            streamId: streamId, sequence: 50_000, sampleIndex: 16_000_000, wallMs: 1_788_193_751_778))
        fx.link.pushData(StreamTime(streamId: 0x0BAD, sequence: 3, sampleIndex: 960, wallMs: 0))
        fx.link.pushData(data(8, 8))
        await fx.clock.advance(by: 2_500)
        fx.link.pushData(data(16, 1))
        await fx.waitUntil { !fx.checkpoints().isEmpty }

        #expect(fx.sink.gaps.isEmpty)
        #expect(fx.sink.appends.flatMap { $0 }.map(\.sequence) == Array(0...16))
        #expect(fx.checkpoints().map(\.highestContiguousSequencePersisted).max() ?? 0 <= 16)
        #expect(fx.session.state.value == .streaming(streamId: streamId))
        let readings = fx.sink.events.compactMap { event -> SinkEvent? in
            if case .streamTime = event { return event }
            return nil
        }
        #expect(readings == [
            .streamTime(streamId: streamId, sampleIndex: 16_000_000, wallMs: 1_788_193_751_778)
        ])
    }
}
