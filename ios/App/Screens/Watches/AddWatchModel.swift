import Foundation
import Observation

/// Adding a watch: choose one, allow it on the watch, done. The watch already in use is not part
/// of this and goes on recording throughout.
@MainActor
@Observable
final class AddWatchModel {
    enum Step: Equatable {
        case choosing
        case asking(FoundWatch)
        case stopped(FoundWatch, AddWatchStop)
        case added(FoundWatch)
    }

    /// How long a look goes on before an empty list says there is nothing to add. It keeps looking
    /// after that.
    static let settles: Duration = .seconds(6)

    private(set) var step: Step = .choosing
    private(set) var found: [FoundWatch] = []
    private(set) var blocked: OnboardingFailure?
    private(set) var needsFirmware = false
    private(set) var lookedAWhile = false

    @ObservationIgnored private let source: any WatchesSource
    @ObservationIgnored private let settles: Duration
    @ObservationIgnored private var question: Task<Void, Never>?

    init(source: any WatchesSource, settles: Duration = AddWatchModel.settles) {
        self.source = source
        self.settles = settles
    }

    /// The list: only watches that can be added.
    var rows: [FoundWatch] { FoundWatch.addable(found, added: source.watches) }

    /// Said once a watch without the firmware was seen, or after a while, and only while the list is
    /// empty. Not an error, and not the end: the look goes on, and a watch that turns up takes this
    /// away again.
    var nothingToAdd: Bool { rows.isEmpty && (needsFirmware || lookedAWhile) && blocked == nil }

    /// The watch recording meanwhile, for the line that says so.
    var recording: WatchDisplay? { source.watches.first { $0.state == .recording } }

    /// The list's `.task`: looks for as long as the list is on screen.
    func look() async {
        let patience = Task { [settles] in
            try? await Task.sleep(for: settles)
            guard !Task.isCancelled else { return }
            self.lookedAWhile = true
        }
        defer { patience.cancel() }
        for await look in source.look() {
            switch look {
            case .found(let watches, let needsFirmware):
                if blocked != nil { blocked = nil }
                if found != watches { found = watches }
                if self.needsFirmware != needsFirmware { self.needsFirmware = needsFirmware }
            case .blocked(let failure):
                if blocked != failure { blocked = failure }
                if !found.isEmpty { found = [] }
            }
        }
    }

    func choose(_ watch: FoundWatch) {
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
        guard case .stopped(let watch, _) = step else { return }
        choose(watch)
    }

    /// The sheet is gone: takes back a question still on the watch.
    func close() {
        question?.cancel()
        question = nil
    }
}
