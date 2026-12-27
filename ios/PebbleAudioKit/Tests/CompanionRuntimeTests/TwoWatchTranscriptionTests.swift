import AppDB
import Foundation
import SegmentStore
import Testing
import Transcription

@testable import CompanionRuntime

// A second copy of the same minutes is kept, and not paid for: it is transcribed only once
// something stops covering it.

@Suite("Transcribing what two watches recorded")
struct TwoWatchTranscriptionTests {
    private func at(_ minutes: Double) -> Int64 { TwoWatchLibrary.at(minutes) }

    @Test("a recording the watch in use covers entirely is not transcribed, and stays on disk")
    func coveredIsNotTranscribed() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(TwoWatch.recording("a", watch: nil, from: at(0), to: at(10)))
        try await library.add(TwoWatch.recording("b", watch: "w2", from: at(2), to: at(8)))
        // Partly covered: its last minutes are the only record of them.
        try await library.add(TwoWatch.recording("c", watch: "w2", from: at(8.5), to: at(15)))
        try await library.enqueuePass()
        #expect(try library.queued() == ["a", "c"])
        #expect(await library.onDisk() == ["a", "b", "c"])
        #expect(try await library.hasSound("b", at: at(5)))
    }

    @Test("a copy waiting its turn stops waiting when the watch in use turns out to have the minutes")
    func aWaitingCopyIsTakenOff() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(TwoWatch.recording("b", watch: "w2", from: at(2), to: at(8)))
        try await library.enqueuePass()
        #expect(try library.queued() == ["b"])
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(10), arrivedAtMs: at(300)))
        try await library.enqueuePass()
        #expect(try library.queued() == ["a"])
    }

    @Test("it is transcribed as soon as nothing covers it any more")
    func uncovered() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(10)),
            saying: [("Dana calls the dentist", at(1))])
        try await library.add(TwoWatch.recording("b", watch: "w2", from: at(2), to: at(8)))
        try await library.fixture.transcription.enqueueClosedSegmentsIfDue()
        #expect(try library.queued() == [])
        #expect(await library.fixture.cascade.deleteSegment("a", reason: .expired))
        // The very next pass, not the next quarter hour's.
        try await library.fixture.transcription.enqueueClosedSegmentsIfDue()
        #expect(try library.queued() == ["b"])
    }

    @Test("a recording that just closed is weighed against the whole library, not only its like")
    func newlyClosed() async throws {
        let library = try await TwoWatchLibrary()
        try await library.add(
            TwoWatch.recording("a", watch: nil, from: at(0), to: at(10)),
            saying: [("Dana calls the dentist", at(1))])
        try await library.fixture.transcription.enqueueClosedSegmentsIfDue()
        try await library.add(TwoWatch.recording("b", watch: "w2", from: at(2), to: at(8)))
        // What the store says when a recording closes.
        try await library.store.updateTranscriptionState("b", .complete)
        try await library.store.updateTranscriptionState("b", .pending)
        try await library.fixture.transcription.enqueueClosedSegmentsIfDue()
        #expect(try library.queued() == [])
    }
}
