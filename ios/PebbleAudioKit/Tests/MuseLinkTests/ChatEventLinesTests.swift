import Foundation
import Testing

@testable import MuseLink

@Suite struct ChatEventLinesTests {

    private func text(_ lines: [Data]) -> [String] {
        lines.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func eventsAreSplitAtNewlinesAcrossChunks() {
        var lines = ChatEventLines(limit: 64)
        #expect(text(lines.feed(Data("{\"a\":1}\n{\"b\"".utf8))) == ["{\"a\":1}\n"])
        #expect(text(lines.feed(Data(":2}\n".utf8))) == ["{\"b\":2}\n"])
        #expect(lines.rest.isEmpty)
        #expect(lines.passedOver == 0)
    }

    /// The link used to end here. Muse sends such an event every quarter of an hour on some
    /// chats, and each one cost a reconnect.
    @Test func anOversizedEventIsPassedOverAndTheNextOneIsStillRead() {
        var lines = ChatEventLines(limit: 16)
        let big = String(repeating: "x", count: 40)
        var got = lines.feed(Data("{\"a\":1}\n\(big)".utf8))
        got += lines.feed(Data("\(big)\n{\"b\":2}\n".utf8))
        #expect(text(got) == ["{\"a\":1}\n", "{\"b\":2}\n"])
        #expect(lines.passedOver == 1)
    }

    @Test func anEventExactlyOneByteOverDoesNotSwallowItsNeighbour() {
        var lines = ChatEventLines(limit: 4)
        // Five bytes with the newline: over the limit on the newline itself.
        let got = lines.feed(Data("abcd\nok\n".utf8))
        #expect(text(got) == ["ok\n"])
        #expect(lines.passedOver == 1)
    }

    @Test func anUnfinishedOversizedEventLeavesNothingBehind() {
        var lines = ChatEventLines(limit: 4)
        _ = lines.feed(Data("abcdefgh".utf8))
        #expect(lines.rest.isEmpty)
    }
}
