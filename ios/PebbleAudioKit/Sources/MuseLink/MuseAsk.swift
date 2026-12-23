import Foundation

/// One question to Muse as this gadget, answered as text: rotate the device token if it's due,
/// lease a VM, open a chat-only link, send the message and follow the turn to its end.
///
/// The same steps `muse-dev turn` runs, packaged for the app.
public struct MuseAsk: Sendable {
    public struct Answer: Sendable, Equatable {
        public let text: String
        /// False when the deadline passed before Muse said it was done; `text` is what arrived.
        public let complete: Bool
    }

    public enum Failure: Error, Equatable, Sendable {
        /// The account leased no VM to this gadget.
        case noVM
        /// Muse refused the message (HTTP status).
        case refused(Int)
    }

    private let api: MuseDeviceAPI
    private let userAgent: String

    public init(api: MuseDeviceAPI = MuseDeviceAPI(), userAgent: String = MuseDeviceAPI.defaultUserAgent) {
        self.api = api
        self.userAgent = userAgent
    }

    /// How a suspended Muse is brought back for someone who is waiting for it.
    public struct Waking: Sendable {
        let waker: MuseWaker
        /// Called once, when Muse turns out to be asleep.
        let onWaking: @Sendable () async -> Void
        /// How long to keep trying. The watch gives a question up after 90 s of silence.
        let patience: Duration
        let retryDelay: Duration

        public init(
            waker: MuseWaker, patience: Duration = .seconds(60), retryDelay: Duration = .seconds(2),
            onWaking: @escaping @Sendable () async -> Void
        ) {
            self.waker = waker
            self.patience = patience
            self.retryDelay = retryDelay
            self.onWaking = onWaking
        }
    }

    /// The first steps of every question: fresh tokens, a leased VM, and a link open to it. With
    /// `device`, the link is registered as that gadget so Muse can call its commands.
    ///
    /// - Parameters:
    ///   - credentials: shared owner of token rotation and persistence.
    ///   - waking: wakes a suspended Muse and waits for it; nil leaves it asleep and fails.
    ///   - trace: every step as a line of text (never tokens).
    public func openSession(
        credentials: any MuseCredentialProvider,
        device: MuseLinkSession.Device? = nil,
        commandHandler: MuseLinkSession.CommandHandler? = nil,
        waking: Waking? = nil,
        trace: (@Sendable (String) -> Void)? = nil
    ) async throws -> MuseLinkSession {
        let began = ContinuousClock.now
        var announced = false
        while true {
            // The lease is looked up again each time: a machine that has just started has a new
            // bearer.
            let (current, vm) = try await lease(credentials: credentials, trace: trace)
            do {
                return try await connect(
                    to: vm, current: current, device: device, commandHandler: commandHandler, trace: trace)
            } catch let failure as MuseLinkSession.Failure {
                guard case .vmUnreachable = failure, let waking,
                    ContinuousClock.now - began < waking.patience,
                    await waking.waker.wake(
                        vm, accessToken: current.accessToken, apiRoot: current.apiRoot, trace: trace)
                else { throw failure }
                if !announced { await waking.onWaking() }
                announced = true
                try await Task.sleep(for: waking.retryDelay)
            }
        }
    }

    private func lease(
        credentials: any MuseCredentialProvider, trace: (@Sendable (String) -> Void)?
    ) async throws -> (MuseGadgetCredentials, MuseVM) {
        var current = try await credentials.current()
        try Task.checkCancellation()

        var vms: [MuseVM]
        do {
            vms = try await api.fetchVMs(accessToken: current.accessToken, apiRoot: current.apiRoot)
        } catch .http(401) {
            trace?("device token rejected; rotating")
            current = try await credentials.refresh(rejected: current)
            do {
                vms = try await api.fetchVMs(accessToken: current.accessToken, apiRoot: current.apiRoot)
            } catch .http(401) {
                trace?("VM lookup rejected refreshed credentials")
                await credentials.rejected(current)
                throw MuseDeviceAPI.Failure.http(401)
            }
        }
        guard let vm = vms.first(where: \.isDefault) ?? vms.first else { throw Failure.noVM }
        try Task.checkCancellation()
        trace?("VM \(vm.vmName.isEmpty ? vm.vmID : vm.vmName)")
        return (current, vm)
    }

    private func connect(
        to vm: MuseVM, current: MuseGadgetCredentials, device: MuseLinkSession.Device?,
        commandHandler: MuseLinkSession.CommandHandler?, trace: (@Sendable (String) -> Void)?
    ) async throws -> MuseLinkSession {
        let session = try MuseLinkSession(
            noiseHost: current.noiseHost, vmID: vm.linkVMID, vmAuthToken: vm.vmAuthToken,
            device: device, commandHandler: commandHandler, userAgent: userAgent, trace: trace)
        try await session.connect()
        if device != nil {
            do {
                try await session.waitUntilRegistered()
            } catch {
                await session.close()
                throw error
            }
        }
        return session
    }

    public func ask(
        _ message: String,
        credentials: any MuseCredentialProvider,
        sessionID: String? = nil,
        timeout: Duration = .seconds(120),
        trace: (@Sendable (String) -> Void)? = nil
    ) async throws -> Answer {
        let session = try await openSession(credentials: credentials, trace: trace)
        do {
            let answer = try await follow(message, session: session, sessionID: sessionID, timeout: timeout, trace: trace)
            await session.close()
            return answer
        } catch {
            await session.close()
            throw error
        }
    }

    private func follow(
        _ message: String, session: MuseLinkSession, sessionID: String?, timeout: Duration,
        trace: (@Sendable (String) -> Void)?
    ) async throws -> Answer {
        let events = try await session.subscribeChat(sessionID: sessionID)
        let box = TurnBox(MuseTurn(sessionID: sessionID))
        let reader = Task {
            do {
                var seen = 0
                for try await event in events {
                    // The first events' names and keys (never their text), to see what Muse sends.
                    if seen < 12 { trace?("event \(MuseLinkSession.shape(event))") }
                    seen += 1
                    try await box.feed(event)
                }
            } catch {
                trace?("chat events ended: \(error)")
            }
        }
        defer { reader.cancel() }

        let ack = try await session.sendChat(message, sessionID: sessionID)
        trace?("chat acknowledged: HTTP \(ack.status)")
        guard ack.ok else { throw Failure.refused(ack.status) }
        let result = ack.response?["result"] ?? ack.response
        trace?("acknowledgement keys: \(result?.object?.keys.sorted().joined(separator: ",") ?? "none")")
        try await box.acknowledge(ack.response)

        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !(await box.isComplete()), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        let answer = Answer(text: await box.answerText(), complete: await box.isComplete())
        trace?("answer \(answer.text.count) chars, complete \(answer.complete)")
        return answer
    }
}

/// The turn being followed, shared by the event reader and the poller.
private actor TurnBox {
    private var turn: MuseTurn

    init(_ turn: MuseTurn) { self.turn = turn }

    func feed(_ event: MuseJSON) throws {
        _ = try turn.feed(event)
    }

    func acknowledge(_ response: MuseJSON?) throws {
        _ = try turn.acknowledge(response)
    }

    func isComplete() -> Bool { turn.isAnswered() }

    func answerText() -> String {
        MuseWidget.removingPlaceholders(MuseWidget.substitute(turn.answerText, widgets: turn.replies.flatMap(\.widgets)))
    }
}
