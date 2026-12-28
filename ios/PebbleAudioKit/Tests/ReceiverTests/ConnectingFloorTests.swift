import Testing

@testable import Receiver

@Suite
struct ConnectingFloorTests {
    /// Time that passes when it is told to, and what the link was asked.
    private final class Hours {
        var nowMs: Int64 = 0
        var askedAtMs: [Int64] = []
        var outcome = ConnectingFloor.Outcome.askedAgain
        private var due: [(atMs: Int64, work: () -> Void)] = []
        private(set) lazy var floor = ConnectingFloor(
            after: { [unowned self] ms, work in due.append((nowMs + ms, work)) },
            askAgain: { [unowned self] _ in
                if outcome == .askedAgain { askedAtMs.append(nowMs) }
                return outcome
            })

        func pass(minutes: Int64) {
            let end = nowMs + minutes * 60_000
            while let next = due.indices.min(by: { due[$0].atMs < due[$1].atMs }), due[next].atMs <= end {
                let (at, work) = due.remove(at: next)
                nowMs = at
                work()
            }
            nowMs = end
        }

        var askedAtSeconds: [Int64] { askedAtMs.map { $0 / 1_000 } }
    }

    @Test("the watch in use is asked for every half minute, for as long as it takes")
    func inUse() {
        let hours = Hours()
        hours.floor.start()
        hours.pass(minutes: 60)
        #expect(hours.askedAtSeconds == Array(stride(from: 30, through: 3_600, by: 30)))
    }

    @Test("one that is not in use is asked for less and less, but never not at all")
    func notInUse() {
        let hours = Hours()
        hours.floor.setIdle(true)
        hours.floor.start()
        hours.pass(minutes: 60)
        #expect(hours.askedAtSeconds == [30, 90, 210, 450, 930, 1_530, 2_130, 2_730, 3_330])
        hours.askedAtMs = []
        hours.pass(minutes: 24 * 60)
        #expect(hours.askedAtMs.count == 24 * 6)
    }

    @Test("a step further begins again at half a minute")
    func progress() {
        let hours = Hours()
        hours.floor.setIdle(true)
        hours.floor.start()
        hours.pass(minutes: 60)
        hours.askedAtMs = []
        hours.floor.start()
        hours.pass(minutes: 2)
        #expect(hours.askedAtSeconds == [3_630, 3_690])
    }

    @Test("one that comes to be used is asked for at once, and then every half minute")
    func comesIntoUse() {
        let hours = Hours()
        hours.floor.setIdle(true)
        hours.floor.start()
        hours.pass(minutes: 60)
        hours.askedAtMs = []
        hours.floor.setIdle(false)
        hours.floor.setIdle(false)
        hours.pass(minutes: 2)
        #expect(hours.askedAtSeconds == [3_600, 3_630, 3_660, 3_690, 3_720])
    }

    @Test("nothing is asked once it is connected, whoever comes to be used")
    func over() {
        let hours = Hours()
        hours.floor.setIdle(true)
        hours.floor.start()
        hours.pass(minutes: 5)
        hours.outcome = .over
        hours.pass(minutes: 10)
        hours.outcome = .askedAgain
        hours.askedAtMs = []
        hours.floor.setIdle(false)
        hours.pass(minutes: 60)
        #expect(hours.askedAtMs.isEmpty)
    }

    @Test("waiting for Bluetooth to be on does not count")
    func radioIsOff() {
        let hours = Hours()
        hours.floor.setIdle(true)
        hours.floor.start()
        hours.outcome = .notYet
        hours.pass(minutes: 10)
        hours.outcome = .askedAgain
        hours.pass(minutes: 1)
        #expect(hours.askedAtSeconds == [630])
    }
}
