import Foundation

// Port of the KMP app-layer `IosBackgroundUploader.kt` into the provider layer.

/// iOS background-upload transport for cloud transcription. Uses a background `URLSession` so
/// uploads keep running while the app is suspended; iOS relaunches the app on completion and
/// re-delivers outcomes once `reconcile()` recreates the session by identifier.
///
/// The request body is uploaded from a file (background sessions require file bodies). Each
/// task's `taskDescription` carries the job id so outcomes correlate back to the segment across
/// relaunches.
///
/// **Two routes.** A background session task created while the app is in the background is
/// discretionary: iOS starts it when it judges conditions good, which on battery mostly meant
/// "when the phone is next plugged in" — 2 to 3 hours after hand-off on 11-28..12-01, four
/// segments at a time. This app is awake in the background all day anyway (the watch streams
/// several notifications a second), so when the phone is neither in Low Power Mode nor hot, a
/// segment goes out at once on an ordinary in-process session instead (`immediateSession`). The
/// body is the watch's own Speex in Ogg, about 0.8 MB per 15 minutes, so that costs a short radio
/// burst and no encoding. If that attempt fails in transport (offline, the app suspended mid-
/// transfer, a network the policy refuses), the same file goes to the background session, which
/// waits for a usable network on its own. An HTTP answer, good or bad, is an outcome either way.
public final class URLSessionBackgroundUploader: NSObject, BackgroundUploader, @unchecked Sendable {
    /// One background session per app (the system allows a single live session per identifier).
    ///
    /// DELIBERATELY not the KMP app's `dev.audiocompanion.app.transcription-upload` (plan Part
    /// 4.8: "Use a NEW background-session identifier"). The release build installs over the old
    /// app and inherits its container; reusing the identifier would have this app adopt the dead
    /// app's still-queued upload tasks and replay their outcomes against job ids it never wrote.
    public static let sessionIdentifier = "dev.audiocompanion.app.swift-transcription-upload"

    public static let shared = URLSessionBackgroundUploader()

    public let outcomes: AsyncStream<CloudUploadOutcome>
    private let outcomeContinuation: AsyncStream<CloudUploadOutcome>.Continuation

    private let lock = NSLock()
    /// Keyed by task object, not `taskIdentifier`: identifiers are only unique within a session,
    /// and this uploader runs two.
    private var responseData: [ObjectIdentifier: Data] = [:]
    /// Requests running on the in-process session, kept so a transport failure can be handed to
    /// the background session with the same body file.
    private var immediateRequests: [String: CloudUploadRequest] = [:]
    /// Registered by the app from `handleEventsForBackgroundURLSession`; called when events drain
    /// so the system can snapshot and re-suspend the app.
    private var backgroundEventsCompletions: [@Sendable () -> Void] = []

    private let sessionIdentifierValue: String
    /// What networks uploads may use, re-read per request. See `CloudUploadNetworkPolicy` for why
    /// this is per-request state and not part of the session configuration.
    private var networkPolicy: @Sendable () -> CloudUploadNetwork
    /// Whether a hand-off may go out now on the in-process session; nil reason means yes.
    private let immediateRefusal: @Sendable () -> ImmediateRefusal?
    private var wifiAvailable: @Sendable () -> Bool = { true }
    private var log: @Sendable (String) -> Void = { _ in }
    private var immediateStarted: @Sendable () -> Void = {}
    private lazy var immediateSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false  // no network: fall back now, do not hold the turn
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 10 * 60
        config.urlCache = nil
        return URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
    }()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: sessionIdentifierValue)
        // The session retains its delegate (self) — intentional for this app-lifetime singleton.
        return URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
    }()
    private lazy var sessionDelegate = Delegate(owner: self)

    public init(
        sessionIdentifier: String = URLSessionBackgroundUploader.sessionIdentifier,
        networkPolicy: @escaping @Sendable () -> CloudUploadNetwork = {
            CloudUploadNetworkPolicy.default
        },
        immediateRefusal: @escaping @Sendable () -> ImmediateRefusal? = {
            URLSessionBackgroundUploader.deviceRefusal()
        }
    ) {
        self.sessionIdentifierValue = sessionIdentifier
        self.networkPolicy = networkPolicy
        self.immediateRefusal = immediateRefusal
        (self.outcomes, self.outcomeContinuation) =
            AsyncStream<CloudUploadOutcome>.makeStream(bufferingPolicy: .unbounded)
        super.init()
    }

    /// Points the uploader at the live user setting.
    ///
    /// A setter rather than an init argument because the production instance is the `shared`
    /// singleton, created before any settings object exists. `AppSettings` installs a closure over
    /// its runtime box, so the next enqueued segment sees the current choice — no session rebuild,
    /// which a background session could not do anyway.
    public func setNetworkPolicy(
        _ policy: @escaping @Sendable () -> CloudUploadNetwork,
        wifiAvailable: @escaping @Sendable () -> Bool = { true }
    ) {
        lock.withLock {
            networkPolicy = policy
            self.wifiAvailable = wifiAvailable
        }
    }

    /// Called as each in-process upload starts, so the app can stay awake to finish it.
    public func setImmediateStarted(_ note: @escaping @Sendable () -> Void) {
        lock.withLock { immediateStarted = note }
    }

    /// Where the uploader writes its one line per hand-off (and per fallback).
    public func setLog(_ write: @escaping @Sendable (String) -> Void) {
        lock.withLock { log = write }
    }

    /// Why a hand-off would wait for iOS instead of going out now.
    public enum ImmediateRefusal: String, Sendable, Equatable {
        case lowPowerMode = "Low Power Mode"
        case hot = "the phone is hot"
        case waitingForWiFi = "waiting for Wi-Fi"
    }

    /// The device half of the decision: never spend a radio burst in Low Power Mode, and never
    /// add work while the phone is already throttling (the pipeline holds model work at the same
    /// threshold).
    public static func deviceRefusal(
        lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) -> ImmediateRefusal? {
        if lowPowerMode { return .lowPowerMode }
        if thermal == .serious || thermal == .critical { return .hot }
        return nil
    }

    /// The policy the next request would be stamped with. Exposed for tests and diagnostics.
    public var currentNetworkPolicy: CloudUploadNetwork {
        lock.withLock { networkPolicy }()
    }

    /// Registers a `handleEventsForBackgroundURLSession` completion handler.
    ///
    /// Handlers ACCUMULATE rather than replace: iOS can hand over a second batch of events before
    /// the first has drained, and a handler dropped on the floor is precisely what gets the app
    /// killed ("failed to call the completion handler"). Every registered handler is called
    /// exactly once, when the session says its events are done.
    public func addBackgroundEventsCompletion(_ completion: @escaping @Sendable () -> Void) {
        lock.withLock { backgroundEventsCompletions.append(completion) }
    }

    /// Handlers still waiting on `urlSessionDidFinishEvents` (tests assert the contract).
    public var pendingBackgroundEventsCompletions: Int {
        lock.withLock { backgroundEventsCompletions.count }
    }

    public func enqueue(_ request: CloudUploadRequest) async {
        guard let urlRequest = uploadRequest(for: request) else { return }
        // URLSession answers an unreadable body with an Objective-C exception, which Swift cannot
        // catch: the app dies. Whatever removed the file, the job fails and is retried instead.
        guard FileManager.default.isReadableFile(atPath: request.bodyFilePath) else {
            outcomeContinuation.yield(
                CloudUploadOutcome(
                    jobId: request.jobId, httpStatus: 0, error: "the upload body was missing"
                )
            )
            return
        }
        let refusal = refusalForImmediateUpload(urlRequest)
        let size = Self.kilobytes(atPath: request.bodyFilePath)
        if let refusal {
            write("cloud upload: \(request.jobId) handed to iOS to send when it allows (\(size) KB, "
                + "\(refusal.rawValue))")
            start(urlRequest, request, on: session)
        } else {
            write("cloud upload: \(request.jobId) sending now (\(size) KB)")
            // The fallback starts on the background session from URLSession's callback queue;
            // create it here, on the caller's serial context, so that never initialises a lazy
            // property from two threads at once.
            _ = session
            lock.withLock { immediateRequests[request.jobId] = request }
            lock.withLock { immediateStarted }()
            start(urlRequest, request, on: immediateSession)
        }
    }

    func refusalForImmediateUpload(_ request: URLRequest) -> ImmediateRefusal? {
        if let refusal = immediateRefusal() { return refusal }
        if !request.allowsCellularAccess, !lock.withLock({ wifiAvailable })() {
            return .waitingForWiFi
        }
        return nil
    }

    private func start(_ urlRequest: URLRequest, _ request: CloudUploadRequest, on session: URLSession) {
        let task = session.uploadTask(
            with: urlRequest, fromFile: URL(fileURLWithPath: request.bodyFilePath)
        )
        task.taskDescription = request.jobId
        task.resume()
    }

    private func write(_ line: String) { lock.withLock { log }(line) }

    private static func kilobytes(atPath path: String) -> Int {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        return (bytes + 512) / 1024
    }

    /// What a finished task means. Split out so the fallback rule is testable without sessions.
    enum Completion: Equatable {
        case outcome(CloudUploadOutcome)
        /// The in-process attempt never got an HTTP answer; send the same body the slow way.
        case retryInBackground(CloudUploadRequest, reason: String)
    }

    static func completion(
        jobId: String, immediateRequest: CloudUploadRequest?, httpStatus: Int?, body: String,
        transportError: String?, bodyStillThere: Bool
    ) -> Completion {
        if let transportError {
            // Only the in-process route falls back, and only while its body file survives: a
            // missing file is a failure the coordinator must see, not a second attempt.
            if let immediateRequest, bodyStillThere {
                return .retryInBackground(immediateRequest, reason: transportError)
            }
            return .outcome(CloudUploadOutcome(jobId: jobId, httpStatus: 0, error: transportError))
        }
        return .outcome(CloudUploadOutcome(jobId: jobId, httpStatus: httpStatus ?? 0, responseBody: body))
    }

    /// The `URLRequest` for one job, network policy included.
    ///
    /// Split out so the policy is assertable without creating a real background session (as with
    /// the completion-handler contract above). The policy is stamped here, per request, rather
    /// than on the session configuration — see `CloudUploadNetworkPolicy` for why a background
    /// session cannot carry it.
    func uploadRequest(for request: CloudUploadRequest) -> URLRequest? {
        guard let url = URL(string: request.url) else { return nil }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        CloudUploadNetworkPolicy.apply(currentNetworkPolicy, to: &urlRequest)
        return urlRequest
    }

    public func reconcile() async {
        // Touching the session recreates it with the same identifier and re-attaches its tasks.
        _ = await allTasks()
    }

    public func inFlightJobIds() async -> Set<String> {
        // Both sessions: an in-process upload the coordinator did not count as in flight would be
        // reset to Pending by the reconcile and sent a second time.
        let tasks = await allTasks() + allTasks(of: immediateSession)
        return Set(
            tasks
                .filter { $0.state == .running || $0.state == .suspended }
                .compactMap(\.taskDescription)
        )
    }

    private func allTasks() async -> [URLSessionTask] { await allTasks(of: session) }

    private func allTasks(of session: URLSession) async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    // MARK: - URLSession delegate plumbing

    fileprivate func didReceive(data: Data, task: URLSessionTask) {
        lock.withLock { responseData[ObjectIdentifier(task), default: Data()].append(data) }
    }

    fileprivate func didComplete(task: URLSessionTask, session: URLSession, error: Error?) {
        guard let jobId = task.taskDescription else { return }
        let body = lock.withLock { responseData.removeValue(forKey: ObjectIdentifier(task)) }
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        // Background sessions carry an identifier and the in-process one does not; asking that
        // avoids touching the lazy session from the delegate's queue.
        let isImmediate = session.configuration.identifier == nil
        let immediateRequest: CloudUploadRequest? = lock.withLock {
            isImmediate ? immediateRequests.removeValue(forKey: jobId) : nil
        }
        let completion = Self.completion(
            jobId: jobId,
            immediateRequest: immediateRequest,
            httpStatus: (task.response as? HTTPURLResponse)?.statusCode,
            body: body,
            transportError: error.map { ($0 as NSError).localizedDescription },
            bodyStillThere: immediateRequest.map {
                FileManager.default.isReadableFile(atPath: $0.bodyFilePath)
            } ?? false
        )
        switch completion {
        case .outcome(let outcome):
            outcomeContinuation.yield(outcome)
        case .retryInBackground(let request, let reason):
            guard let urlRequest = uploadRequest(for: request) else {
                outcomeContinuation.yield(
                    CloudUploadOutcome(jobId: jobId, httpStatus: 0, error: reason))
                return
            }
            write("cloud upload: \(jobId) could not send now (\(reason)); handed to iOS to send "
                + "when it allows")
            start(urlRequest, request, on: self.session)
        }
    }

    /// Internal (not fileprivate) so the completion-handler contract is testable without a real
    /// background session — creating one is the only other way to reach this.
    func didFinishBackgroundEvents() {
        let completions = lock.withLock { () -> [@Sendable () -> Void] in
            let value = backgroundEventsCompletions
            backgroundEventsCompletions.removeAll()
            return value
        }
        for completion in completions { completion() }
    }

    /// Separate delegate object so the uploader itself stays a plain `NSObject` without
    /// re-entrant retain knots in the session's delegate machinery.
    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var owner: URLSessionBackgroundUploader?

        init(owner: URLSessionBackgroundUploader) {
            self.owner = owner
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data
        ) {
            owner?.didReceive(data: data, task: dataTask)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
        ) {
            owner?.didComplete(task: task, session: session, error: error)
        }

        #if os(iOS)
            func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
                owner?.didFinishBackgroundEvents()
            }
        #endif
    }
}
