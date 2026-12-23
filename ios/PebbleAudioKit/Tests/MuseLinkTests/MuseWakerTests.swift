import Foundation
import Testing

@testable import MuseLink

/// When Muse is asked to wake, and when it is left alone (Meta's rules for its own gadgets).
@Suite(.serialized)
struct MuseWakerTests {
    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    private let clock = Clock()
    private let vm = MuseVM(vmURL: "wss://a", vmAuthToken: "vm-token", vmName: "", vmID: "vm-1", isDefault: true)

    private func makeWaker(_ answers: [WakeProtocol.Answer]) -> MuseWaker {
        WakeProtocol.reset(answers)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WakeProtocol.self]
        let api = MuseDeviceAPI(session: URLSession(configuration: configuration))
        return MuseWaker(api: api, now: { [clock] in clock.now })
    }

    private func wake(_ waker: MuseWaker) async -> Bool {
        await waker.wake(vm, accessToken: "device", apiRoot: URL(string: "https://api.example/x")!, trace: nil)
    }

    @Test func asksOnceAndGivesItTime() async throws {
        let waker = makeWaker([.init(200), .init(200)])
        #expect(await wake(waker))
        clock.now += 5
        #expect(await wake(waker), "still starting: worth waiting for")
        #expect(WakeProtocol.requests.count == 1)
        clock.now += 26
        #expect(await wake(waker))
        #expect(WakeProtocol.requests.count == 2)

        let request = try #require(WakeProtocol.requests.first)
        #expect(request.method == "POST")
        #expect(request.url == "https://api.example/x/vm/wake")
        #expect(request.authorization == "Bearer device")
        #expect(MuseJSON.parse(request.body) == ["vm_id": "vm-1"])
    }

    @Test(arguments: [401, 403, 404])
    func aRefusalHoldsForTenMinutes(status: Int) async {
        let waker = makeWaker([.init(status), .init(200)])
        #expect(await wake(waker) == false)
        clock.now += 599
        #expect(await wake(waker) == false)
        #expect(WakeProtocol.requests.count == 1)
        clock.now += 2
        #expect(await wake(waker))
    }

    @Test func aLimitWaitsAsLongAsItSaysAndLongerEachTimeItDoesNot() async {
        let waker = makeWaker([.init(429, retryAfter: "120"), .init(429), .init(200)])
        #expect(await wake(waker) == false)
        clock.now += 119
        #expect(await wake(waker) == false)
        #expect(WakeProtocol.requests.count == 1)
        clock.now += 2
        #expect(await wake(waker) == false)
        clock.now += 239
        #expect(await wake(waker) == false)
        #expect(WakeProtocol.requests.count == 2)
        clock.now += 2
        #expect(await wake(waker))
    }

    @Test func troubleAtTheAPIIsNotARefusal() async {
        let waker = makeWaker([.init(500), .init(503)])
        #expect(await wake(waker))
        clock.now += 31
        #expect(await wake(waker))
        #expect(WakeProtocol.requests.count == 2)
    }
}

private final class WakeProtocol: URLProtocol, @unchecked Sendable {
    struct Answer {
        let status: Int
        let retryAfter: String?
        init(_ status: Int, retryAfter: String? = nil) {
            self.status = status
            self.retryAfter = retryAfter
        }
    }
    struct Request {
        let method: String?
        let url: String?
        let authorization: String?
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [Answer] = []
    nonisolated(unsafe) private static var seen: [Request] = []
    static var requests: [Request] { lock.withLock { seen } }
    static func reset(_ next: [Answer]) {
        lock.withLock {
            answers = next
            seen = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(contentsOf: buffer[..<count])
            }
            stream.close()
        }
        let answer = Self.lock.withLock { () -> Answer in
            Self.seen.append(
                Request(
                    method: request.httpMethod, url: request.url?.absoluteString,
                    authorization: request.value(forHTTPHeaderField: "Authorization"), body: body))
            return Self.answers.isEmpty ? Answer(500) : Self.answers.removeFirst()
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1",
            headerFields: answer.retryAfter.map { ["Retry-After": $0] })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
