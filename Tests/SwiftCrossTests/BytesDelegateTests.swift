// `bytes(for:delegate:)` against a loopback server. Apple platforms run most of
// these against their own implementation, so the same calls behave the same.
#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SwiftCross

/// Records what it is asked and told, and answers redirects as set up.
private final class Recorder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Answer = @Sendable (URLRequest?) -> Void

    private let lock = NSLock()
    private let answer: @Sendable (URLRequest, @escaping Answer) -> Void
    private var redirectTargets: [String] = []
    private var completionErrors: [Int] = []
    private var otherCallbacks: [String] = []
    private var sessions: [ObjectIdentifier] = []

    init(answer: @escaping @Sendable (URLRequest, @escaping Answer) -> Void) { self.answer = answer }

    static func refusing() -> Recorder { Recorder { $1(nil) } }
    static func following() -> Recorder { Recorder { $1($0) } }

    /// The paths of the redirects it was asked about.
    var redirects: [String] { lock.withLock { redirectTargets } }
    /// One error code, or 0, per completion.
    var completions: [Int] { lock.withLock { completionErrors } }
    var others: [String] { lock.withLock { otherCallbacks } }

    func sawOnly(_ session: URLSession) -> Bool {
        lock.withLock { !sessions.isEmpty && sessions.allSatisfy { $0 == ObjectIdentifier(session) } }
    }

    private func complete(_ session: URLSession, _ code: Int) {
        lock.withLock {
            sessions.append(ObjectIdentifier(session))
            completionErrors.append(code)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        lock.withLock {
            sessions.append(ObjectIdentifier(session))
            redirectTargets.append(request.url?.path ?? "")
        }
        answer(request, completionHandler)
    }

    #if canImport(FoundationNetworking)
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        complete(session, (error as NSError?)?.code ?? 0)
    }
    #else
    // Apple's last callback for `bytes(for:delegate:)`. It has no error.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        complete(session, 0)
    }
    #endif

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        lock.withLock { otherCallbacks.append("challenge") }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock { otherCallbacks.append("response") }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { otherCallbacks.append("data") }
    }
}

/// Holds an answer back until the test gives it.
private final class HeldAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var held: (URLRequest, Recorder.Answer)?

    var isAsked: Bool { lock.withLock { held != nil } }
    func recorder() -> Recorder { Recorder { request, answer in self.lock.withLock { self.held = (request, answer) } } }
    func follow() { let held = lock.withLock { self.held }; held?.1(held?.0) }
}

@Suite("bytes(for:delegate:)", .serialized)
struct BytesDelegateTests {
    private func session(timeout: TimeInterval = 5, delegate: URLSessionDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private func servers(_ count: Int) -> [TestHTTPServer] {
        let all = (0..<count).map { _ in TestHTTPServer() }
        // Each redirects to the next; a single one to itself.
        for (index, server) in all.enumerated() { server.redirectPort = all[(index + 1) % count].port }
        all.forEach { $0.start() }
        return all
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return false }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    /// Foundation on Windows loses a reply now and then
    /// (Cocoanetics/SwiftMCP#471). Repeats what timed out, at most twice.
    private func repeating<Result>(_ run: () async throws -> Result) async throws -> Result {
        for _ in 0..<2 {
            do { return try await run() } catch where (error as NSError).code == URLError.timedOut.rawValue {
                print("Repeating after a lost reply")
            }
        }
        return try await run()
    }

    private struct Reply {
        var status: Int?
        var body: String
    }

    private func load(
        _ session: URLSession, _ request: URLRequest, _ delegate: URLSessionTaskDelegate
    ) async throws -> Reply {
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        var body = Data()
        for try await byte in bytes { body.append(byte) }
        return Reply(status: (response as? HTTPURLResponse)?.statusCode, body: String(decoding: body, as: UTF8.self))
    }

    /// The delegate hears of the end once, the companion holds nothing back.
    private func expectOneCompletion(_ recorder: Recorder, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let completed = try await eventually { !recorder.completions.isEmpty }
        #expect(completed, "no completion", sourceLocation: sourceLocation)
        #if canImport(FoundationNetworking)
        #expect(StreamingSessions.diagnostics.inFlightStreams == 0, sourceLocation: sourceLocation)
        #if os(Windows) && compiler(<6.5)
        #expect(StreamingSessions.pool.diagnostics.inFlightStreams == 0, sourceLocation: sourceLocation)
        #endif
        #endif
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(recorder.completions.count == 1, sourceLocation: sourceLocation)
        // Apple's version doesn't pass these on either.
        #expect(!recorder.others.contains("response") && !recorder.others.contains("data"), sourceLocation: sourceLocation)
    }

    // MARK: Redirects

    @Test(arguments: [1, 2]) func refusedRedirectIsTheResponse(_ count: Int) async throws {
        try await repeating {
            let servers = servers(count)
            let recorder = Recorder.refusing()
            let caller = session()
            let reply = try await load(caller, URLRequest(url: servers[0].url("/redirect302/body")), recorder)
            #expect(reply.status == 302)
            #expect(reply.body == "moved")
            #expect(recorder.redirects == ["/body"])
            #expect(servers.flatMap(\.paths) == ["/redirect302/body"])
            #expect(recorder.sawOnly(caller))
            try await expectOneCompletion(recorder)
        }
    }

    @Test(arguments: [1, 2]) func everyRedirectIsAskedAbout(_ count: Int) async throws {
        try await repeating {
            let recorder = Recorder.following()
            let url = servers(count)[0].url("/redirect302/redirect307/redirect303/body")
            let (bytes, response) = try await session().bytes(from: url, delegate: recorder)
            for try await _ in bytes {}
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(response.url?.path == "/body")
            #expect(recorder.redirects == ["/redirect307/redirect303/body", "/redirect303/body", "/body"])
            try await expectOneCompletion(recorder)
        }
    }

    @Test func aLaterRedirectCanBeRefused() async throws {
        try await repeating {
            let recorder = Recorder { request, answer in answer(request.url?.path == "/body" ? nil : request) }
            let reply = try await load(
                session(), URLRequest(url: servers(2)[0].url("/redirect302/redirect307/body")), recorder)
            #expect(reply.status == 307)
            #expect(reply.body == "moved")
            try await expectOneCompletion(recorder)
        }
    }

    @Test func theAnswerCanChangeTheRequest() async throws {
        try await repeating {
            let recorder = Recorder { request, answer in
                var changed = request
                changed.setValue("yes", forHTTPHeaderField: "X-Changed")
                answer(changed)
            }
            let reply = try await load(session(), URLRequest(url: servers(1)[0].url("/redirect302/echo")), recorder)
            #expect(TestHTTPServer.parts(ofEcho: reply.body).contains("header x-changed = yes"))
        }
    }

    @Test func redirectLoopEnds() async throws {
        try await repeating {
            let recorder = Recorder.following()
            let error = await #expect(throws: (any Error).self) {
                _ = try await load(session(), URLRequest(url: servers(1)[0].url("/redirect302/loop")), recorder)
            }
            if let error, (error as NSError).code == URLError.timedOut.rawValue { throw error }
            #expect((error as NSError?)?.code == URLError.httpTooManyRedirects.rawValue)
            try await expectOneCompletion(recorder)
        }
    }

    // MARK: Ending early

    @Test func endingAfterTheHeaders() async throws {
        try await repeating {
            let recorder = Recorder.refusing()
            let caller = session()
            let url = servers(1)[0].url("/stream")
            let (bytes, response) = try await caller.bytes(from: url, delegate: recorder)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(recorder.completions.isEmpty)
            bytes.task.cancel()
            // Apple reports the end only once this has read up to it.
            await #expect(throws: (any Error).self) { for try await _ in bytes {} }
            try await expectOneCompletion(recorder)
        }
    }

    @Test func endingAfterPartOfTheBody() async throws {
        try await repeating {
            let recorder = Recorder.refusing()
            let caller = session()
            let url = servers(1)[0].url("/stream")
            let (bytes, _) = try await caller.bytes(from: url, delegate: recorder)
            var body: [UInt8] = []
            for try await byte in bytes {
                body.append(byte)
                if body.count == 5 { break }
            }
            bytes.task.cancel()
            #expect(body == Array("ok\nok".utf8))
            try await expectOneCompletion(recorder)
        }
    }

    /// Foundation itself traps when it is answered after a cancellation.
    @Test func answeringAfterACancellationIsHarmless() async throws {
        let servers = servers(2)
        let held = HeldAnswer()
        let recorder = held.recorder()
        let caller = session()
        let task = Task { try await load(caller, URLRequest(url: servers[0].url("/redirect302/body")), recorder) }
        let asked = try await eventually { held.isAsked }
        try #require(asked)
        task.cancel()
        let result = await task.result
        #expect(throws: (any Error).self) { _ = try result.get() }
        try await expectOneCompletion(recorder)
        held.follow()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(servers[1].paths.isEmpty)
        #expect(recorder.completions.count == 1)
    }

    // MARK: Requests beside each other

    @Test func delegatesOnlyHearOfTheirOwnRequests() async throws {
        let servers = servers(2)
        let caller = session()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask {
                    try await repeating {
                        let refuses = index.isMultiple(of: 2)
                        let recorder = refuses ? Recorder.refusing() : .following()
                        let url = servers[index % 2].url("/redirect302/body\(index)")
                        let reply = try await load(caller, URLRequest(url: url), recorder)
                        #expect(reply.status == (refuses ? 302 : 200))
                        #expect(recorder.redirects == ["/body\(index)"])
                        let completed = try await eventually { !recorder.completions.isEmpty }
                        #expect(completed)
                        #expect(recorder.completions.count == 1)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    #if canImport(FoundationNetworking)
    // MARK: Where the shim differs from Apple platforms

    @Test func cancellingTheReadingTask() async throws {
        try await repeating {
            let recorder = Recorder.refusing()
            let (bytes, _) = try await session().bytes(from: servers(1)[0].url("/stream"), delegate: recorder)
            #expect(recorder.completions.isEmpty)
            let reader = Task { do { for try await _ in bytes {} } catch {} }
            reader.cancel()
            await reader.value
            try await expectOneCompletion(recorder)
        }
    }

    @Test func lettingGoOfTheBytes() async throws {
        try await repeating {
            let recorder = Recorder.refusing()
            let caller = session()
            let url = servers(1)[0].url("/stream")
            func head() async throws -> URLResponse { try await caller.bytes(from: url, delegate: recorder).1 }
            _ = try await head()
            try await expectOneCompletion(recorder)
        }
    }

    /// Up to Swift 6.3 Foundation itself would never complete this request.
    @Test(.timeLimit(.minutes(1))) func challengesAreNotPassedOn() async throws {
        try await repeating {
            let recorder = Recorder.refusing()
            let reply = try await load(session(), URLRequest(url: servers(1)[0].url("/unauthorized")), recorder)
            #expect(reply.status == 401)
            #expect(reply.body == "denied")
            #expect(recorder.others.isEmpty)
            try await expectOneCompletion(recorder)
        }
    }

    /// A second reply would otherwise follow the first in the same body.
    @Test(.timeLimit(.minutes(1))) func aStoredCredentialIsNotTried() async throws {
        try await repeating {
            let server = servers(1)[0]
            let caller = session()
            let space = URLProtectionSpace(
                host: "127.0.0.1", port: Int(server.port), protocol: "http", realm: "test",
                authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
            let credential = URLCredential(user: "user", password: "password", persistence: .forSession)
            caller.configuration.urlCredentialStorage?.setDefaultCredential(credential, for: space)
            let recorder = Recorder.refusing()
            let reply = try await load(caller, URLRequest(url: server.url("/unauthorized")), recorder)
            #expect(reply.status == 401)
            #expect(reply.body == "denied")
            #expect(server.paths == ["/unauthorized"])
            try await expectOneCompletion(recorder)
        }
    }

    @Test func withoutADelegateTheSessionsOwnIsNotAsked() async throws {
        try await repeating {
            let recorder = Recorder.refusing()
            let caller = session(delegate: recorder)
            let request = URLRequest(url: servers(1)[0].url("/redirect302/body"))
            for (bytes, response) in [
                try await caller.bytes(for: request), try await caller.bytes(for: request, delegate: nil)
            ] {
                for try await _ in bytes {}
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
            }
            #expect(recorder.redirects.isEmpty && recorder.completions.isEmpty)
        }
    }

    /// Foundation itself traps when it is answered after its idle limit.
    @Test func theAnswerMayTakeLongerThanTheTimeLimit() async throws {
        let servers = servers(2)
        let held = HeldAnswer()
        let recorder = held.recorder()
        let caller = session(timeout: 1)
        let task = Task { try await load(caller, URLRequest(url: servers[0].url("/redirect302/body")), recorder) }
        let asked = try await eventually { held.isAsked }
        try #require(asked)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        held.follow()
        // The second request can get lost on Windows.
        let result = await task.result
        #expect(result.map(\.status).isSuccess(200) || result.failureCode == URLError.timedOut.rawValue)
        try await expectOneCompletion(recorder)
    }

    /// Cancels at many points of a chain of redirects.
    @Test func cancellingAtAnyPointCompletesOnce() async throws {
        let servers = servers(2)
        let caller = session()
        let path = "/" + String(repeating: "redirect302/", count: 6) + "body"
        try await withThrowingTaskGroup(of: Void.self) { group in
            for step in 0..<100 {
                group.addTask {
                    let recorder = Recorder.following()
                    let task = Task { try await load(caller, URLRequest(url: servers[step % 2].url(path)), recorder) }
                    try await Task.sleep(nanoseconds: UInt64(step) * 500_000)
                    task.cancel()
                    _ = await task.result
                    let completed = try await eventually { !recorder.completions.isEmpty }
                    #expect(completed, "step \(step)")
                    #expect(recorder.completions.count == 1, "step \(step)")
                }
            }
            try await group.waitForAll()
        }
    }

    /// "http" is cancelled before anything is sent, "foo" can't be sent.
    @Test(arguments: ["http", "foo"]) func aCallCancelledBeforeItsStartStillCompletes(_ scheme: String) async throws {
        let server = servers(1)[0]
        let url = try #require(URL(string: "\(scheme)://127.0.0.1:\(server.port)/body"))
        let recorder = Recorder.refusing()
        let caller = session()
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            _ = try await caller.bytes(from: url, delegate: recorder)
        }
        task.cancel()
        let result = await task.result
        #expect(throws: (any Error).self) { try result.get() }
        try await expectOneCompletion(recorder)
        #expect(server.paths.isEmpty)
    }

    @Test func anAnswerWithAnotherSchemeIsNotLoaded() async throws {
        try await repeating {
            let recorder = Recorder { $1(URLRequest(url: URL(string: "data:text/plain,local")!)) }
            let error = await #expect(throws: (any Error).self) {
                _ = try await load(session(), URLRequest(url: servers(1)[0].url("/redirect302/body")), recorder)
            }
            if let error, (error as NSError).code == URLError.timedOut.rawValue { throw error }
            #expect((error as NSError?)?.code == URLError.unsupportedURL.rawValue)
            try await expectOneCompletion(recorder)
        }
    }

    /// A followed redirect sends what Foundation sends when it follows itself.
    @Test(arguments: ["GET 302", "POST 302", "POST 303", "POST 307", "PUT 308", "POST 307 302", "POST 307 307 302"],
          [1, 2])
    func destinationReceivesWhatFoundationSends(_ setting: String, _ count: Int) async throws {
        let parts = setting.split(separator: " ").map(String.init)
        let servers = servers(count)
        var request = URLRequest(url: servers[0].url(parts.dropFirst().map { "/redirect\($0)" }.joined() + "/echo"))
        request.httpMethod = parts[0]
        request.setValue("Bearer request", forHTTPHeaderField: "Authorization")
        if parts[0] != "GET" { request.httpBody = Data("the body".utf8) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpCookieStorage?.setCookie(try #require(HTTPCookie(properties: [
            .domain: "127.0.0.1", .path: "/", .name: "from", .value: "store"
        ])))
        let caller = URLSession(configuration: configuration)
        let today = try await repeating {
            var body = Data()
            for try await byte in try await caller.unpooledStreamingBytes(for: request).0 { body.append(byte) }
            return TestHTTPServer.parts(ofEcho: String(decoding: body, as: UTF8.self))
        }
        let delegated = try await repeating {
            TestHTTPServer.parts(ofEcho: try await load(caller, request, Recorder.following()).body)
        }
        #expect(!today.isEmpty)
        #expect(delegated == today)
    }
    #endif
}

#if canImport(FoundationNetworking)
private extension Result {
    var failureCode: Int? {
        guard case .failure(let error) = self else { return nil }
        return (error as NSError).code
    }

    func isSuccess<Value: Equatable>(_ value: Value) -> Bool where Success == Value? {
        guard case .success(let own) = self else { return false }
        return own == value
    }
}
#endif
#endif
