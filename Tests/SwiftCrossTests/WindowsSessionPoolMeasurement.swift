// Compares crashes and lost replies between the pool and today's path, each
// workload in its own process. Off unless SWIFTCROSS_POOL_MEASURE names a
// setting (one, five, redirect, open, close, refuse, early), as it takes about
// 20 minutes. In the last two the caller has a delegate, and today's path is
// Foundation itself with that delegate.
// Process handling adapted from SwiftMCP #466, commit 7a7ae93.
#if os(Windows) && compiler(<6.5)
import Foundation
import FoundationNetworking
import Testing
@testable import SwiftCross

private let setting = ProcessInfo.processInfo.environment["SWIFTCROSS_POOL_MEASURE"]

@Suite("Windows session pool measurement", .enabled(if: setting?.isEmpty == false))
struct WindowsSessionPoolMeasurement {
    private static let childVariable = "SWIFTCROSS_POOL_MEASURE_CHILD"
    private static let processesPerSide = Int(
        ProcessInfo.processInfo.environment["SWIFTCROSS_POOL_MEASURE_PROCESSES"] ?? "") ?? 30
    private static let processLimit: TimeInterval = 90

    @Test("Pool against today's path")
    func measure() async throws {
        let setting = try #require(setting)
        try #require(PoolWorkload.settings.contains(setting), "Unknown setting \(setting)")
        let environment = ProcessInfo.processInfo.environment
        if let side = environment[Self.childVariable] {
            await runChild(setting, pooled: side == "pool")
        }
        for key in ["ImageOS", "ImageVersion", "GITHUB_SHA", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"] {
            report("\(key) \(environment[key] ?? "unknown")")
        }
        // Alternate the order so both workers see both sides.
        let queue = (0..<Self.processesPerSide).flatMap { $0.isMultiple(of: 2) ? ["today", "pool"] : ["pool", "today"] }
        let start = Date()
        let results = try await withThrowingTaskGroup(of: [ProcessResult].self) { group in
            for worker in 0..<2 {
                group.addTask {
                    var results: [ProcessResult] = []
                    for index in stride(from: worker, to: queue.count, by: 2) {
                        guard Date().timeIntervalSince(start) < 21 * 60 else { break }
                        let result = try await launch(side: queue[index], environment: environment)
                        report("process \(index) \(setting) \(result.line)")
                        results.append(result)
                    }
                    return results
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        for side in ["today", "pool"] {
            let own = results.filter { $0.side == side }
            let finished = own.filter(\.finished)
            let attempted = finished.reduce(0) { $0 + $1.counts.attempted }
            let lost = finished.reduce(0) { $0 + $1.counts.lost }
            let share = attempted == 0 ? 0 : Double(lost) / Double(attempted) * 100
            report("SUMMARY \(setting) \(side) processes=\(own.count) crashed=\(own.filter(\.crashed).count)"
                + " deadline=\(own.filter(\.timedOut).count) finished=\(finished.count)"
                + " attempted=\(attempted) lost=\(lost) lostPercent=\(String(format: "%.3f", share))"
                + " otherErrors=\(own.reduce(0) { $0 + $1.counts.other })")
            #expect(own.count == Self.processesPerSide, "\(side): not every process ran")
            #expect(own.allSatisfy { $0.started }, "\(side): a process never reached the workload")
        }
        let pool = results.filter { $0.side == "pool" }
        #expect(pool.allSatisfy { $0.finished }, "a pool process crashed or did not finish")
        #expect(pool.allSatisfy { $0.counts.other == 0 }, "the pool caused errors other than lost replies")
    }

    private func launch(side: String, environment: [String: String]) async throws -> ProcessResult {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--testing-library", "swift-testing", "--filter", "\(Self.self)"]
        process.environment = environment.merging([
            Self.childVariable: side, "SWIFT_BACKTRACE": "enable=no"
        ]) { _, new in new }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let start = Date()
        var timedOut = false
        while process.isRunning {
            if !timedOut, Date().timeIntervalSince(start) > Self.processLimit {
                timedOut = true
                process.terminate()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try output.close()
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        let result = ProcessResult(side: side, status: process.terminationStatus, timedOut: timedOut, output: text)
        // The burst lines are only needed where a process did not finish.
        report("CHILD \(side)\n" + text.split(separator: "\n").filter {
            $0.contains("POOLMEASURE") && (!result.finished || !$0.contains(" counts "))
        }.joined(separator: "\n"))
        return result
    }

    private func runChild(_ setting: String, pooled: Bool) async -> Never {
        report("started")
        let servers = (0..<5).map { _ in TestHTTPServer() }
        for (index, server) in servers.enumerated() { server.redirectPort = servers[(index + 1) % 5].port }
        servers.forEach { $0.start() }
        let workload = PoolWorkload(setting: setting, pooled: pooled, servers: servers)
        await workload.run()
        try? await Task.sleep(nanoseconds: 500_000_000)
        let pool = StreamingSessions.pool.diagnostics
        report("pool opened=\(pool.opened) closed=\(pool.closed) closing=\(pool.closing) peakSessions=\(pool.peakSessions)"
            + " peakPlaces=\(pool.peakPlaces) leases=\(pool.leasesTaken)/\(pool.leasesReleased)")
        if pool.inFlightStreams != 0 || pool.leasesTaken != pool.leasesReleased { report("problem places not released") }
        if pool.peakPlaces > 4 { report("problem more than four places in a session") }
        if pooled, setting == "close", pool.closed < workload.rounds || pool.closing != 0 {
            report("problem sessions not closed")
        }
        report("finished")
        // Skips releasing the caller's sessions, which is not what is measured.
        withExtendedLifetime(workload) { exit(0) }
    }
}

private func report(_ text: String) {
    FileHandle.standardOutput.write(Data("POOLMEASURE \(text)\n".utf8))
}

private struct ProcessResult: Sendable {
    let side: String
    let status: Int32
    let timedOut: Bool
    let started: Bool
    let finished: Bool
    /// The last counts the process logged, so a crashed one has some too.
    let counts: Counts
    var crashed: Bool { !timedOut && !finished }

    init(side: String, status: Int32, timedOut: Bool, output: String) {
        self.side = side
        self.status = status
        self.timedOut = timedOut
        started = output.contains("POOLMEASURE started")
        finished = status == 0 && output.contains("POOLMEASURE finished")
        var counts = Counts()
        for line in output.split(whereSeparator: \.isNewline) {
            if line.contains("POOLMEASURE problem") { counts.other += 1 }
            guard let range = line.range(of: "POOLMEASURE counts ") else { continue }
            let numbers = line[range.upperBound...].split(separator: " ").compactMap { Int($0) }
            guard numbers.count == 4, numbers[0] >= counts.attempted else { continue }
            counts = Counts(attempted: numbers[0], answered: numbers[1], lost: numbers[2], other: numbers[3])
        }
        self.counts = counts
    }

    var line: String {
        "\(side) exit=0x\(String(UInt32(bitPattern: status), radix: 16)) crashed=\(crashed) deadline=\(timedOut)"
        + " attempted=\(counts.attempted) answered=\(counts.answered) lost=\(counts.lost) other=\(counts.other)"
    }
}

private struct Counts: Sendable {
    var attempted = 0
    var answered = 0
    /// Requests that got no reply within the time limit (Cocoanetics/SwiftMCP#471).
    var lost = 0
    var other = 0
}

private final class PoolWorkload: @unchecked Sendable {
    static let settings = ["one", "five", "redirect", "open", "close", "refuse", "early"]

    let rounds: Int
    private let setting: String
    private let pooled: Bool
    private let servers: [TestHTTPServer]
    private let sessions: [URLSession]
    /// Today's path for "refuse" and "early".
    private let plainClients: [ObjectIdentifier: PlainClient]
    private let lock = NSLock()
    private var counts = Counts()

    init(setting: String, pooled: Bool, servers: [TestHTTPServer]) {
        self.setting = setting
        self.pooled = pooled
        self.servers = servers
        // #11's figures: 60 bursts, and 6 beside open streams.
        rounds = setting == "open" ? 6 : setting == "close" ? 20 : 60
        sessions = (0..<8).map { _ in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = setting == "open" || setting == "close" ? 2 : 6
            configuration.httpMaximumConnectionsPerHost = 0
            return URLSession(configuration: configuration)
        }
        let delegated = !pooled && ["refuse", "early"].contains(setting)
        plainClients = Dictionary(uniqueKeysWithValues: (delegated ? sessions : []).map {
            (ObjectIdentifier($0), PlainClient($0.configuration))
        })
        if setting == "close" {
            StreamingSessions.pool.limits = .init(maximumIdle: 0, idleLifetime: 0.25, quietPeriod: 0.25)
        }
    }

    func run() async {
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await self.work(session) } }
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let pool = StreamingSessions.pool.diagnostics
            if pool.inFlightStreams == 0, setting != "close" || pool.sessions + pool.closing == 0 { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func stream(_ session: URLSession, _ url: URL) async throws -> URLSession.AsyncBytes {
        let request = URLRequest(url: url)
        return pooled
            ? try await session.chainedStreamingBytes(for: request).0
            : try await session.unpooledStreamingBytes(for: request).0
    }

    /// Returns once the task has completed, as the caller's delegate sees it.
    private func delegatedReply(_ session: URLSession, _ url: URL, limit: Int?) async throws -> DelegatedReply {
        if let plain = plainClients[ObjectIdentifier(session)] { return try await plain.reply(url, limit: limit) }
        let delegate = RefusingDelegate()
        let (bytes, response) = try await session.bytes(from: url, delegate: delegate)
        var body = Data()
        if limit != 0 {
            for try await byte in bytes {
                body.append(byte)
                if body.count == limit { break }
            }
        }
        bytes.task.cancel()
        for await _ in delegate.completion {}
        return DelegatedReply(status: (response as? HTTPURLResponse)?.statusCode, body: body)
    }

    private func work(_ session: URLSession) async {
        var readers: [Task<Void, Never>] = []
        for _ in 0..<(setting == "open" ? 4 : 0) {
            do {
                let opened = try await stream(session, servers[0].url("/stream"))
                readers.append(Task {
                    do { for try await _ in opened {} } catch {}
                    if !Task.isCancelled { report("problem open stream ended early") }
                })
            } catch {
                // A lost reply here costs the round an open stream.
                report("open stream failed \((error as NSError).code)")
            }
        }
        for _ in 0..<rounds {
            await withTaskGroup(of: Void.self) { group in
                for request in 0..<10 { group.addTask { await self.send(session, request) } }
            }
            // After every burst, so a process that crashes later has figures.
            let now = lock.withLock { counts }
            report("counts \(now.attempted) \(now.answered) \(now.lost) \(now.other)")
            // Long enough for every session to go quiet and be closed.
            if setting == "close" { try? await Task.sleep(nanoseconds: 700_000_000) }
        }
        readers.forEach { $0.cancel() }
        for reader in readers { await reader.value }
    }

    private func send(_ session: URLSession, _ index: Int) async {
        // Closing uses two servers, so that sessions with four cached
        // connections are among those closed.
        let serverCount = ["one": 1, "open": 1, "close": 2][setting] ?? servers.count
        let server = servers[index % serverCount]
        let paths = ["redirect": "/redirect302/body", "refuse": "/redirect302/body", "early": "/stream"]
        let url = server.url(paths[setting] ?? "/body")
        lock.withLock { counts.attempted += 1 }
        do {
            let answered: Bool
            switch setting {
            case "refuse":
                let reply = try await delegatedReply(session, url, limit: nil)
                answered = reply == DelegatedReply(status: 302, body: Data("moved".utf8))
            case "early":
                // Half of them end after the headers, half within the body.
                let limit = index.isMultiple(of: 2) ? 0 : 5
                let reply = try await delegatedReply(session, url, limit: limit)
                answered = reply == DelegatedReply(status: 200, body: Data("ok\nok\n".utf8.prefix(limit)))
            default:
                var body = Data()
                for try await byte in try await stream(session, url) { body.append(byte) }
                answered = body == Data("ok".utf8)
            }
            if !answered { report("wrong reply") }
            lock.withLock { if answered { counts.answered += 1 } else { counts.other += 1 } }
        } catch {
            let code = (error as NSError).code
            let lost = code == URLError.timedOut.rawValue
            if !lost { report("error \(code)") }
            lock.withLock { if lost { counts.lost += 1 } else { counts.other += 1 } }
        }
    }
}

private struct DelegatedReply: Equatable, Sendable {
    var status: Int?
    var body = Data()
}

private final class RefusingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Ends when the task has completed.
    let completion: AsyncStream<Never>
    private let continuation: AsyncStream<Never>.Continuation

    override init() { (completion, continuation) = AsyncStream.makeStream() }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation.finish()
    }
}

/// The same requests as data tasks of one plain session with a delegate.
private final class PlainClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Pending {
        let limit: Int?
        var reply = DelegatedReply()
        var isEnded = false
        let continuation: CheckedContinuation<DelegatedReply, Error>
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var session: URLSession!

    init(_ configuration: URLSessionConfiguration) {
        super.init()
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func reply(_ url: URL, limit: Int?) async throws -> DelegatedReply {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: url)
            lock.withLock { pending[task.taskIdentifier] = Pending(limit: limit, continuation: continuation) }
            task.resume()
        }
    }

    private func update(_ task: URLSessionTask, _ change: (inout DelegatedReply) -> Void) {
        let ends = lock.withLock { () -> Bool in
            guard var entry = pending[task.taskIdentifier], !entry.isEnded else { return false }
            change(&entry.reply)
            if let limit = entry.limit, entry.reply.body.count >= limit {
                entry.reply.body = entry.reply.body.prefix(limit)
                entry.isEnded = true
            }
            pending[task.taskIdentifier] = entry
            return entry.isEnded
        }
        if ends { task.cancel() }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        update(dataTask) { $0.status = (response as? HTTPURLResponse)?.statusCode }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        update(dataTask) { $0.body.append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error, !entry.isEnded {
            entry.continuation.resume(throwing: error)
        } else {
            entry.continuation.resume(returning: entry.reply)
        }
    }
}
#endif
