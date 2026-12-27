import Firmware
import Foundation
import Observation
import Receiver
import SegmentStore
import StatusUI

/// The receiver's watches, for the screens. The one file that knows both sides: `WatchReceivers`
/// on one, `WatchDisplay` and `FoundWatch` on the other.
@MainActor
@Observable
final class LiveWatches: WatchesSource {
    private(set) var watches: [WatchDisplay] = []

    @ObservationIgnored private let receivers: WatchReceivers
    @ObservationIgnored private var firmware: [WatchDisplay.ID: String] = [:]
    /// What the last look offered, by the id its row has.
    @ObservationIgnored private var offered: [FoundWatch.ID: WatchesToAdd.Candidate] = [:]

    init(_ receivers: WatchReceivers) {
        self.receivers = receivers
        refresh()
        Task { [weak self] in
            for await _ in receivers.list.stream() { self?.refresh() }
        }
        Task { [weak self] in
            for await _ in receivers.registry.active.stream() { self?.refresh() }
        }
    }

    /// Publishes only a change to what is on screen.
    private func refresh() {
        let rows = receivers.list.value
        firmware = Dictionary(
            uniqueKeysWithValues: rows.compactMap { row in
                row.firmwareRevision.map {
                    (row.id.rawValue, FirmwareVersion($0)?.label ?? $0)
                }
            })
        let now = Self.displays(of: rows, active: receivers.registry.active.value)
        if watches != now { watches = now }
    }

    // MARK: Asked by the screens

    func firmware(of id: WatchDisplay.ID) -> String? { firmware[id] }

    func record(from id: WatchDisplay.ID) {
        Task { [receivers] in
            await receivers.record(from: WatchID(rawValue: id), because: .chosen)
        }
    }

    /// Nothing typed goes back to what the watch calls itself.
    func rename(_ id: WatchDisplay.ID, to name: String) {
        receivers.rename(WatchID(rawValue: id), to: name.isEmpty ? nil : name)
    }

    func reconnect(_ id: WatchDisplay.ID) async -> Bool {
        await receivers.reconnect(WatchID(rawValue: id))
    }

    func remove(_ id: WatchDisplay.ID) {
        Task { [receivers] in await receivers.remove(WatchID(rawValue: id)) }
    }

    func look() -> AsyncStream<WatchLook> {
        let receivers = self.receivers
        let (looks, continuation) = AsyncStream.makeStream(of: WatchLook.self)
        let found = Task { [weak self] in
            await receivers.startLooking()
            for await state in receivers.adding.stream() {
                guard case .looking(let toAdd) = state else { continue }
                self?.offer(toAdd, to: continuation)
            }
        }
        let radio = Task { [weak self] in
            for await _ in receivers.radioFault.stream() {
                guard case .looking(let toAdd) = receivers.adding.value else {
                    self?.offer(WatchesToAdd(), to: continuation)
                    continue
                }
                self?.offer(toAdd, to: continuation)
            }
        }
        continuation.onTermination = { _ in
            found.cancel()
            radio.cancel()
            Task { await receivers.stopLooking() }
        }
        return looks
    }

    private func offer(_ toAdd: WatchesToAdd, to looks: AsyncStream<WatchLook>.Continuation) {
        offered = Dictionary(
            uniqueKeysWithValues: toAdd.candidates.map { ($0.id.uuidString, $0) })
        looks.yield(
            Self.look(
                toAdd, fault: receivers.radioFault.value, known: receivers.registry.watches.value))
    }

    func ask(_ watch: FoundWatch) -> AsyncStream<WatchAnswer> {
        let receivers = self.receivers
        let (answers, continuation) = AsyncStream.makeStream(of: WatchAnswer.self)
        guard let candidate = offered[watch.id] else {
            continuation.yield(.stopped(.lost))
            continuation.finish()
            return answers
        }
        let work = Task {
            // One just taken back is still being put away, and only one can be asked at a time.
            for await state in receivers.adding.stream() {
                guard case .asking = state else { break }
            }
            guard !Task.isCancelled else { return }
            // From here on `adding` is about this question: what is left of an earlier one, which
            // a second try would take for its answer, is gone once `ask` returns.
            await receivers.ask(candidate)
            for await state in receivers.adding.stream() {
                switch state {
                case .looking, .asking:
                    continue
                case .notAdding:
                    continuation.finish()
                case .added:
                    continuation.yield(.added)
                    continuation.finish()
                case .failed(_, let why):
                    continuation.yield(.stopped(Self.stop(why)))
                    continuation.finish()
                }
                return
            }
        }
        continuation.onTermination = { ending in
            guard case .cancelled = ending else { return }
            work.cancel()
            Task { await receivers.cancelAsking() }
        }
        return answers
    }

    // MARK: From one side to the other

    /// The one in use first.
    nonisolated static func displays(
        of rows: [WatchSummary], active: ActiveWatch
    ) -> [WatchDisplay] {
        let ordered = rows.filter(\.isInUse) + rows.filter { !$0.isInUse }
        let names = shortNames(ordered.map { modelName($0.name, build(for: $0.hardware)) })
        return zip(ordered, names).map { row, name in
            WatchDisplay(
                id: row.id.rawValue, name: name, shape: row.hardware.shape ?? .rectangular,
                state: state(of: row), battery: row.batteryPercent,
                // Neither is set until one watch has taken over from another: not on a first
                // launch, and not on the first one after an update.
                since: row.id == active.id && active.reason != nil
                    ? active.sinceMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } : nil,
                recordsWhenWorn: row.recordsWhenWorn)
        }
    }

    /// Facts only, and in this order. One that is taking over is not called recording before it is
    /// the one in use, even while its microphone is already on: the other one still is too.
    nonisolated static func state(of row: WatchSummary) -> WatchDisplay.State {
        if !row.isConnected { return .notConnected }
        if row.isTakingOver { return .starting }
        if row.isRecording { return .recording }
        if row.isSwitchedOff { return .switchedOff }
        if row.isCharging == true { return .charging }
        return .ready
    }

    nonisolated static func look(
        _ toAdd: WatchesToAdd, fault: ConnectFailureKind?, known: [KnownWatch]
    ) -> WatchLook {
        switch fault {
        case .bluetoothOff: return .blocked(.bluetoothOff)
        case .bluetoothUnauthorized: return .blocked(.bluetoothDenied)
        default: break
        }
        // Named against the added ones too, so two of a kind can be told apart here as well.
        let added = known.filter(\.hasAccepted)
        let builds = toAdd.candidates.map { build(for: $0.hardware) }
        let names = shortNames(
            zip(toAdd.candidates, builds).map { modelName($0.name, $1) }
                + added.map { modelName($0.name, $0.hardware.flatMap(build)) })
        return .found(
            zip(zip(toAdd.candidates, builds), names).map { found, name in
                let (candidate, build) = found
                return FoundWatch(
                    // An added watch goes by its own id, so the list knows it for one.
                    id: added.first { $0.peripheralId == candidate.id }?.id.rawValue
                        ?? candidate.id.uuidString,
                    name: name, shape: candidate.hardware.shape,
                    reach: candidate.isConnected ? .connectedToPhone : .nearby,
                    needsFirmware: candidate.needsFirmware, hardware: build)
            })
    }

    /// What a build has to be made for to run on this watch, once it has said enough to tell.
    nonisolated static func build(for hardware: WatchHardware) -> FirmwareHardware? {
        ConnectedWatchIdentity(
            hardwareRevision: hardware.revision, platformByte: hardware.platform,
            modelNumber: hardware.modelNumber
        ).hardware
    }

    nonisolated static func stop(_ why: AddingWatch.Failure) -> AddWatchStop {
        switch why {
        case .declined: return .refused(.declined)
        case .boundToAnotherPhone: return .refused(.boundElsewhere)
        case .noAnswer: return .refused(.timedOut)
        case .lost: return .lost
        }
    }

    /// Over Bluetooth every new watch is called "Pebble 4C1D", whichever one it is. With its model in
    /// place of the kind that is "Pebble Round 2 4C1D". Any other name was given to it, and stays.
    nonisolated static func modelName(_ name: String?, _ build: FirmwareHardware?) -> String? {
        guard let model = build?.displayName else { return name }
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
        else { return model }
        return name.wholeMatch(of: /Pebble ([0-9A-F]{4})/).map { "\(model) \($0.1)" } ?? name
    }

    /// The last four characters are there to tell two of a kind apart, so they are said only when
    /// there are two. A name the person gave is left as it is.
    nonisolated static func shortNames(_ names: [String?]) -> [String] {
        let full = names.map { name in
            let said = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return said.isEmpty ? StatusCopy.genericDeviceName : said
        }
        let short = full.map { name in
            name.wholeMatch(of: /(Pebble .*\S) [0-9A-F]{4}/).map { String($0.1) } ?? name
        }
        return zip(full, short).map { full, kind in
            short.filter { $0 == kind }.count > 1 ? full : kind
        }
    }
}
