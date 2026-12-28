// The Windows session pool against a loopback server. "Today's path" is the
// one companion session per configuration, which is used wherever the pool is not.
#if os(Windows) && compiler(<6.5)
import Foundation
import FoundationNetworking
import Testing
@testable import SwiftCross

@Suite("Windows session pool", .serialized)
struct WindowsSessionPoolTests {
    private var pool: StreamingSessions.Pool { StreamingSessions.pool }

    private func configuration(timeout: TimeInterval = 5) -> URLSessionConfiguration {
        let result = URLSessionConfiguration.ephemeral
        result.timeoutIntervalForRequest = timeout
        result.httpMaximumConnectionsPerHost = 0
        return result
    }

    private func servers(_ count: Int) -> [WindowsPoolHTTPServer] {
        let all = (0..<count).map { _ in WindowsPoolHTTPServer() }
        // Each redirects to the next; a single one to itself.
        for (index, server) in all.enumerated() { server.redirectPort = all[(index + 1) % count].port }
        all.forEach { $0.start() }
        return all
    }

    /// Repeats a request that timed out, at most twice. Foundation on Windows
    /// loses a reply now and then, with and without the pool
    /// (Cocoanetics/SwiftMCP#471); a fault of the pool would show every time.
    private func body(
        _ session: URLSession, _ request: URLRequest, pooled: Bool = true, repeats: Int = 2
    ) async throws -> String {
        do {
            let (bytes, _) = pooled
                ? try await session.pooledStreamingBytes(for: request)
                : try await session.unpooledStreamingBytes(for: request)
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            return String(decoding: data, as: UTF8.self)
        } catch {
            guard repeats > 0, (error as NSError).code == URLError.timedOut.rawValue else { throw error }
            print("Repeating after a lost reply, pooled: \(pooled), \(request)")
            return try await body(session, request, pooled: pooled, repeats: repeats - 1)
        }
    }

    /// "ok", or the error code.
    private func outcome(_ session: URLSession, _ url: URL, pooled: Bool, repeats: Int = 2) async -> String {
        do {
            _ = try await body(session, URLRequest(url: url), pooled: pooled, repeats: repeats)
            return "ok"
        } catch {
            return "\((error as NSError).code)"
        }
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return false }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    private func everyPlaceIsFree() async throws -> Bool {
        try await eventually { pool.diagnostics.inFlightStreams == 0 }
            && pool.diagnostics.leasesTaken == pool.diagnostics.leasesReleased
    }

    private func withLimits<Result>(_ limits: StreamingSessions.Pool.Limits, _ run: () async throws -> Result) async rethrows -> Result {
        let previous = pool.limits
        pool.limits = limits
        defer { pool.limits = previous }
        return try await run()
    }

    /// The pool is compiled in for toolchains that bundle this version.
    @Test func poolIsLimitedToTheCheckedCurlVersion() async throws {
        let echo = try await body(URLSession(configuration: configuration()), URLRequest(url: servers(1)[0].url("/echo")))
        #expect(echo.contains("curl/8.9.1"), "\(echo)")
    }

    // MARK: Places

    @Test func openStreamsKeepTheirPlacesUntilTheyAreCancelled() async throws {
        let server = servers(1)[0]
        let caller = URLSession(configuration: configuration())
        let before = pool.diagnostics
        var streams: [URLSession.AsyncBytes] = []
        for _ in 0..<10 { streams.append(try await caller.bytes(from: server.url("/stream")).0) }
        #expect(pool.diagnostics.opened == before.opened + 3)
        #expect(pool.diagnostics.inFlightStreams == before.inFlightStreams + 10)
        let readers = streams.map { bytes in
            Task { do { for try await _ in bytes {} } catch {} }
        }
        readers.forEach { $0.cancel() }
        for reader in readers { await reader.value }
        let free = try await everyPlaceIsFree()
        #expect(free)
        _ = try await body(caller, URLRequest(url: server.url()))
        #expect(pool.diagnostics.opened == before.opened + 3)
    }

    // MARK: Closing

    @Test func idleSessionsCloseWhileAnOpenStreamKeepsRunning() async throws {
        let servers = servers(5)
        let caller = URLSession(configuration: configuration())
        try await withLimits(.init(maximumIdle: 0, idleLifetime: 0.2, quietPeriod: 0.2)) {
            var stream = try await caller.bytes(from: servers[0].url("/stream")).0.makeAsyncIterator()
            _ = try await stream.next()
            for _ in 0..<3 {
                for server in servers {
                    let reply = try await body(caller, URLRequest(url: server.url()))
                    #expect(reply == "ok")
                }
                let closed = try await eventually { pool.diagnostics.sessions == 1 && pool.diagnostics.closing == 0 }
                #expect(closed)
                for _ in 0..<10 {
                    let byte = try await stream.next()
                    #expect(byte != nil)
                }
            }
        }
        let free = try await everyPlaceIsFree()
        #expect(free)
    }

    @Test func aStreamStillHeldDoesNotKeepAClosedSessionAlive() async throws {
        let url = servers(1)[0].url()
        let caller = URLSession(configuration: configuration())
        try await withLimits(.init(maximumIdle: 0, idleLifetime: 0.2, quietPeriod: 0.2)) {
            let (bytes, _) = try await caller.bytes(from: url)
            for try await _ in bytes {}
            weak var companion: StreamingCompanion?
            do {
                let lease = pool.lease(matching: { $0.origin == StreamingOrigin(url) }, create: {
                    StreamingCompanion(configuration: caller.configuration, origin: StreamingOrigin(url))
                })
                companion = lease.resource
                lease.release()
            }
            let closed = try await eventually { companion == nil }
            #expect(closed)
            withExtendedLifetime(bytes) {}
        }
    }

    // MARK: Redirects

    /// What the destination receives: the request line, each header's name and
    /// value, and the body. Header names ignore case, and values the spaces
    /// around them, as in HTTP.
    private func received(
        _ request: URLRequest, _ configuration: URLSessionConfiguration, pooled: Bool
    ) async throws -> Set<String> {
        let echo = try await body(URLSession(configuration: configuration), request, pooled: pooled)
        let end = try #require(echo.range(of: "\r\n\r\n"))
        let head = echo[..<end.lowerBound].components(separatedBy: "\r\n")
        let headers = head.dropFirst().map { line in
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return "header \(parts[0].lowercased()) = \(value)"
        }
        return Set(headers + ["request \(head[0])", "body \(echo[end.upperBound...])"])
    }

    @Test(arguments: ["GET 302", "POST 302", "POST 303", "POST 307", "PUT 308",
                      "POST 307 302", "POST 307 307 302"])
    func destinationReceivesWhatTodaysPathSends(_ setting: String) async throws {
        let parts = setting.split(separator: " ").map(String.init)
        let path = parts.dropFirst().map { "/redirect\($0)" }.joined() + "/echo"
        // The first redirect leaves "localhost" for "127.0.0.1". With one
        // server, any later ones stay within that origin.
        for count in parts.count > 2 ? [1, 2] : [2] {
            let start = servers(count)[0].url(path, host: "localhost")
            try await compareWithTodaysPath(start, method: parts[0])
        }
        let free = try await everyPlaceIsFree()
        #expect(free)
    }

    private func compareWithTodaysPath(_ start: URL, method: String) async throws {
        var request = URLRequest(url: start)
        request.httpMethod = method
        if method != "GET" { request.httpBody = Data("the body".utf8) }
        for credentials in ["none", "request", "configuration", "store", "all"] {
            let configuration = configuration()
            if ["request", "all"].contains(credentials) {
                request.setValue("Bearer request", forHTTPHeaderField: "Authorization")
                request.setValue("from=request", forHTTPHeaderField: "Cookie")
            } else {
                request.setValue(nil, forHTTPHeaderField: "Authorization")
                request.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            if ["configuration", "all"].contains(credentials) {
                configuration.httpAdditionalHeaders = ["Authorization": "Bearer configuration",
                                                       "Cookie": "from=configuration", "X-Test": "kept"]
            }
            if ["store", "all"].contains(credentials) {
                for host in ["localhost", "127.0.0.1"] {
                    let cookie = try #require(HTTPCookie(properties: [
                        .domain: host, .path: "/", .name: "for", .value: host
                    ]))
                    configuration.httpCookieStorage?.setCookie(cookie)
                }
            }
            let today = try await received(request, configuration, pooled: false)
            let pooled = try await received(request, configuration, pooled: true)
            #expect(pooled.isSubset(of: today), "\(credentials): extra \(pooled.subtracting(today))")
            #expect(pooled == today, "\(credentials): missing \(today.subtracting(pooled))")
        }
    }

    @Test func redirectWithinAnOriginStaysInItsSession() async throws {
        let caller = URLSession(configuration: configuration())
        let before = pool.diagnostics
        let echo = try await body(caller, URLRequest(url: servers(1)[0].url("/redirect302/echo")))
        #expect(echo.hasPrefix("GET /echo"))
        #expect(pool.diagnostics.leasesTaken == before.leasesTaken + 1)
    }

    @Test func redirectToAnotherOriginMovesToItsSession() async throws {
        let servers = servers(2)
        let before = pool.diagnostics
        let request = URLRequest(url: servers[0].url("/redirect302/echo"))
        let (bytes, response) = try await URLSession(configuration: configuration()).bytes(for: request)
        for try await _ in bytes {}
        #expect(response.url?.port == Int(servers[1].port))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(pool.diagnostics.leasesTaken == before.leasesTaken + 2)
        let free = try await everyPlaceIsFree()
        #expect(free)
    }

    @Test(arguments: [1, 2]) func redirectLoopEndsAsToday(_ count: Int) async throws {
        let url = servers(count)[0].url("/redirect302/loop")
        let caller = URLSession(configuration: configuration())
        let today = await outcome(caller, url, pooled: false)
        #expect(today == "\(URLError.httpTooManyRedirects.rawValue)")
        let pooled = await outcome(caller, url, pooled: true)
        #expect(pooled == today)
        let free = try await everyPlaceIsFree()
        #expect(free)
    }

    // MARK: Time limits

    /// Foundation enforces no `timeoutIntervalForResource`, and its idle limit
    /// starts again with every redirect. If the first of these expectations
    /// fails, Foundation has begun to enforce the limit, and a redirect to
    /// another origin has to carry over what is left of it.
    @Test func timeLimitsApplyAsTodayAcrossRedirects() async throws {
        let servers = servers(2)
        let configuration = configuration(timeout: 2)
        configuration.timeoutIntervalForResource = 1
        let caller = URLSession(configuration: configuration)
        let expected = [
            "/drip": "ok",
            // Three seconds in all, each hop within the idle limit.
            "/slowredirect302/slowredirect302/slowbody": "ok",
            "/slowredirect302/stall": "\(URLError.timedOut.rawValue)"
        ]
        for (path, result) in expected {
            let repeats = result == "ok" ? 2 : 0
            let today = await outcome(caller, servers[0].url(path), pooled: false, repeats: repeats)
            #expect(today == result, "today \(path)")
            let pooled = await outcome(caller, servers[0].url(path), pooled: true, repeats: repeats)
            #expect(pooled == result, "pool \(path)")
        }
        let free = try await everyPlaceIsFree()
        #expect(free)
    }

    // MARK: Cancellation

    @Test func cancellingBeforeTheStartTakesNoPlace() async throws {
        let url = servers(1)[0].url()
        let caller = URLSession(configuration: configuration())
        let before = pool.diagnostics
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await outcome(caller, url, pooled: true)
        }
        task.cancel()
        let result = await task.value
        #expect(result == "\(URLError.cancelled.rawValue)")
        #expect(pool.diagnostics.leasesTaken == before.leasesTaken)
    }

    /// Cancels at many points of a chain of redirects, while the sessions are
    /// closed as soon as they are idle.
    @Test func cancellingAtAnyPointFreesEachPlaceOnce() async throws {
        let servers = servers(3)
        let caller = URLSession(configuration: configuration())
        let chain = "/" + String(repeating: "redirect302/", count: 6) + "body"
        try await withLimits(.init(maximumIdle: 0, idleLifetime: 0.05, quietPeriod: 0.05)) {
            for step in 0..<150 {
                let task = Task { await outcome(caller, servers[step % 3].url(chain), pooled: true) }
                try await Task.sleep(nanoseconds: UInt64(step) * 200_000)
                task.cancel()
                let result = await task.value
                #expect(["ok", "\(URLError.cancelled.rawValue)"].contains(result))
            }
            let free = try await everyPlaceIsFree()
            #expect(free)
            let closed = try await eventually { pool.diagnostics.sessions == 0 && pool.diagnostics.closing == 0 }
            #expect(closed)
        }
    }
}
#endif
