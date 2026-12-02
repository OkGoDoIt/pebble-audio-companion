import Foundation
import os

/// A time limit on one Core Spotlight call.
///
/// Core Spotlight's async calls wrap a completion handler, and after the phone restarted on
/// 2026-11-27 and 11-28 that handler did not come back for half an hour: the pipeline sat in
/// `donate`, then twice in `recap`, until the watchdog gave up on each pass ten minutes in. Both
/// stages wait on `indexSearchableItems` / `deleteSearchableItems`.
///
/// This returns on whichever comes first, the answer or the limit, and waits for neither of the
/// others. (A task group would wait for every child, which is how the 11-27 restart itself was
/// held up; see `BoundedTaskWait`.) A call that answers after the limit is simply ignored; the
/// donation it belonged to has already been marked for the next pass. Cancelling the caller also
/// returns at once, so a pass the watchdog stops no longer lingers beside its replacement.
public enum SpotlightCallBound {
    /// Normally a batch takes well under a second.
    public static let defaultSeconds: Double = 60

    public struct TimedOut: Error, Equatable, CustomStringConvertible {
        public let operation: String
        public let seconds: Double
        public var description: String {
            "Core Spotlight did not answer \(operation) within \(Int(seconds)) s"
        }
    }

    private struct State<Value: Sendable>: Sendable {
        var continuation: CheckedContinuation<Value, Error>?
        var early: Result<Value, Error>?
        var done = false
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
    }

    public static func run<Value: Sendable>(
        _ operation: String,
        seconds: Double = defaultSeconds,
        _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let state = OSAllocatedUnfairLock(initialState: State<Value>())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                let ready: Result<Value, Error>? = state.withLock {
                    if let early = $0.early { return early }
                    $0.continuation = continuation
                    return nil
                }
                if let ready {
                    continuation.resume(with: ready)
                    return
                }
                let work = Task {
                    do { finish(state, .success(try await body())) } catch {
                        finish(state, .failure(error))
                    }
                }
                let timer = Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    finish(state, .failure(TimedOut(operation: operation, seconds: seconds)))
                }
                let finishedAlready = state.withLock { s -> Bool in
                    s.work = work
                    s.timer = timer
                    return s.done
                }
                if finishedAlready { timer.cancel() }
            }
        } onCancel: {
            finish(state, .failure(CancellationError()))
        }
    }

    private static func finish<Value: Sendable>(
        _ state: OSAllocatedUnfairLock<State<Value>>, _ result: Result<Value, Error>
    ) {
        let (continuation, timer) = state.withLock { s -> (CheckedContinuation<Value, Error>?, Task<Void, Never>?) in
            guard !s.done else { return (nil, nil) }
            s.done = true
            guard let continuation = s.continuation else {
                // Cancelled before the continuation existed: hand the result to it on arrival.
                s.early = result
                return (nil, s.timer)
            }
            s.continuation = nil
            return (continuation, s.timer)
        }
        timer?.cancel()
        continuation?.resume(with: result)
    }
}
