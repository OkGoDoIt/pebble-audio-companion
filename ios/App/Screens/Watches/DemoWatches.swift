#if DEBUG
import AppDB
import Firmware
import Foundation
import Observation

/// Made-up watches, for previews and `-demo-data`. Launch arguments pick the moment:
///
///     -demo.watches two|away|swap|idle     more than one watch (one when left out)
///     -demo.found   none|two|off           what a look turns up (one Pebble Round 2 when left out)
///                   stock|another          ... or one that needs the audio firmware: a Round 2, or
///                                          a second Time 2
///                   unnamed|apart          ... one that does not say which it is, or is not
///                                          connected to the phone and so cannot be added
///     -demo.flashed 5                      ... which it has after this many seconds
///     -demo.answer  wait|declined|lost     what the watch says (it allows when left out)
///     -demo.adding  choose|ask|setup       opens the Add a Watch sheet at that step
///
/// With `setup`, `-firmwareInstall.menu` starts under the iOS menu, and `-firmwareInstall.sent` where
/// the file has gone to the Pebble app.
@MainActor
@Observable
final class DemoWatches: WatchesSource {
    enum Scenario: String, CaseIterable {
        case two, switching, away, swap, idle

        var watches: [WatchDisplay] {
            switch self {
            case .two: return [DemoWatches.time2, DemoWatches.round2]
            case .switching:
                var other = DemoWatches.round2
                other.state = .starting
                return [DemoWatches.time2, other]
            case .away:
                var other = DemoWatches.round2
                other.state = .notConnected
                return [DemoWatches.time2, other]
            case .swap:
                var now = DemoWatches.round2
                now.state = .recording
                now.since = DemoWatches.today(hour: 14, minute: 14)
                var other = DemoWatches.time2
                other.state = .charging
                other.battery = 41
                return [now, other]
            case .idle:
                var other = DemoWatches.time2
                other.state = .notConnected
                return [DemoWatches.round2, other]
            }
        }
    }

    nonisolated static let time2 = WatchDisplay(
        id: "demo-time-2", name: "Pebble Time 2", shape: .rectangular, state: .recording,
        battery: 78)
    nonisolated static let round2 = WatchDisplay(
        id: "demo-round-2", name: "Pebble Round 2", shape: .round, state: .ready, battery: 64)
    nonisolated static let foundRound2 = FoundWatch(
        id: round2.id, name: round2.name, shape: .round, reach: .connectedToPhone,
        hardware: .getafixDVT2)

    /// The same watch before it has the audio firmware.
    private static var stock: FoundWatch? {
        var watch = foundRound2
        watch.needsFirmware = true
        switch argument("-demo.found") {
        case "stock": break
        case "apart": watch.reach = .nearby
        case "another":
            watch = FoundWatch(
                id: "demo-9A07", name: "Pebble Time 2 9A07", shape: .rectangular,
                reach: .connectedToPhone, needsFirmware: true, hardware: .obelixPVT)
        case "unnamed":
            watch.name = "Pebble 4C1D"
            watch.shape = nil
            watch.hardware = nil
        default: return nil
        }
        return watch
    }

    static let shared = DemoWatches()

    private(set) var watches: [WatchDisplay]

    init(_ watches: [WatchDisplay]? = nil) {
        self.watches = Self.followingTheWrist(
            watches ?? Self.argument("-demo.watches").flatMap(Scenario.init)?.watches
                ?? [Self.time2])
    }

    /// As they are given, for a test of the screens' models.
    func show(_ watches: [WatchDisplay]) { self.watches = watches }

    /// Both can say whether they are worn, so any but the one in use records once it is.
    private static func followingTheWrist(_ watches: [WatchDisplay]) -> [WatchDisplay] {
        watches.enumerated().map { index, watch in
            var watch = watch
            watch.recordsWhenWorn = index > 0
            return watch
        }
    }

    static var opensOther: Bool { argument("-demo.page") == "other" }
    static var opensAdding: Bool { argument("-demo.adding") != nil }
    static var chosenAtOnce: FoundWatch? {
        switch argument("-demo.adding") {
        case "ask": return foundRound2
        case "setup": return stock
        default: return nil
        }
    }

    /// The first one runs what the rest of the demo says the watch runs.
    func firmware(of id: WatchDisplay.ID) -> String? {
        guard id == Self.time2.id, let build = SettingsDataSources.current.watch.firmwareRevision
        else { return "v4.48.0-1595" }
        return FirmwareVersion(build)?.label ?? build
    }

    func record(from id: WatchDisplay.ID) {
        guard let next = watches.firstIndex(where: { $0.id == id }) else { return }
        watches[next].state = .starting
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard let taker = watches.firstIndex(where: { $0.id == id }) else { return }
            var now = watches.remove(at: taker)
            now.state = .recording
            now.since = Date()
            for index in watches.indices where watches[index].state == .recording {
                watches[index].state = .ready
                watches[index].since = nil
            }
            watches = Self.followingTheWrist([now] + watches)
        }
    }

    func rename(_ id: WatchDisplay.ID, to name: String) {
        guard let index = watches.firstIndex(where: { $0.id == id }) else { return }
        watches[index].name =
            name.isEmpty ? (id == Self.time2.id ? Self.time2.name : Self.round2.name) : name
    }

    func reconnect(_ id: WatchDisplay.ID) async -> Bool {
        try? await Task.sleep(for: .seconds(1))
        return watches.first { $0.id == id }?.state != .notConnected
    }

    func remove(_ id: WatchDisplay.ID) { watches.removeAll { $0.id == id } }

    func look() -> AsyncStream<WatchLook> {
        let answer: WatchLook
        switch Self.argument("-demo.found") {
        case "none": answer = .found([Self.found(Self.time2)])
        case "stock", "another", "unnamed", "apart":
            answer = .found([Self.found(Self.time2)] + [Self.stock].compactMap { $0 })
        case "two":
            answer = .found([
                FoundWatch(
                    id: "demo-4c1d", name: "Pebble Round 2 4C1D", shape: .round,
                    reach: .connectedToPhone),
                FoundWatch(
                    id: "demo-9a07", name: "Pebble Round 2 9A07", shape: .round, reach: .nearby),
            ])
        case "off": answer = .blocked(.bluetoothOff)
        // The watch already in use is always around too. The list leaves it out.
        default: answer = .found([Self.found(Self.time2), Self.foundRound2])
        }
        return AsyncStream { continuation in
            let work = Task {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                continuation.yield(answer)
                guard let flashed = Self.argument("-demo.flashed").flatMap(Double.init) else { return }
                try? await Task.sleep(for: .seconds(flashed))
                guard !Task.isCancelled else { return }
                var back = Self.stock ?? Self.foundRound2
                if back.hardware == nil { back = Self.foundRound2 }
                back.reach = .connectedToPhone
                back.needsFirmware = false
                continuation.yield(.found([Self.found(Self.time2), back]))
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    func ask(_ watch: FoundWatch) -> AsyncStream<WatchAnswer> {
        let says = Self.argument("-demo.answer")
        return AsyncStream { continuation in
            let work = Task {
                try? await Task.sleep(for: says == "wait" ? .seconds(3600) : .seconds(3))
                guard !Task.isCancelled else { return }
                switch says {
                case "declined": continuation.yield(.stopped(.refused(.declined)))
                case "lost": continuation.yield(.stopped(.lost))
                default:
                    watches.append(
                        WatchDisplay(
                            id: watch.id, name: watch.name, shape: watch.shape ?? .rectangular,
                            state: .ready, battery: 64, recordsWhenWorn: true))
                    continuation.yield(.added)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    nonisolated private static func found(_ watch: WatchDisplay) -> FoundWatch {
        FoundWatch(
            id: watch.id, name: watch.name, shape: watch.shape, reach: .connectedToPhone)
    }

    private static func argument(_ name: String) -> String? {
        let all = ProcessInfo.processInfo.arguments
        guard let index = all.firstIndex(of: name), index + 1 < all.count else { return nil }
        return all[index + 1]
    }

    /// A time in the app's current day, which starts at 5 AM.
    nonisolated private static func today(hour: Int, minute: Int) -> Date? {
        let zone = TimeZone.current.identifier
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let key = LogicalDay.dateKey(forMs: nowMs, timeZoneID: zone)
        guard let bounds = LogicalDay.bounds(ofDateKey: key, timeZoneID: zone) else { return nil }
        let start = Date(timeIntervalSince1970: Double(bounds.startMs) / 1000)
        return Calendar.current.date(
            bySettingHour: hour, minute: minute, second: 0, of: start)
    }
}
#endif
