import Foundation

// Concurrency and time primitives backing the receiver session port.
//
// The KMP session runs on kotlinx-coroutines with StateFlow/Channel/CompletableDeferred and an
// injected `nowMs` so its tests execute on virtual time. These are the minimal Swift equivalents:
// - `ReceiverClock` bundles now + sleep so tests substitute a deterministic manual clock.
// - `StateSubject` is a StateFlow: current value + conflated update streams, equality-skipping.
// - `OneShot` is a CompletableDeferred: complete-once, awaitable, cancellation-aware.
// - `ByteChannel` is a Channel<ByteArray>.receiveAsFlow(): buffered, each element to one receiver.

/// Where the receiver stack narrates itself.
///
/// The link and the session are the two places in this app whose state a person cannot infer from
/// the screen, and until now neither reached the on-phone Detailed Logs — the link wrote to NSLog
/// (invisible without a cable) and the session wrote nothing at all. A user staring at "waiting
/// for the watch" therefore had no way to find out what the link had been doing, which is why the
/// Detailed Logs screen read "Nothing logged yet" during the exact failure it exists for.
///
/// Counters and state transitions only. Never audio, never transcript text (product rule B20).
public struct ReceiverLog: Sendable {
    public let write: @Sendable (String) -> Void

    public init(write: @escaping @Sendable (String) -> Void = { _ in }) {
        self.write = write
    }

    public static let silent = ReceiverLog()

    public func callAsFunction(_ message: @autoclosure () -> String) {
        write(message())
    }
}

/// Injected time source. Production uses `SystemClock`; tests use a manual/virtual clock so no
/// test ever waits on real time.
public protocol ReceiverClock: Sendable {
    /// Monotonic-enough wall time in milliseconds (only differences and injected values matter).
    var nowMs: Int64 { get }

    /// Suspends for `ms` on this clock's timeline. Throws `CancellationError` when cancelled.
    func sleep(ms: Int64) async throws
}

/// Real-time clock for production use.
public struct SystemClock: ReceiverClock {
    public init() {}

    public var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    public func sleep(ms: Int64) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
    }
}

/// StateFlow port: thread-safe current value plus conflated change streams. Setting an equal
/// value does not emit (StateFlow's equality conflation); each subscriber's stream starts with
/// the value current at subscription time.
public final class StateSubject<Value: Equatable & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Value
    private var subscribers: [UUID: AsyncStream<Value>.Continuation] = [:]
    private var observers: [UUID: @Sendable (Value) -> Void] = [:]

    public init(_ initial: Value) {
        current = initial
    }

    public var value: Value {
        get { lock.withLock { current } }
        set {
            lock.lock()
            guard newValue != current else {
                lock.unlock()
                return
            }
            current = newValue
            for observer in observers.values { observer(newValue) }
            let continuations = Array(subscribers.values)
            lock.unlock()
            for continuation in continuations {
                continuation.yield(newValue)
            }
        }
    }

    /// A conflated stream of values beginning with the current one. Slow consumers only ever see
    /// the newest value (matching StateFlow), which is exactly what `collectLatest` loops need.
    public func stream() -> AsyncStream<Value> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            subscribers[id] = continuation
            let snapshot = current
            lock.unlock()
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.subscribers.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    /// Calls `body` with the current value now, and with every change before the change is visible
    /// to anyone else, until the observation is cancelled or let go.
    ///
    /// For values that have to follow this one without a moment in between; anything that can wait
    /// takes a `stream()`. `body` runs under this subject's lock: it may set other subjects, but
    /// must not touch this one. Once `cancel()` has returned, `body` is not running and never will.
    func observe(_ body: @escaping @Sendable (Value) -> Void) -> Observation {
        let id = UUID()
        lock.withLock {
            observers[id] = body
            body(current)
        }
        return Observation { [weak self] in
            guard let self else { return }
            lock.withLock { observers[id] = nil }
        }
    }
}

/// Ends an observation when cancelled, or when nothing holds it any more.
final class Observation: Sendable {
    private let end: @Sendable () -> Void

    init(end: @escaping @Sendable () -> Void) { self.end = end }

    func cancel() { end() }

    deinit { end() }
}

/// A value behind a lock, for what the session's synchronous closures share with their owner.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&stored) }
    }
}

/// CompletableDeferred port: completes at most once; `value()` returns nil when the awaiting
/// task is cancelled before completion (the caller treats that like a timeout).
public final class OneShot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Value?
    private var done = false
    private var waiters: [UUID: CheckedContinuation<Value?, Never>] = [:]
    private var cancelledWaiters: Set<UUID> = []

    public init() {}

    public var isCompleted: Bool { lock.withLock { done } }

    @discardableResult
    public func complete(_ value: Value) -> Bool {
        lock.lock()
        guard !done else {
            lock.unlock()
            return false
        }
        done = true
        result = value
        let pending = waiters
        waiters = [:]
        lock.unlock()
        for (_, continuation) in pending {
            continuation.resume(returning: value)
        }
        return true
    }

    public func value() async -> Value? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                lock.lock()
                if done {
                    let value = result
                    lock.unlock()
                    continuation.resume(returning: value)
                    return
                }
                if cancelledWaiters.remove(id) != nil {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                waiters[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            if let continuation = waiters.removeValue(forKey: id) {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                cancelledWaiters.insert(id)
                lock.unlock()
            }
        }
    }
}

/// Channel<ByteArray>(...) + receiveAsFlow() port: unbounded (or drop-oldest bounded) buffer,
/// each sent message delivered to exactly one receiver, receivers resumable across sequential
/// stream subscriptions, cancellation ends a pending receive with nil.
public final class ByteChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [[UInt8]] = []
    private var receiverOrder: [UUID] = []
    private var receivers: [UUID: CheckedContinuation<[UInt8]?, Never>] = [:]
    private var cancelledReceivers: Set<UUID> = []
    private let capacity: Int

    /// `capacity` bounds the buffer with drop-oldest overflow (Channel BufferOverflow.DROP_OLDEST).
    public init(capacity: Int = .max) {
        self.capacity = capacity
    }

    public func send(_ bytes: [UInt8]) {
        lock.lock()
        if let id = receiverOrder.first, let continuation = receivers.removeValue(forKey: id) {
            receiverOrder.removeFirst()
            lock.unlock()
            continuation.resume(returning: bytes)
            return
        }
        buffer.append(bytes)
        if buffer.count > capacity {
            buffer.removeFirst()
        }
        lock.unlock()
    }

    public func receive() async -> [UInt8]? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
                lock.lock()
                if cancelledReceivers.remove(id) != nil {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if !buffer.isEmpty {
                    let next = buffer.removeFirst()
                    lock.unlock()
                    continuation.resume(returning: next)
                    return
                }
                receivers[id] = continuation
                receiverOrder.append(id)
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            if let continuation = receivers.removeValue(forKey: id) {
                receiverOrder.removeAll { $0 == id }
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                cancelledReceivers.insert(id)
                lock.unlock()
            }
        }
    }

    /// One message per element; ends when the consuming task is cancelled.
    public func stream() -> AsyncStream<[UInt8]> {
        AsyncStream { [self] in await receive() }
    }

    /// Throws away everything still buffered.
    ///
    /// These channels live for the whole process, and a new GATT session takes a fresh `stream()`
    /// over the SAME buffer — so without this the next connection reads the dead one's messages
    /// first, ahead of its own STREAM_START. Every one of them is then dropped as orphan data (the
    /// stream id no longer matches), which is real audio loss the watch has already been told it
    /// may trim; the orphan counters it bumps can drive a spurious resync; and a replayed
    /// AUTH_RESULT or ACK could satisfy the new connection's in-flight token.
    ///
    /// There is a backlog to lose precisely when it hurts most: a resync during a catch-up burst,
    /// where every batch is doing disk IO and the consumer is at its slowest.
    public func drain() {
        lock.withLock { buffer.removeAll(keepingCapacity: true) }
    }
}

/// `withTimeoutOrNull` port: races `operation` against a clock sleep; nil on timeout. The loser
/// is cancelled, so `operation` (and the sleep) must be cancellation-aware.
func withReceiverTimeout<T: Sendable>(
    clock: ReceiverClock,
    ms: Int64,
    operation: @escaping @Sendable () async -> T?
) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await clock.sleep(ms: ms)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
