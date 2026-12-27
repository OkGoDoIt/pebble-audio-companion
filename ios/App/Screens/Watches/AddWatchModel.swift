import Firmware
import Foundation
import Observation

/// Adding a watch: choose one, give it the audio firmware if it needs that, allow it on the watch,
/// done. The watch already in use is not part of this and goes on recording throughout.
@MainActor
@Observable
final class AddWatchModel {
    enum Step: Equatable {
        case choosing
        /// The audio firmware is going onto it.
        case installing(FoundWatch)
        case asking(FoundWatch)
        case stopped(FoundWatch, AddWatchStop)
        case added(FoundWatch)
    }

    /// Where a watch that needed the audio firmware is, on the one screen that shows all of it.
    enum SetupStep: Int, Comparable {
        case send = 1, install, allow, ready
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// How long a look goes on before an empty list says there is nothing to add. It keeps looking
    /// after that.
    static let settles: Duration = .seconds(6)

    private(set) var step: Step = .choosing
    private(set) var found: [FoundWatch] = []
    private(set) var blocked: OnboardingFailure?
    private(set) var lookedAWhile = false
    /// Putting the firmware on the chosen watch. Nil for one that has it already.
    private(set) var install: FirmwareInstallModel?

    @ObservationIgnored private let source: any WatchesSource
    @ObservationIgnored private let settles: Duration
    @ObservationIgnored private let makeInstall: MakeInstall
    @ObservationIgnored private var question: Task<Void, Never>?
    /// Set for a watch that said it has the firmware and was then refused for lacking it. What it
    /// says counts again once it has restarted.
    @ObservationIgnored private var restart: Restart?
    private enum Restart { case needed, seen }

    typealias MakeInstall =
        @MainActor (@escaping @MainActor () -> ConnectedWatchIdentity) -> FirmwareInstallModel

    init(
        source: any WatchesSource, settles: Duration = AddWatchModel.settles,
        makeInstall: @escaping MakeInstall = {
            FirmwareInstallModel(firmware: FirmwareUpdateModel(watch: $0))
        }
    ) {
        self.source = source
        self.settles = settles
        self.makeInstall = makeInstall
    }

    /// The list: only watches that can be added.
    var rows: [FoundWatch] { FoundWatch.addable(found, added: source.watches) }

    /// Said after a while, and only while the list is empty. Not an error, and not the end: the look
    /// goes on, and a watch that turns up takes this away again.
    var nothingToAdd: Bool { rows.isEmpty && lookedAWhile && blocked == nil }

    /// Whether to be looking: for the list, and while the firmware goes on, because a watch that
    /// comes back with it turns up the same way a new one does.
    var isLooking: Bool {
        switch step {
        case .choosing, .installing: return true
        case .asking, .stopped, .added: return false
        }
    }

    /// Nil for a watch that had the firmware all along, and where the steps are not on screen.
    var setup: (watch: FoundWatch, step: SetupStep, install: FirmwareInstallModel)? {
        guard let install else { return nil }
        switch step {
        case .installing(let watch): return (watch, install.hasSent ? .install : .send, install)
        case .asking(let watch): return (watch, .allow, install)
        case .added(let watch): return (watch, .ready, install)
        case .choosing, .stopped: return nil
        }
    }

    /// The watch recording meanwhile, for the line that says so.
    var recording: WatchDisplay? { source.watches.first { $0.state == .recording } }

    /// Whichever of them is put on records, without being chosen.
    var followsTheWrist: Bool {
        let others = source.watches.dropFirst()
        return !others.isEmpty && others.allSatisfy(\.recordsWhenWorn)
    }

    /// The sheet's `.task`, for as long as `isLooking`.
    func look() async {
        let patience = Task { [settles] in
            try? await Task.sleep(for: settles)
            guard !Task.isCancelled else { return }
            self.lookedAWhile = true
        }
        defer { patience.cancel() }
        for await look in source.look() {
            switch look {
            case .found(let watches):
                if blocked != nil { blocked = nil }
                if found != watches { found = watches }
                follow(watches)
            case .blocked(let failure):
                if blocked != failure { blocked = failure }
                if !found.isEmpty { found = [] }
            }
        }
    }

    /// The watch being set up, as it is now. The moment it has the firmware it is asked: the person
    /// chose it already, and it is the watch they are looking at.
    private func follow(_ watches: [FoundWatch]) {
        guard case .installing(let watch) = step,
            let now = watches.first(where: { $0.id == watch.id }), now != watch
        else { return }
        let isConnected = now.reach == .connectedToPhone
        if now.needsFirmware {
            restart = nil
        } else if restart == .needed, install?.hasSent == true, !isConnected {
            restart = .seen
        }
        if !now.needsFirmware, restart == nil || (restart == .seen && isConnected) {
            // Still open when the file was being sent a second time.
            install?.showMenu = false
            ask(now)
        } else {
            step = .installing(now)
        }
        // Its own word on which watch it is comes before what its owner answered.
        install?.firmware.reevaluate()
    }

    /// The watch all this is about, once one was chosen.
    private var chosen: FoundWatch? {
        switch step {
        case .choosing: return nil
        case .installing(let watch), .asking(let watch), .stopped(let watch, _), .added(let watch):
            return watch
        }
    }

    func choose(_ watch: FoundWatch) {
        if watch.needsFirmware { setUp(watch) } else { ask(watch) }
    }

    private func setUp(_ watch: FoundWatch, refused: Bool = false) {
        question?.cancel()
        restart = refused ? .needed : nil
        step = .installing(watch)
        // Read again whenever the offer is worked out: the watch may say which one it is only later.
        install = makeInstall { [weak self] in
            ConnectedWatchIdentity(hardwareRevision: self?.chosen?.hardware?.hwrev)
        }
    }

    private func ask(_ watch: FoundWatch) {
        question?.cancel()
        step = .asking(watch)
        question = Task {
            for await answer in source.ask(watch) {
                guard !Task.isCancelled else { return }
                switch answer {
                case .added: step = .added(watch)
                case .stopped(let why): step = .stopped(watch, why)
                }
            }
        }
    }

    /// Asks the same watch again.
    func tryAgain() {
        guard case .stopped(let watch, let why) = step else { return }
        if why == .refused(.cantSendAudio) { setUp(watch, refused: true) } else { ask(watch) }
    }

    /// The sheet is gone: takes back a question still on the watch.
    func close() {
        question?.cancel()
        question = nil
    }
}
