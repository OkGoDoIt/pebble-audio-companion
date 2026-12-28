import Foundation
import SegmentStore
import Testing
import WireProtocol

@testable import Receiver

// Which watch records, and the hand-over from one to another. The watches here answer as the
// firmware does; `TwoWatchRehearsalTests` runs the same against the firmware itself.
@Suite struct WatchReceiversTests {
    private let w2 = TwoWatchPhone.w2

    // --- one watch --------------------------------------------------------------------------

    @Test("with one watch there is one receiver, and the app reads it as it is")
    func oneWatch() async throws {
        let phone = try TwoWatchPhone(watches: 1)
        let watch = phone.watch(.first)
        await phone.watches.start()
        watch.comesIntoReach()
        await phone.pass(2_000)
        watch.sends(8)
        await phone.pass(500)
        #expect(phone.watches.sessions.count == 1)
        #expect(phone.watches.face.state.value == phone.watches.session.state.value)
        #expect(phone.watches.face.state.value.isStreaming)
        #expect(await phone.stored(.first) == 8)
        #expect(watch.count(of: PauseRequest.self) == 0)
        #expect(watch.count(of: ResumeRequest.self) == 0)
        #expect(phone.row(.first)?.isRecording == true)
        #expect(phone.registry.active.value == ActiveWatch(id: .first))
        #expect(phone.onRecord.value.isEmpty)
    }

    @Test("a phone that has met no watch has a receiver for the first one, and lists none")
    func noWatchYet() async throws {
        let phone = try TwoWatchPhone(watches: 0)
        #expect(phone.watches.sessions.count == 1)
        #expect(phone.watches.list.value.isEmpty)
        #expect(!phone.watches.isRunning)
        await phone.watches.start()
        #expect(phone.watches.isRunning)
        #expect(phone.links.link(.first).connects == 1)
    }

    // --- a second watch that is not in use ------------------------------------------------------

    @Test("the watch not in use is connected with its microphone off, and is left alone")
    func parked() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        #expect(first.isRecording)
        #expect(!second.isRecording)
        #expect(second.count(of: PauseRequest.self) == 1)
        #expect(second.count(of: EnableRequest.self) == 0)
        #expect(phone.row(w2)?.isConnected == true)
        #expect(phone.row(w2)?.isRecording == false)
        #expect(phone.row(.first)?.isInUse == true)

        let writes = second.link.controlWrites.count
        let reads = second.link.infoReads
        for _ in 0..<30 {
            first.sends(2)
            await phone.pass(20_000, step: 1_000)
        }
        #expect(second.link.controlWrites.count == writes, "ten minutes of nothing to say")
        #expect(second.link.infoReads == reads)
        #expect(second.link.resyncCount == 0)
    }

    @Test("a watch not in use that comes back is told again to stop its microphone")
    func parkedAgain() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let second = phone.watch(w2)
        second.goesOutOfReach()
        await phone.pass(5_000)
        #expect(phone.row(w2)?.isConnected == false)
        #expect(phone.watch(.first).isRecording)
        second.comesIntoReach()
        await phone.pass(3_000)
        #expect(second.count(of: PauseRequest.self) == 2)
        #expect(!second.isRecording)
    }

    @Test("one that had more to send than a pause allows is asked again, until it is empty")
    func parkedWithALongBacklog() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let second = phone.watch(w2)
        second.goesOutOfReach()
        second.isMidStream(at: 500, stream: 0x777)
        await phone.pass(1_000)
        second.comesIntoReach()
        await phone.pass(3_000)
        let asked = second.count(of: PauseRequest.self)
        // It goes on sending what it held for as long as the firmware lets a pause wait.
        for _ in 0..<60 {
            second.sends(32)
            await phone.pass(2_000, step: 500)
        }
        #expect(second.count(of: PauseRequest.self) == asked)
        await phone.pass(8_000)
        #expect(second.count(of: PauseRequest.self) == asked + 1, "the rest is still on the watch")
        second.sends(16)
        await phone.pass(60_000, step: 1_000)
        #expect(second.count(of: PauseRequest.self) == asked + 1, "it had time to send all of that")
        #expect(await phone.stored(w2) == 60 * 32 + 16)
    }

    @Test("a pause it never heard is asked for again")
    func pauseIsRepeated() async throws {
        let phone = try TwoWatchPhone()
        let second = phone.watch(w2)
        second.missedPauses = 1
        await phone.wearsTheFirst()
        #expect(second.isRecording)
        await phone.pass(20_000)
        #expect(!second.isRecording)
        #expect(second.count(of: PauseRequest.self) == 2)
    }

    // --- changing watch ---------------------------------------------------------------------------

    @Test("the old watch stops only once audio of the new one is stored")
    func handOver() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        await phone.watches.record(from: w2)
        #expect(phone.registry.active.value == ActiveWatch(id: .first, next: w2, nextReason: .chosen))
        #expect(phone.row(w2)?.isTakingOver == true)
        await phone.pass(5_000)
        #expect(second.isRecording)
        #expect(first.isRecording, "nothing of the new one is here yet")
        #expect(phone.watches.face.state.value == phone.watches.session.state.value)
        #expect(first.count(of: PauseRequest.self) == 0)

        let from = phone.clock.nowMs
        second.sends(1)
        await phone.pass(1_000)
        #expect(await phone.stored(w2) == 1)
        #expect(!first.isRecording)
        #expect(second.isRecording)
        let active = phone.registry.active.value
        #expect(active.id == w2)
        #expect(active.reason == .chosen)
        #expect(active.next == nil)
        #expect(try #require(active.sinceMs) >= from)
        #expect(phone.watches.face.deviceName.value == phone.links.link(w2).deviceName.value)
        #expect(phone.row(w2)?.isInUse == true)
        #expect(phone.row(.first)?.isInUse == false)
    }

    /// A person's own stop ends the conversation. This one must not: the other watch is recording
    /// the rest of it. And the watch goes on with the same stream when it is worn again, so what
    /// it was not recording is a gap in it, and that gap is the other watch's time.
    @Test("the old recording ends as a hand-over, after the change is on record, and there and back")
    func handOverIsOnRecord() async throws {
        let phone = try TwoWatchPhone(startingAtMs: 1_781_082_000_000)
        await phone.wearsTheFirst()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        first.tellsTheTime()
        await phone.pass(500)
        #expect(phone.onRecord.value.isEmpty)
        await phone.watches.record(from: w2)
        await phone.pass(1_000)
        second.sends(8)
        await phone.pass(1_000)
        #expect(phone.onRecord.value.map(\.active) == [phone.registry.active.value])
        #expect(phone.onRecord.value.map(\.firstIsOpen) == [true])
        first.sends(4) // what it still held
        await phone.pass(8_000)
        #expect(await phone.endings(.first) == [nil], "there may be more to come")
        await phone.pass(8_000)
        #expect(await phone.endings(.first) == [CloseReasonMeta.kindHandedOver])
        #expect(await phone.endings(w2) == [nil])
        #expect(await phone.stored(.first) == 12)
        #expect(phone.row(.first)?.isRecording == false)

        await phone.pass(3_600_000, step: 10_000)
        await phone.watches.record(from: .first)
        await phone.pass(2_000)
        first.sends(8)
        await phone.pass(20_000)
        #expect(phone.onRecord.value.map(\.active.id) == [w2, .first])
        #expect(await phone.endings(.first) == [CloseReasonMeta.kindHandedOver, nil])
        #expect(await phone.endings(w2) == [CloseReasonMeta.kindHandedOver])
        #expect(await phone.stored(.first) == 20)
        #expect(await phone.stored(w2) == 8)
        let gaps = await phone.recordings(.first).map(\.gaps)
        #expect(gaps.first?.isEmpty == true)
        #expect(gaps.last?.map(\.origin) == [GapMeta.originOtherWatch])
        #expect(try #require(gaps.last?.first).missingFrameCount > 3_600_000 / 20)
    }

    @Test("each recording says which watch and firmware made it, there and back")
    func capturedBy() async throws {
        let phone = try TwoWatchPhone()
        let said = [
            WatchID.first: CapturedByMeta(hardware: "obelix_pvt", firmware: "v4.48.0-1590-g874d13f3d"),
            w2: CapturedByMeta(hardware: "getafix_dvt2", firmware: "v4.48.0-1618-gef7b0fe26"),
        ]
        for (id, source) in said {
            // The first one's board is known from having the audio service and not naming a board.
            phone.links.link(id).watchHardware.value.note(revision: id == .first ? "" : source.hardware)
            phone.links.link(id).watchFirmwareRevision.value = source.firmware
        }
        await phone.wearsTheFirst()
        for id in [w2, .first] {
            await phone.watches.record(from: id)
            await phone.pass(2_000)
            phone.watch(id).sends(8)
            await phone.pass(20_000)
        }
        #expect(await phone.recordings(.first).map(\.capturedBy) == [said[.first], said[.first]])
        #expect(await phone.recordings(w2).map(\.capturedBy) == [said[w2]])
    }

    @Test("a watch that says what it is after its first audio has it filled in, once")
    func capturedByArrivesLate() async throws {
        let phone = try TwoWatchPhone(watches: 1)
        let link = phone.links.link(.first)
        await phone.watches.start()
        phone.watch(.first).comesIntoReach()
        await phone.pass(3_000)
        phone.watch(.first).sends(4)
        await phone.pass(500)
        #expect(await phone.recordings(.first).map(\.capturedBy) == [nil], "unknown is not guessed")
        link.watchHardware.value.revision = "getafix_dvt2"
        phone.watch(.first).sends(4)
        await phone.pass(500)
        #expect(await phone.recordings(.first).map(\.capturedBy) == [CapturedByMeta(hardware: "getafix_dvt2")])
        // Nothing more is said in this recording; the end of it is early enough.
        link.watchFirmwareRevision.value = "v4.48.0-1618-gef7b0fe26"
        phone.watch(.first).goesOutOfReach()
        await phone.pass(1_000)
        let whole = CapturedByMeta(hardware: "getafix_dvt2", firmware: "v4.48.0-1618-gef7b0fe26")
        #expect(await phone.recordings(.first).map(\.capturedBy) == [whole])
    }

    @Test("worn again in a quiet room, a watch records from the start, though it sends nothing")
    func backInAQuietRoom() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        await phone.watches.record(from: w2)
        await phone.pass(1_000)
        phone.watch(w2).sends(8)
        await phone.pass(30_000)
        #expect(await phone.endings(.first) == [CloseReasonMeta.kindHandedOver])
        await phone.watches.record(from: .first)
        await phone.pass(3_000)
        #expect(phone.watch(.first).isRecording)
        #expect(await phone.endings(.first) == [CloseReasonMeta.kindHandedOver, nil])
        await phone.pass(60_000, step: 1_000)
        #expect(phone.registry.active.value.id == .first)
        #expect(phone.watches.face.state.value.isStreaming)
        #expect(phone.watch(.first).link.resyncCount == 0)
        phone.watch(.first).sends(4)
        await phone.pass(1_000)
        #expect(await phone.stored(.first) == 12)
    }

    @Test("a watch not in use that comes and goes with nothing to send leaves no recordings behind")
    func comingAndGoing() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        for _ in 0..<5 {
            await phone.pass(20_000, step: 1_000)
            phone.watch(w2).goesOutOfReach()
            await phone.pass(5_000)
            phone.watch(w2).comesIntoReach()
        }
        await phone.pass(20_000, step: 1_000)
        #expect(await phone.recordings(w2).isEmpty)
        #expect(await phone.endings(.first) == [nil])
    }

    /// Within reach for a moment: its microphone comes on with the connection, and this much is
    /// recorded before it hears that it is not in use.
    private func passesBy(_ phone: TwoWatchPhone, _ id: WatchID, records frames: Int, staysMs: Int64 = 20_000) async {
        let watch = phone.watch(id)
        watch.beforeItIsPaused = { watch.sends(frames) }
        watch.comesIntoReach()
        await phone.pass(100)
        #expect(watch.beforeItIsPaused == nil, "it never turned its microphone on")
        await phone.pass(staysMs, step: 500)
        watch.goesOutOfReach()
        await phone.pass(1_000)
    }

    /// The first was worn until the second was put on, and has been put away since.
    private func wearsTheSecond(_ phone: TwoWatchPhone) async {
        for id in [WatchID.first, w2] where !phone.watch(id).tellsTheTimeWhenAsked {
            phone.watch(id).tellsTheTimeWhenAsked = true
        }
        await phone.wearsTheFirst()
        await phone.watches.record(from: w2)
        await phone.pass(1_000)
        phone.watch(w2).sends(8)
        await phone.pass(20_000, step: 500)
        phone.watch(.first).goesOutOfReach()
        await phone.pass(1_000)
    }

    @Test("a watch not in use at the edge of reach leaves no recordings, however often it connects")
    func edgeOfReach() async throws {
        let phone = try TwoWatchPhone()
        await wearsTheSecond(phone)
        #expect(phone.registry.active.value.id == w2)
        #expect(await phone.recordings(.first).count == 1)
        for visit in 1...8 {
            await phone.pass(11 * 60_000, step: 5_000)
            // Some connections do not last until it is clear that nothing more is to come.
            await passesBy(phone, .first, records: visit * 2, staysMs: visit.isMultiple(of: 3) ? 3_000 : 20_000)
        }
        #expect(await phone.recordings(.first).count == 1)
        #expect(await phone.stored(.first) == 8)

        // Worn again, it records from then on, and nothing in between is called lost.
        phone.watch(.first).comesIntoReach()
        await phone.pass(2_000)
        let worn = phone.clock.nowMs
        await phone.watches.record(from: .first)
        await phone.pass(1_000)
        phone.watch(.first).sends(50)
        await phone.pass(2_000)
        #expect(phone.registry.active.value.id == .first)
        let recordings = await phone.recordings(.first)
        #expect(recordings.count == 2)
        #expect(await phone.stored(in: recordings.last) == 50)
        #expect(recordings.last.map { $0.receivedAtMs >= worn } == true)
        #expect(recordings.allSatisfy { $0.gaps.allSatisfy { $0.origin != GapMeta.originSequenceSkip } })
    }

    @Test("only the link of a watch not in use takes its time, and no longer once it is to record")
    func idleLinks() async throws {
        let phone = try TwoWatchPhone()
        func idle() -> [Bool] { [WatchID.first, w2].map { phone.links.link($0).isIdle } }
        await phone.wearsTheFirst()
        #expect(idle() == [false, true])
        // It is out of reach when it is chosen.
        phone.watch(w2).goesOutOfReach()
        await phone.watches.record(from: w2)
        #expect(idle() == [false, false])
        phone.watch(w2).comesIntoReach()
        await phone.pass(1_000)
        phone.watch(w2).sends(8)
        await phone.pass(2_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(idle() == [true, false])
    }

    @Test("a watch that was never worn leaves no recording by connecting")
    func neverWorn() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        phone.watch(w2).goesOutOfReach()
        for _ in 0..<3 {
            await phone.pass(60_000, step: 5_000)
            await passesBy(phone, w2, records: 6)
        }
        #expect(await phone.recordings(w2).isEmpty)
    }

    @Test("what a watch still held from before the change arrives, over as many connections as it takes")
    func heldFromBefore() async throws {
        let phone = try TwoWatchPhone()
        for id in [WatchID.first, w2] { phone.watch(id).tellsTheTimeWhenAsked = true }
        await phone.wearsTheFirst()
        let first = phone.watch(.first)
        first.goesOutOfReach()
        await phone.watches.record(from: w2)
        await phone.pass(1_000)
        phone.watch(w2).sends(8)
        await phone.pass(15 * 60_000, step: 5_000)
        // It comes back with ten seconds of its own, and is gone before all of it is here.
        first.comesIntoReach()
        await phone.pass(100)
        first.sends(300)
        first.tellsTheTime(ahead: 200)
        await phone.pass(1_000)
        first.goesOutOfReach()
        await phone.pass(15 * 60_000, step: 5_000)
        first.comesIntoReach()
        await phone.pass(100)
        first.sends(200, afterPause: false)
        first.sends(4, afterPause: true)
        await phone.pass(20_000, step: 500)
        #expect(await phone.stored(.first) == 8 + 300 + 200)
        first.goesOutOfReach()
        await phone.pass(60_000, step: 5_000)
        await passesBy(phone, .first, records: 6)
        #expect(await phone.stored(.first) == 8 + 300 + 200)
    }

    @Test("a watch that recorded by itself for minutes may have been worn: that is kept")
    func recordedByItself() async throws {
        let phone = try TwoWatchPhone()
        await wearsTheSecond(phone)
        let first = phone.watch(.first)
        let before = await phone.stored(.first)
        first.beforeItIsPaused = { first.sends(3 * 60 * 50) }
        first.comesIntoReach()
        await phone.pass(20_000, step: 500)
        #expect(await phone.stored(.first) == before + 3 * 60 * 50)
        // And that does not change what comes after.
        let recordings = await phone.recordings(.first).count
        first.goesOutOfReach()
        await phone.pass(11 * 60_000, step: 5_000)
        await passesBy(phone, .first, records: 6)
        #expect(await phone.recordings(.first).count == recordings)
    }

    @Test("unless it can say that nobody touched it", arguments: [false, true])
    func recordedByItselfUntouched(isTouched: Bool) async throws {
        let phone = try TwoWatchPhone()
        for id in [WatchID.first, w2] {
            phone.watch(id).tellsTheTimeWhenAsked = true
            phone.links.link(id).infoBytes = FakeAudioGattLink.defaultInfo(
                watchCapabilities: ProtocolConstants.capabilityPresence
                    | ProtocolConstants.capabilityReceiverOptions).encode()
        }
        await wearsTheSecond(phone)
        let first = phone.watch(.first)
        let before = await phone.stored(.first)
        await phone.pass(5 * 60_000, step: 5_000)
        if isTouched { first.isPressed() }
        await phone.pass(5 * 60_000, step: 5_000)
        first.beforeItIsPaused = {
            for _ in 0..<3 { first.sends(60 * 50) }
        }
        first.comesIntoReach()
        await phone.pass(20_000, step: 500)
        #expect(await phone.stored(.first) == before + (isTouched ? 3 * 60 * 50 : 0))
    }

    @Test("a stalled link does not make a watch forget what it has not sent")
    func stalledWithABacklog() async throws {
        let phone = try TwoWatchPhone()
        await wearsTheSecond(phone)
        await phone.pass(11 * 60_000, step: 5_000)
        let first = phone.watch(.first)
        let before = first.forgetsBelow
        first.beforeItIsPaused = {
            first.sends(10)
            first.tellsOfAPause(after: 30_000, frames: 4_000)
        }
        first.comesIntoReach()
        await phone.pass(30_000, step: 500)
        #expect(first.forgetsBelow == before)
    }

    @Test("a watch put on as it comes back records what it heard from the start")
    func putOnAsItComesBack() async throws {
        let phone = try TwoWatchPhone()
        await wearsTheSecond(phone)
        await phone.pass(11 * 60_000, step: 5_000)
        await passesBy(phone, .first, records: 4, staysMs: 3_000)
        await phone.pass(11 * 60_000, step: 5_000)
        let first = phone.watch(.first)
        // It never heard that anyone has the four of the time before, so it sends them again.
        first.beforeItIsPaused = { first.sends(10) }
        first.comesIntoReach()
        await phone.pass(2_000)
        await phone.watches.record(from: .first)
        await phone.pass(1_000)
        first.sends(20)
        await phone.pass(2_000)
        let recordings = await phone.recordings(.first)
        #expect(recordings.count == 2)
        #expect(await phone.stored(in: recordings.last) == 30, "and not the four of the time before")
    }

    @Test("the app started again still knows what is not wanted")
    func edgeOfReachAfterARelaunch() async throws {
        let store: @Sendable (URL, WatchID) -> any ReceiverResumeStore = {
            FileReceiverResumeStore(root: $0, watch: $1)
        }
        let before = try TwoWatchPhone(resumeStore: store)
        await wearsTheSecond(before)
        await before.watches.stop()
        await before.pass(1_000)
        let after = try TwoWatchPhone(
            relaunching: before.defaults, root: before.root, resumeStore: store,
            startingAtMs: before.clock.nowMs + 60_000)
        await after.watches.start()
        let first = after.watch(.first)
        first.isMidStream(at: 5_000, of: before.watch(.first))
        await passesBy(after, .first, records: 6)
        #expect(await after.recordings(.first).count == 1)
        #expect(await after.stored(.first) == 8)
    }

    @Test("a person's own pause still ends the recording as theirs", arguments: [1, 2])
    func ownPause(watches: Int) async throws {
        let phone = try TwoWatchPhone(watches: watches)
        let first = phone.watch(.first)
        await phone.watches.start()
        first.comesIntoReach()
        await phone.pass(2_000)
        first.sends(8)
        await phone.pass(500)
        phone.intent.value = .paused
        async let paused = phone.watches.pause()
        await phone.pass(1_000)
        #expect(await paused)
        #expect(await phone.endings(.first) == [CloseReasonMeta.kindStopped])
        #expect(phone.onRecord.value.isEmpty)
    }

    @Test("what the new watch still held from before does not count as recording now")
    func oldAudioDoesNotSettleIt() async throws {
        let phone = try TwoWatchPhone()
        let second = phone.watch(w2)
        second.keptFromRecording = .pausedLowBattery
        await phone.wearsTheFirst()
        await phone.watches.record(from: w2)
        await phone.pass(1_000)
        second.sends(32)
        await phone.pass(20_000)
        #expect(await phone.stored(w2) == 32)
        #expect(phone.registry.active.value.id == .first)
        #expect(phone.watch(.first).isRecording, "the only microphone that is on")

        second.canRecordAgain()
        second.sends(1)
        await phone.pass(1_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(!phone.watch(.first).isRecording)
    }

    @Test("in a quiet room, where no audio comes, the new watch is taken at its word")
    func quietRoom() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        await phone.watches.record(from: w2)
        await phone.pass(8_000)
        #expect(phone.registry.active.value.id == .first)
        await phone.pass(5_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(!phone.watch(.first).isRecording)
    }

    @Test("a watch chosen while it is out of reach takes over when it is back, and the other records until then")
    func chosenWhileAway() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        second.goesOutOfReach()
        await phone.pass(2_000)
        await phone.watches.record(from: w2)
        await phone.pass(120_000, step: 1_000)
        #expect(first.isRecording)
        #expect(phone.registry.active.value.next == w2)

        second.comesIntoReach()
        await phone.pass(3_000)
        second.sends(4)
        await phone.pass(1_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(!first.isRecording)
    }

    @Test("the choice survives the app being ended")
    func choiceIsKept() async throws {
        let before = try TwoWatchPhone()
        await before.wearsTheFirst()
        before.watch(w2).goesOutOfReach()
        await before.watches.record(from: w2)
        await before.pass(1_000)

        let phone = try TwoWatchPhone(relaunching: before.defaults)
        #expect(phone.registry.active.value.next == w2)
        await phone.wearsTheFirst()
        #expect(phone.watch(w2).isRecording)
        phone.watch(w2).sends(4)
        await phone.pass(1_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(!phone.watch(.first).isRecording)
    }

    @Test("choosing the watch in use again calls the change off")
    func calledOff() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let second = phone.watch(w2)
        await phone.watches.record(from: w2)
        await phone.pass(2_000)
        await phone.watches.record(from: .first)
        await phone.pass(2_000)
        #expect(!second.isRecording)
        #expect(phone.watch(.first).isRecording)
        second.sends(4)
        await phone.pass(15_000)
        #expect(phone.registry.active.value == ActiveWatch(id: .first, reason: .chosen))
    }

    /// A Round 2's build beside a Time 2's name would offer the wrong update, so nothing of the
    /// watch before may be left over, not even where the new one has said nothing yet.
    @Test("every reading is the new watch's from the moment it is in use")
    func readingsFollow() async throws {
        let phone = try TwoWatchPhone()
        let (one, two) = (phone.links.link(.first), phone.links.link(w2))
        one.deviceName.value = "Dana's Time 2"
        one.watchFirmwareRevision.value = "v4.48-1"
        one.watchBatteryPercent.value = 80
        one.watchHardware.value = WatchHardware(revision: "obelix_pvt")
        two.watchHardware.value = WatchHardware(revision: "getafix_dvt2")
        await phone.wearsTheFirst()
        let face = phone.watches.face
        #expect(face.watchFirmwareRevision.value == "v4.48-1")
        #expect(face.watchBatteryPercent.value == 80)

        // What a screen sees of the list in between: each row whole, never half of each watch.
        let mixed = Locked(0)
        let builds = phone.watches.face.watch.observe { build in
            let board = build.id == .first ? "obelix_pvt" : "getafix_dvt2"
            if build.hardware.revision != board || (build.id != .first && build.firmwareRevision == "v4.48-1") {
                mixed.withLock { $0 += 1 }
            }
        }
        let observation = phone.watches.list.observe { rows in
            for row in rows where row.firmwareRevision == "v4.48-1" && row.id != .first {
                mixed.withLock { $0 += 1 }
            }
        }
        await phone.watches.record(from: w2)
        await phone.pass(2_000)
        #expect(face.watchFirmwareRevision.value == "v4.48-1", "it is not in use yet")
        phone.watch(w2).sends(4)
        await phone.pass(1_000)
        #expect(phone.registry.active.value.id == w2)
        #expect(face.watchFirmwareRevision.value == nil)
        #expect(face.watchBatteryPercent.value == nil)
        #expect(face.watchHardware.value.revision == "getafix_dvt2")
        #expect(face.deviceName.value != "Dana's Time 2")
        two.watchFirmwareRevision.value = "v4.48-2"
        two.watchBatteryPercent.value = 55
        one.watchFirmwareRevision.value = "v4.48-3"
        one.watchBatteryPercent.value = 79
        #expect(face.watchFirmwareRevision.value == "v4.48-2")
        #expect(face.watchBatteryPercent.value == 55)
        #expect(phone.row(w2)?.firmwareRevision == "v4.48-2")
        #expect(phone.row(.first)?.firmwareRevision == "v4.48-3")
        #expect(face.watch.value.id == w2 && face.watch.value.firmwareRevision == "v4.48-2")
        #expect(mixed.value == 0)
        observation.cancel()
        builds.cancel()
    }

    @Test("with recording paused the change is immediate, and only the new watch records after")
    func whilePaused() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        phone.intent.value = .paused
        async let paused = phone.watches.pause()
        await phone.pass(1_000)
        #expect(await paused)
        await phone.watches.record(from: w2)
        #expect(phone.registry.active.value.id == w2)
        await phone.pass(2_000)
        #expect(!first.isRecording && !second.isRecording)

        phone.intent.value = .active
        async let resumed = phone.watches.resume()
        await phone.pass(1_000)
        #expect(await resumed)
        #expect(second.isRecording)
        #expect(!first.isRecording)
    }

    @Test("pausing in the middle of a change pauses both, and the chosen watch is the one that resumes")
    func pausedMidChange() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let (first, second) = (phone.watch(.first), phone.watch(w2))
        await phone.watches.record(from: w2)
        await phone.pass(2_000)
        #expect(first.isRecording && second.isRecording)
        phone.intent.value = .paused
        async let paused = phone.watches.pause()
        await phone.pass(2_000)
        #expect(await paused)
        #expect(!first.isRecording && !second.isRecording)
        #expect(phone.registry.active.value.id == w2)
    }

    @Test("the watch taking over sends at once, and holds like the other did once it is in use")
    func deliveryAcrossAChange() async throws {
        let phone = try TwoWatchPhone()
        for id in [WatchID.first, w2] {
            phone.links.link(id).infoBytes = FakeAudioGattLink.defaultInfo(
                watchCapabilities: ProtocolConstants.capabilityReceiverOptions).encode()
        }
        phone.hold.value = DeliveryHold(seconds: 300, reason: "test")
        await phone.wearsTheFirst()
        func holds(_ id: WatchID) -> [Int] {
            phone.watch(id).requests.compactMap { ($0 as? ReceiverOptions)?.maxHoldSeconds }
        }
        #expect(holds(.first) == [300])
        #expect(holds(w2) == [0])
        await phone.watches.record(from: w2)
        await phone.pass(2_000)
        #expect(holds(w2) == [0])
        phone.watch(w2).sends(4)
        await phone.pass(3_000)
        #expect(holds(w2) == [0, 300])
    }

    // --- the list ------------------------------------------------------------------------------

    @Test("the list is published when a row changes, and not otherwise")
    func listIsPublishedOnChange() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let published = Locked(0)
        let observation = phone.watches.list.observe { _ in published.withLock { $0 += 1 } }
        for _ in 0..<20 {
            phone.watch(.first).sends(8)
            await phone.pass(1_000)
        }
        #expect(published.value == 1, "only the one it starts with")
        phone.watches.rename(w2, to: "  Weekend  ")
        #expect(published.value == 2)
        #expect(phone.row(w2)?.name == "Weekend")
        phone.watches.rename(w2, to: " ")
        #expect(phone.row(w2)?.name == "Watch 2")
        observation.cancel()
    }

    @Test("control messages to every watch are counted")
    func everyWriteCounts() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let written = [WatchID.first, w2].map { phone.links.link($0).controlWrites.count }
        #expect(written.allSatisfy { $0 > 0 })
        #expect(phone.watches.outboundControlCount.value == written.reduce(0, +))
    }

    @Test("reconnecting says whether the watch came back")
    func reconnecting() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let second = phone.watch(w2)
        async let back = phone.watches.reconnect(w2)
        await phone.pass(500)
        #expect(second.link.resyncCount == 1)
        second.goesOutOfReach()
        await phone.pass(1_000)
        second.comesIntoReach()
        await phone.pass(2_000)
        #expect(await back)

        async let gone = phone.watches.reconnect(w2)
        await phone.pass(500)
        second.goesOutOfReach()
        await phone.pass(WatchReceivers.reconnectWaitMs + 1_000, step: 1_000)
        #expect(await gone == false)
        #expect(phone.watch(.first).isRecording)
    }

    // --- removing --------------------------------------------------------------------------------

    @Test("removing the watch in use leaves the other recording, and its recordings here")
    func removeTheOneInUse() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let second = phone.watch(w2)
        async let removed: Void = phone.watches.remove(.first)
        await phone.pass(2_000)
        await removed
        #expect(phone.registry.active.value.id == w2)
        #expect(phone.registry.active.value.reason == .removed)
        #expect(second.isRecording)
        #expect(phone.watches.list.value.map(\.id) == [w2])
        #expect(phone.links.removedLinks == [.first])
        #expect(phone.resumeStores.value[.first]?.saved == nil)
        #expect(await phone.stored(.first) == 8)
        #expect(await phone.store.openSegmentId(of: .first) == nil)
    }

    @Test("removing the watch not in use does not touch the one that records")
    func removeTheOther() async throws {
        let phone = try TwoWatchPhone()
        await phone.wearsTheFirst()
        let first = phone.watch(.first)
        let open = await phone.store.openSegmentId(of: .first)
        async let removed: Void = phone.watches.remove(w2)
        await phone.pass(1_000)
        await removed
        #expect(first.isRecording)
        #expect(first.link.resyncCount == 0)
        #expect(await phone.store.openSegmentId(of: .first) == open)
        #expect(phone.watches.list.value.map(\.id) == [.first])
        #expect(phone.registry.active.value == ActiveWatch(id: .first))
    }

    @Test("removing the only watch leaves the phone as it was before it met one")
    func removeTheOnlyOne() async throws {
        let phone = try TwoWatchPhone(watches: 1)
        let watch = phone.watch(.first)
        await phone.watches.start()
        watch.comesIntoReach()
        await phone.pass(2_000)
        async let removed: Void = phone.watches.remove(.first)
        await phone.pass(1_000)
        await removed
        #expect(phone.watches.list.value.isEmpty)
        #expect(!phone.watches.isRunning)
        #expect(watch.link.forgets == 1)
        #expect(phone.links.removedLinks.isEmpty)
        #expect(phone.registry.watch(.first)?.peripheralId == nil)
    }
}
