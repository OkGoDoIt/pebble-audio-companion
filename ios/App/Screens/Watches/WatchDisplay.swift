import AppDB
import Firmware
import Foundation
import Receiver

// What the screens know about a watch, as plain values. Nothing here touches Bluetooth, the store,
// or the runtime: an adapter fills these in, and previews, tests, and `-demo-data` make them up.

/// One watch that has been added to this phone.
struct WatchDisplay: Identifiable, Equatable, Sendable {
    enum State: CaseIterable, Sendable {
        case recording
        /// Connected and not recording. Also the word when the app does not know whether the
        /// watch is worn: it never guesses.
        case ready
        /// Chosen in the app, and its first audio is not here yet. The other one records until then.
        case starting
        /// Background audio is off on the watch, so it cannot record until that is turned on.
        case switchedOff
        case charging
        case notConnected

        var word: String {
            switch self {
            case .recording: return Copy.Watches.recording
            case .ready: return Copy.Watches.ready
            case .starting: return Copy.Watches.starting
            case .switchedOff: return Copy.Watches.switchedOff
            case .charging: return Copy.Watches.charging
            case .notConnected: return Copy.Watches.notConnected
            }
        }
    }

    let id: String
    /// Ready to show: from the model, or what the person called it, and with the last four
    /// characters when two watches of one model would otherwise share a name.
    var name: String
    var shape: WatchShape
    var state: State
    /// Nil until the watch has reported one.
    var battery: Int?
    /// When this watch took over the recording from another one. Nil when it did not.
    var since: Date?
    /// It is not the one in use, and putting it on is enough to make it that. False while either of
    /// the two has firmware that cannot say whether it is worn.
    var recordsWhenWorn = false

    /// The name for drawing. A model's number, and a watch's own four characters, stay on the line of
    /// the word before them, so "Pebble Time 2" never leaves its 2 behind.
    var title: String { Self.keepingNumberAttached(name) }

    static func keepingNumberAttached(_ name: String) -> String {
        name.replacing(/\ (?=(?:\d|[0-9A-F]{4})\b)/, with: "\u{00A0}")
    }

    /// The battery, when it is a fact about now. A watch with no link has only an old number.
    var currentBattery: Int? { state == .notConnected ? nil : battery }

    /// "Ready", "64%": what a line says after the name. The longer states say only themselves, so the
    /// line stays one line: a row that grew while a watch takes over would move everything under it.
    var facts: [String] {
        switch state {
        case .starting, .switchedOff: return [state.word]
        case .recording, .ready, .charging, .notConnected:
            return [state.word] + (currentBattery.map { [Copy.Watches.battery($0)] } ?? [])
        }
    }

    /// What Today says under the watch in use. The card's heading already says it is recording.
    func todayFacts(now: Date, zone: TimeZone = .current) -> [String] {
        [
            sinceToday(now: now, zone: zone).map { Copy.Watches.since(TimeFmt.time($0)) },
            currentBattery.map(Copy.Watches.battery),
        ].compactMap { $0 }
    }

    /// `since`, while it is still today. The app's day turns over at 5 AM.
    func sinceToday(now: Date, zone: TimeZone = .current) -> Date? {
        guard let since else { return nil }
        func day(_ date: Date) -> String {
            LogicalDay.dateKey(
                forMs: Int64(date.timeIntervalSince1970 * 1000), timeZoneID: zone.identifier)
        }
        return day(since) == day(now) ? since : nil
    }

    /// The whole row in one breath: "Pebble Time 2, recording, battery 78 percent".
    var spoken: String { spoken(state.word.lowercased()) }

    func spoken(_ state: String, and more: [String] = []) -> String {
        ([name, state] + more + (currentBattery.map { [Copy.Watches.spokenBattery($0)] } ?? []))
            .joined(separator: ", ")
    }
}

/// The watches when there is more than one: the one in use, and the rest.
///
/// Nil for one watch or none, which is what keeps every screen as it was until a second is added.
struct WatchesInUse: Equatable, Sendable {
    /// The watch in use: the first in the list. It is the one recording, and when none is, the one
    /// that did last.
    let lead: WatchDisplay
    let others: [WatchDisplay]

    init?(_ watches: [WatchDisplay]) {
        guard watches.count > 1 else { return nil }
        lead = watches[0]
        others = Array(watches.dropFirst())
    }
}

// MARK: - Adding

/// A watch a look turned up.
struct FoundWatch: Identifiable, Equatable, Sendable {
    enum Reach: Equatable, Sendable { case connectedToPhone, nearby }

    /// The same identity an added watch has (`WatchDisplay.id`).
    let id: String
    var name: String
    /// Nil when it has not said. It is drawn as the watch symbol the app uses everywhere then.
    var shape: WatchShape?
    /// Nil when that is not known: the row is the name alone.
    var reach: Reach?
    /// It does not have the audio firmware, so adding it starts with that.
    var needsFirmware = false
    /// What a build has to be made for to run on it. Nil when it has not said which watch it is.
    var hardware: FirmwareHardware?

    /// The Pebble app does the installing, and only on a watch that is connected to this phone. Any
    /// other one without the firmware may just as well be somebody else's.
    var canBeAdded: Bool { !needsFirmware || reach != .nearby }

    var title: String { WatchDisplay.keepingNumberAttached(name) }

    /// Under its name: what it needs, or where it is.
    var line: String? {
        if needsFirmware { return Copy.Watches.needsFirmware }
        switch reach {
        case .connectedToPhone: return Copy.Watches.connectedToPhone
        case .nearby: return Copy.Watches.nearby
        case nil: return nil
        }
    }

    /// "Pebble Round 2, connected to this iPhone".
    var spoken: String { [name, line].compactMap { $0 }.joined(separator: ", ") }

    /// The rows of the Add a Watch list: only watches that can be added.
    ///
    /// One that is already added is never a row, whatever it is doing. One that was removed is no
    /// longer in `added`, so it can be a row again.
    static func addable(_ found: [FoundWatch], added: [WatchDisplay]) -> [FoundWatch] {
        let known = Set(added.map(\.id))
        return found.filter { $0.canBeAdded && !known.contains($0.id) }
    }
}

/// Why adding a watch stopped before it was added.
enum AddWatchStop: Equatable, Sendable {
    /// The link went while the watch was being asked.
    case lost
    /// Everything onboarding already has words for.
    case refused(OnboardingFailure)

    func headline() -> String {
        switch self {
        case .lost: return Copy.Watches.lost
        case .refused(let failure): return failure.headline
        }
    }

    func line(for watch: FoundWatch) -> String {
        switch self {
        case .lost: return Copy.Watches.lostLine(watch.title)
        case .refused(.declined): return Copy.Watches.notAdded(watch.title)
        case .refused(let failure): return failure.line
        }
    }

    var actionTitle: String {
        switch self {
        case .lost: return Copy.Common.tryAgain
        case .refused(.cantSendAudio): return Copy.FirmwareInstall.install
        case .refused(let failure): return failure.actionTitle
        }
    }

    var dotStyle: OnboardingFailure.DotStyle {
        switch self {
        case .lost: return .neutral
        case .refused(let failure): return failure.dotStyle
        }
    }
}
