#if DEBUG
import AppDB
import Firmware
import Foundation
import Observation

/// Made-up watches, for previews and `-demo-data`. Launch arguments pick the moment:
///
///     -demo.watches two|away|swap|idle     more than one watch (one when left out)
///     -demo.found   none|stock|two|off     what a look turns up (one Pebble Round 2 when left out)
///     -demo.answer  wait|declined|lost     what the watch says (it allows when left out)
///     -demo.adding  choose|ask             opens the Add a Watch sheet at that step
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
        id: round2.id, name: round2.name, shape: .round, reach: .connectedToPhone)

    static let shared = DemoWatches()

    private(set) var watches: [WatchDisplay]

    init(_ watches: [WatchDisplay]? = nil) {
        self.watches =
            watches ?? Self.argument("-demo.watches").flatMap(Scenario.init)?.watches
            ?? [Self.time2]
    }

    static var opensOther: Bool { argument("-demo.page") == "other" }
    static var opensAdding: Bool { argument("-demo.adding") != nil }
    static var askedAtOnce: FoundWatch? { argument("-demo.adding") == "ask" ? foundRound2 : nil }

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
            watches.insert(now, at: 0)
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
        case "stock": answer = .found([Self.found(Self.time2)], needsFirmware: true)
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
                            state: .ready, battery: 64))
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
