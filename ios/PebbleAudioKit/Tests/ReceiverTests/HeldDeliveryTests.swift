import Foundation
import Receiver
import SegmentStore
import Testing
import WireProtocol

/// The phone's foreground and charger state, as the runtime reads it for `DeliveryHold.choose`.
final class PhoneConditions: @unchecked Sendable {
    private let lock = NSLock()
    private var foreground: Bool
    private var pluggedIn: Bool

    init(foreground: Bool, pluggedIn: Bool = false) {
        self.foreground = foreground
        self.pluggedIn = pluggedIn
    }

    func set(foreground: Bool, pluggedIn: Bool = false) {
        lock.withLock {
            self.foreground = foreground
            self.pluggedIn = pluggedIn
        }
    }

    var hold: DeliveryHold {
        lock.withLock { DeliveryHold.choose(foreground: foreground, pluggedIn: pluggedIn) }
    }
}

// Held delivery (protocol Section 4.8): in the background on battery the watch keeps what it
// records and sends it in one burst every few minutes, so the phone can sleep in between. The
// risk is all on the phone's side: every recovery here that reads missing audio as a dead link
// would fight the hold, and every one of them still has to catch a link that really died —
// during a hold as well, on the hold's own timescale.
@Suite struct HeldDeliveryTests {
    private let streamId: UInt32 = 0x5EED_0300
    private static let hold = DeliveryHold.backgroundOnBatterySeconds
    private static let allowanceMs = StreamEvidence.heldDeliveryAllowanceMs(holdSeconds: hold)

    private func session(_ conditions: PhoneConditions, stayAwake: Bool) -> FakeSinkSession {
        let fx = FakeSinkSession(stayAwake: { stayAwake }, deliveryHold: { conditions.hold })
        fx.link.infoBytes = FakeAudioGattLink.defaultInfo(
            serviceStateRaw: ServiceState.streaming.rawValue,
            watchCapabilities: ProtocolConstants.capabilityReceiverOptions
        ).encode()
        return fx
    }

    private func options(_ fx: FakeSinkSession) -> [ReceiverOptions] {
        fx.link.controlWrites.compactMap {
            if case .decoded(let m) = AudioCompanionProtocol.decodeControlIn($0) { return m as? ReceiverOptions }
            return nil
        }
    }

    private func pings(_ fx: FakeSinkSession) -> [ReceiverHealth] {
        fx.link.controlWrites.compactMap {
            if case .decoded(let m) = AudioCompanionProtocol.decodeControlIn($0) { return m as? ReceiverHealth }
            return nil
        }
    }

    private func ackOptions(_ fx: FakeSinkSession) {
        fx.link.pushControl(Ack(requestToken: options(fx).last?.requestToken ?? -1, statusRaw: 0))
    }

    private func ackCheckpoint(_ fx: FakeSinkSession) {
        fx.link.pushControl(Ack(requestToken: fx.checkpoints().last?.requestToken ?? -1, statusRaw: 0))
    }

    private func held(_ fx: FakeSinkSession) -> StreamEvidence.HeldDelivery? {
        fx.session.streamEvidence.value.heldDelivery
    }

    private func start() -> StreamStart {
        StreamStart(
            protocolVersion: 1, streamId: streamId, codecIdRaw: 1, channels: 1, frameSamples: 320,
            sampleRateHz: 16000, bitRateBps: 9800, frameDurationMs: 20,
            startTimeMs: 1_781_000_000_000, startMonotonicMs: 1, flags: 0)
    }

    private func data(_ first: UInt32, _ count: Int) -> StreamData {
        StreamData(
            streamId: streamId, firstSequence: first, firstSampleIndex: UInt64(first) * 320,
            flags: 0, frames: (0..<count).map { _ in [UInt8](repeating: 0x21, count: 12) })
    }

    static let spoolRam = WatchStats.flagSpoolExternalRam
    static let holding = WatchStats.flagHolding
    static let capturing = WatchStats.flagCapturing

    static func stats(_ flags: UInt16, reason: UInt8) -> WatchStats {
        WatchStats(v1: WatchStats.V1(flags: flags, reasonRaw: reason))
    }

    /// Authorized in the background on battery, nine frames of a stream stored, the hold
    /// acknowledged and confirmed by the watch's statistics, the stored audio checkpointed.
    /// Returns when the hold took effect.
    @discardableResult
    private func establishHold(_ fx: FakeSinkSession) async -> Int64 {
        await fx.authorize()
        #expect(await fx.waitUntil { options(fx).count == 1 })
        #expect(options(fx).last?.maxHoldSeconds == Self.hold)
        fx.link.pushData(start())
        fx.link.pushData(data(0, 9))
        #expect(await fx.waitUntil { fx.sink.appends.flatMap { $0 }.count == 9 })
        ackOptions(fx)
        #expect(await fx.waitUntil { held(fx) != nil })
        let heldAt = fx.clock.nowMs
        fx.link.pushControl(Self.stats(Self.spoolRam | Self.holding | Self.capturing, reason: 1))
        await fx.clock.advance(by: 2_500)
        #expect(await fx.waitUntil { !fx.checkpoints().isEmpty })
        ackCheckpoint(fx)
        await fx.clock.settle()
        return heldAt
    }

    @Test func theHoldIsChosenFromForegroundAndCharger() {
        #expect(DeliveryHold.choose(foreground: false, pluggedIn: false).seconds == 300)
        #expect(DeliveryHold.choose(foreground: true, pluggedIn: false).seconds == 0)
        #expect(DeliveryHold.choose(foreground: false, pluggedIn: true).seconds == 0)
        #expect(DeliveryHold.choose(foreground: true, pluggedIn: true).seconds == 0)
        // A small watch battery is spared while the phone charges too, but not while it is watched.
        #expect(DeliveryHold.choose(foreground: false, pluggedIn: true, sparingWatch: true).seconds == 300)
        #expect(DeliveryHold.choose(foreground: true, pluggedIn: true, sparingWatch: true).seconds == 0)
        #expect(DeliveryHold.choose(foreground: false, pluggedIn: false, sparingWatch: true).seconds == 300)
        #expect(WatchHardware(revision: "getafix_dvt2").hasSmallBattery)
        #expect(!WatchHardware(revision: "obelix_pvt").hasSmallBattery)
        #expect(!WatchHardware().hasSmallBattery)
    }

    /// Saving power holds longer in the background only: on screen and on the charger it is
    /// still live audio, whatever the phone's power state.
    @Test func savingPowerHoldsLongerInTheBackgroundOnly() {
        let saving = DeliveryHold.choose(foreground: false, pluggedIn: false, savingPower: "Low Power Mode")
        #expect(saving.seconds == 900)
        #expect(saving.reason == "background, Low Power Mode")
        #expect(DeliveryHold.choose(foreground: true, pluggedIn: false, savingPower: "battery low").seconds == 0)
        #expect(DeliveryHold.choose(foreground: false, pluggedIn: true, savingPower: "phone hot").seconds == 0)
    }

    @Test func openingTheAppEndsTheHoldBeforeItFinishesReceiving() async {
        let conditions = PhoneConditions(foreground: false)
        let fx = session(conditions, stayAwake: false)
        await establishHold(fx)
        conditions.set(foreground: true)
        let session = fx.session
        let refresh = Task { await session.refreshDeliveryHold() }
        #expect(await fx.waitUntil { options(fx).count == 2 })
        ackOptions(fx)
        await refresh.value
        func pending() -> StreamEvidence.PendingAudio? {
            session.streamEvidence.value.pendingAudio(nowMs: fx.clock.nowMs)
        }
        #expect(held(fx) == nil && pending() == nil)
        fx.link.pushControl(WatchStats(v1: .init(
            flags: Self.capturing, spoolFramesUnsent: 100, reasonRaw: 1)))
        #expect(await fx.waitUntil { pending() == .durationMs(2_000) })
        await fx.clock.advance(by: 11_000)
        #expect(pending() == nil)
        fx.link.pushData(StreamTime(streamId: streamId, sequence: 109, sampleIndex: 109 * 320, wallMs: 0))
        fx.link.pushData(data(9, 20))
        #expect(await fx.waitUntil { pending() == .fromMs(fx.clock.nowMs - 1_600) })
        fx.link.pushData(data(29, 20))
        #expect(await fx.waitUntil { pending() == nil })
        fx.link.pushControl(WatchStats(v1: .init(
            flags: Self.capturing, spoolFramesUnsent: 5_000, reasonRaw: 1)))
        #expect(await fx.waitUntil { pending() == .durationMs(100_000) })
        fx.link.pushControl(Self.stats(Self.capturing, reason: 1))
        #expect(await fx.waitUntil { pending() == nil })
    }

    // Background on battery asks for the hold; coming on screen asks for live audio at once (the
    // app pushes it); the charger is noticed by the keepalive tick with no push at all. Each
    // change is one line in the log, and an unchanged choice is never re-sent.
    @Test func optionsFollowTheAppBetweenBackgroundForegroundAndCharger() async {
        let conditions = PhoneConditions(foreground: false)
        let fx = session(conditions, stayAwake: false)
        await fx.authorize()
        #expect(await fx.waitUntil { options(fx).count == 1 })
        #expect(options(fx).last?.maxHoldSeconds == 300)
        #expect(options(fx).last?.features
            == ReceiverOptions.featureWatchStats | ReceiverOptions.featureStreamTime)
        ackOptions(fx)
        #expect(await fx.waitUntil { held(fx)?.holdSeconds == 300 })

        conditions.set(foreground: true)
        let session = fx.session
        let refresh = Task { await session.refreshDeliveryHold() }
        #expect(await fx.waitUntil { options(fx).count == 2 })
        #expect(options(fx).last?.maxHoldSeconds == 0)
        ackOptions(fx)
        await refresh.value
        #expect(held(fx) == nil)

        // Back in the background, but on the charger: still live, so nothing new to say.
        conditions.set(foreground: false, pluggedIn: true)
        await fx.clock.advance(by: 6_000)
        #expect(options(fx).count == 2)

        // Unplugged: the next keepalive tick notices, with nobody pushing.
        conditions.set(foreground: false, pluggedIn: false)
        await fx.clock.advance(by: 5_000)
        #expect(await fx.waitUntil { options(fx).count == 3 })
        #expect(options(fx).last?.maxHoldSeconds == 300)
        ackOptions(fx)
        await fx.clock.advance(by: 10_000)
        #expect(options(fx).count == 3, "an unchanged choice is never sent again")

        #expect(fx.lines.lines.filter { $0.hasPrefix("hold ") } == [
            "hold 300 s: background, on battery",
            "hold 0 s: foreground",
            "hold 300 s: background, on battery",
        ])
        #expect(fx.link.resyncCount == 0)
    }

    // The app most inclined to ping — awake on its own account, which pings a quiet watch every
    // five seconds when live — sends nothing at all through an acknowledged hold, and does not
    // ask the watch what it is doing either.
    @Test func noKeepalivePingsOrVerifiesWhileTheWatchHolds() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: true)
        await establishHold(fx)
        let readsBefore = fx.link.infoReads

        for _ in 0..<58 { await fx.clock.advance(by: 5_000) }

        #expect(pings(fx).isEmpty)
        #expect(fx.link.infoReads == readsBefore)
        #expect(fx.link.resyncCount == 0)
        #expect(fx.session.state.value == .streaming(streamId: streamId))
        #expect(fx.session.streamEvidence.value.verdict(nowMs: fx.clock.nowMs) == .watchHoldsAudio)
    }

    // A link that dies during a hold: silence is the plan for the whole hold and its slack, and
    // then the keepalive checks, nobody answers, and the link is rebuilt within seconds.
    @Test func aSilentHoldRebuildsTheLinkOnlyOnceABurstIsOverdue() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: false)
        let heldAt = await establishHold(fx)
        let readsBefore = fx.link.infoReads
        fx.link.failInfoReads = true // nothing answers any more; nothing arrives either

        await fx.clock.advance(by: heldAt + Int64(Self.hold) * 1_000 - fx.clock.nowMs)
        #expect(fx.link.resyncCount == 0)
        #expect(pings(fx).isEmpty)
        #expect(fx.link.infoReads == readsBefore)

        await fx.clock.advance(by: heldAt + Self.allowanceMs - 5_000 - fx.clock.nowMs)
        #expect(fx.link.resyncCount == 0, "a burst is not overdue until the hold and its slack have passed")
        #expect(pings(fx).isEmpty)

        await fx.clock.advance(by: 30_000)
        #expect(fx.link.resyncCount >= 1)
        #expect(pings(fx).count == 2)
        #expect(fx.lines.lines.contains { $0.hasPrefix("hold: nothing from the watch for ") })
        #expect(fx.lines.lines.contains("rebuilding the link: 2 keepalive pings unanswered"))
    }

    // A two-microphone clip (protocol Section 4.9) crosses the same data channel as the recording
    // and is no part of it: the open segment is untouched and picks up where it was, a damaged
    // piece costs nothing, and a burst that never came is still noticed on time behind it.
    @Test func aTwoMicrophoneClipNeitherTouchesTheRecordingNorHidesAnOverdueBurst() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: false)
        let heldAt = await establishHold(fx)
        let received = LineBox()
        await fx.session.setDualMicHandler { inbound in
            switch inbound {
            case .state(let state): received.append("state \(state.totalBytes)")
            case .audio(let piece): received.append("audio \(piece.offset)+\(piece.data.count)")
            }
        }
        let readsBefore = fx.link.infoReads
        let sinkBefore = fx.sink.events
        fx.link.pushControl(DualMicState(
            phaseRaw: 2, detail: 0, channels: 2, clipId: 7, sampleRateHz: 16_000, totalBytes: 9_600,
            crc32: 1, droppedMs: 0, overruns: 0, gainMdb: 0, startWallMs: 0))
        // Control and audio are read by tasks of their own, in no fixed order.
        #expect(await fx.waitUntil { !received.lines.isEmpty })

        // Pieces all the way through the hold and past the moment the burst was due.
        var pieces = 0
        while fx.clock.nowMs < heldAt + Self.allowanceMs - 10_000 {
            fx.link.pushData(DualMicAudio(clipId: 7, offset: UInt32(pieces * 240), data: Array(repeating: 1, count: 240)))
            pieces += 1
            await fx.clock.advance(by: 5_000)
        }
        fx.link.pushDataBytes([UInt8(MessageId.dualMicAudio), 7, 0, 0])
        #expect(fx.link.infoReads == readsBefore, "not overdue yet")
        for _ in 0..<8 {
            fx.link.pushData(DualMicAudio(clipId: 7, offset: UInt32(pieces * 240), data: Array(repeating: 1, count: 240)))
            pieces += 1
            await fx.clock.advance(by: 5_000)
        }
        #expect(fx.link.infoReads > readsBefore)
        #expect(fx.lines.lines.contains { $0.hasPrefix("hold: no audio for ") })
        #expect(!fx.lines.lines.contains { $0.hasPrefix("burst: ") })
        #expect(received.lines.first == "state 9600")
        #expect(received.lines.dropFirst() == ArraySlice((0..<pieces).map { "audio \($0 * 240)+240" }))

        #expect(fx.sink.events == sinkBefore)
        #expect(fx.session.state.value == .streaming(streamId: streamId))
        fx.link.pushData(data(9, 5))
        #expect(await fx.waitUntil { fx.sink.appends.flatMap { $0 }.count == 14 })
        #expect(fx.sink.appends.flatMap { $0 }.map(\.sequence) == Array(0...13))
        #expect(fx.sink.gaps.isEmpty)
        #expect(fx.link.resyncCount == 0)
    }

    // Coming on screen ends the hold, and with it every timing it stretched: an awake app pings a
    // quiet watch within one interval again, and a watch that stops answering gets the link
    // rebuilt in seconds.
    @Test func liveTimingsComeBackWhenTheHoldEnds() async {
        let conditions = PhoneConditions(foreground: false)
        let fx = session(conditions, stayAwake: true)
        await establishHold(fx)
        await fx.clock.advance(by: 60_000)
        #expect(pings(fx).isEmpty)

        conditions.set(foreground: true)
        let session = fx.session
        let refresh = Task { await session.refreshDeliveryHold() }
        #expect(await fx.waitUntil { options(fx).count == 2 })
        #expect(options(fx).last?.maxHoldSeconds == 0)
        ackOptions(fx)
        await refresh.value
        #expect(held(fx) == nil)

        // Within two ticks of the options write (the first may land under five seconds after it).
        await fx.clock.advance(by: 10_000)
        #expect(pings(fx).count == 1)
        await fx.clock.advance(by: 15_000)
        #expect(fx.link.resyncCount >= 1)
    }

    // Every burst opens with a STATE_CHANGED, and the watch holds again only once it has heard a
    // control message from us since that burst began — after 15 s of nothing it presumes us gone.
    // A quiet burst (STATE_CHANGED and STREAM_TIME, nothing held) has no checkpoint to do that, so
    // each probe during a hold gets exactly one prompt reply, with the keepalive resting: even
    // seconds after our last write, where the live rule stays silent, and even when the reply
    // cannot go out at the first try.
    @Test func eachBurstsProbeGetsOnePromptReplyDuringAHold() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: false)
        await establishHold(fx)
        await fx.clock.advance(by: 290_000)
        #expect(pings(fx).isEmpty)

        func quietBurst() {
            fx.link.pushControl(StateChanged(serviceStateRaw: ServiceState.streaming.rawValue))
            fx.link.pushData(StreamTime(
                streamId: streamId, sequence: 9, sampleIndex: 9 * 320, wallMs: 1_788_193_751_778))
        }
        func ackLastPing() {
            fx.link.pushControl(Ack(requestToken: pings(fx).last?.requestToken ?? -1, statusRaw: 0))
        }

        quietBurst()
        #expect(await fx.waitUntil { pings(fx).count == 1 })
        ackLastPing()
        await fx.clock.advance(by: 2_000)
        #expect(pings(fx).count == 1, "one reply per probe")

        // An early burst two seconds after that reply.
        quietBurst()
        #expect(await fx.waitUntil { pings(fx).count == 2 })
        ackLastPing()
        await fx.clock.advance(by: 2_000)
        #expect(pings(fx).count == 2)

        // The reply cannot be written at first; it is tried again a second later.
        fx.link.failControlWrites = true
        quietBurst()
        await fx.clock.advance(by: 1_500)
        #expect(pings(fx).count == 2)
        fx.link.failControlWrites = false
        await fx.clock.advance(by: 1_000)
        #expect(pings(fx).count == 3)
        ackLastPing()

        await fx.clock.advance(by: 20_000)
        #expect(pings(fx).count == 3, "nothing more until the next probe")
        #expect(fx.link.resyncCount == 0)
        #expect(held(fx) != nil)
    }

    // The burst at the end of a hold is ordinary audio to the receive path: stored contiguously,
    // checkpointed through its last frame, no gap invented for the minutes it waited. And it is
    // one line in the log, saying how much came, how fast, and how late its first frame was.
    @Test func aBurstAfterAHoldIsStoredCheckpointedAndLogged() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: false)
        let heldAt = await establishHold(fx)
        await fx.clock.advance(by: 290_000)
        #expect(pings(fx).isEmpty)

        let burstAt = fx.clock.nowMs
        let wallMs: Int64 = 1_788_193_751_778
        fx.link.pushData(StreamTime(
            streamId: streamId, sequence: 109, sampleIndex: 109 * 320, wallMs: UInt64(wallMs)))
        for first in stride(from: 9, to: 109, by: 20) { fx.link.pushData(data(UInt32(first), 20)) }
        #expect(await fx.waitUntil { fx.sink.appends.flatMap { $0 }.last?.sequence == 108 })
        #expect(await fx.waitUntil { fx.checkpoints().count >= 2 })
        ackCheckpoint(fx)
        await fx.clock.advance(by: 4_000)

        #expect(fx.sink.appends.flatMap { $0 }.map(\.sequence) == Array(0...108))
        #expect(fx.sink.gaps.isEmpty)
        #expect(fx.checkpoints().last?.highestContiguousSequencePersisted == 108)
        #expect(fx.link.resyncCount == 0)

        // Frame 9 was captured 100 frames (2 s) before the STREAM_TIME's sample. (This clock
        // starts at zero rather than at an epoch time, so the figure only checks the arithmetic.)
        let lateS = (burstAt - (wallMs - 2_000)) / 1_000
        #expect(fx.lines.lines.filter { $0.hasPrefix("burst: ") } == [
            "burst: 100 frame(s) over 0.0 s, first frame \(lateS) s late by the watch clock, "
                + "\((burstAt - heldAt) / 1_000) s after the hold began"
        ])
        #expect(fx.session.streamEvidence.value.verdict(nowMs: fx.clock.nowMs) == .watchHoldsAudio)
    }

    // A watch that acknowledges a hold it cannot keep — firmware without held delivery, or its
    // spool on the heap — streams as before and says holding=0 in the statistics right after the
    // options. The session must then keep live timings, or it would stop pinging a watch that is
    // streaming live and give a dead link six minutes instead of seconds.
    @Test func aWatchThatCannotHoldKeepsLiveTimings() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: true)
        await fx.authorize()
        #expect(await fx.waitUntil { options(fx).count == 1 })
        // As the watch sends them: the ACK, and its statistics right behind it — which the control
        // loop may handle before the request that is waiting for the ACK has read it.
        ackOptions(fx)
        fx.link.pushControl(Self.stats(Self.spoolRam | Self.capturing, reason: 1))
        let line = "hold: 300 s acknowledged, but the watch is sending audio as it is captured; "
            + "live timings"
        #expect(await fx.waitUntil { fx.lines.lines.contains(line) })
        #expect(held(fx) == nil)

        await fx.clock.advance(by: 6_000)
        #expect(pings(fx).count == 1)
    }

    // Before any statistics, an acknowledged hold is taken at its word.
    @Test func anAcknowledgedHoldIsInEffectBeforeTheWatchSaysAnything() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: true)
        await fx.authorize()
        #expect(await fx.waitUntil { options(fx).count == 1 })
        ackOptions(fx)
        #expect(await fx.waitUntil { held(fx)?.holdSeconds == 300 })
        await fx.clock.advance(by: 60_000)
        #expect(pings(fx).isEmpty)
    }

    // The watch clears its holding bit while it sends what it held, and its burst and periodic
    // statistics go out exactly then. Read literally, every statistics message after the first
    // would end the hold. Only a spool that can no longer hold does.
    @Test func statisticsSentWhileABurstDrainsDoNotEndTheHold() async {
        let fx = session(PhoneConditions(foreground: false), stayAwake: true)
        await establishHold(fx)

        fx.link.pushControl(Self.stats(Self.spoolRam | Self.capturing, reason: 4))
        fx.link.pushControl(Self.stats(Self.spoolRam | Self.capturing, reason: 2))
        await fx.clock.advance(by: 60_000)
        #expect(held(fx) != nil)
        #expect(pings(fx).isEmpty)

        fx.link.pushControl(Self.stats(Self.capturing, reason: 2))
        #expect(await fx.waitUntil { held(fx) == nil })
        await fx.clock.advance(by: 6_000)
        #expect(pings(fx).count == 1)
    }
}
