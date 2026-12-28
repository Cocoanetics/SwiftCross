// Prototype measurement only. Process launching/retention adapted from SwiftMCP
// #466, commit 7a7ae93. No socket hooks or external endpoints are involved.
#if os(Windows)
import Foundation
import FoundationNetworking
import Testing
@testable import SwiftCross

@Suite("Windows session pool measurement")
struct WindowsSessionPoolMeasurement {
    private static let childVariable = "SWIFTCROSS_POOL_MEASUREMENT"
    private static let settings = ["baseline-open", "pool-open"]

    @Test("Thirty processes per mode with open streams and six finite bursts")
    func measure() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let setting = environment[Self.childVariable] {
            await runChild(setting)
        }
        for key in ["ImageOS", "ImageVersion", "GITHUB_SHA", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"] {
            poolReport("\(key) \(environment[key] ?? "unknown")")
        }
        poolReport("system \(ProcessInfo.processInfo.operatingSystemVersionString)")
        poolReport("curl 8.9.1: version Swift 6.4.2 is built with; runtime unidentified")
        let queue = (0..<30).flatMap { index in
            index.isMultiple(of: 2) ? Self.settings : Array(Self.settings.reversed())
        }
        let start = Date()
        // Alternate ordering across repetitions so both workers see both modes.
        let results = try await withThrowingTaskGroup(of: [PoolProcessResult].self) { group in
            for worker in 0..<2 {
                group.addTask {
                    var results: [PoolProcessResult] = []
                    for index in stride(from: worker, to: queue.count, by: 2) {
                        guard Date().timeIntervalSince(start) < 24 * 60 else { break }
                        let setting = queue[index]
                        let result = try await launch(setting, environment: environment)
                        poolReport("process \(index) \(setting) \(result.line)")
                        results.append(result)
                    }
                    return results
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        for setting in Self.settings {
            let own = results.filter { $0.setting == setting }
            poolReport("SUMMARY \(setting) processes=\(own.count)"
                + " crashed=\(own.filter(\.crashed).count)"
                + " lostReplies=\(own.filter(\.lostReply).count)"
                + " timedOut=\(own.filter(\.timedOut).count)"
                + " incomplete=\(own.filter { !$0.finished }.count)"
                + " otherErrors=\(own.filter(\.otherError).count)")
            #expect(own.count == 30, "Incomplete process count")
            #expect(!own.contains { $0.timedOut }, "Open-stream workload exceeded its process deadline")
            #expect(own.allSatisfy { $0.started }, "A process never entered the workload")
            #expect(own.allSatisfy { $0.crashed || $0.finished || $0.timedOut }, "A process has no classified outcome")
        }
    }

    private func launch(_ setting: String, environment: [String: String]) async throws -> PoolProcessResult {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--testing-library", "swift-testing", "--filter", "\(Self.self)"]
        process.environment = environment.merging([
            Self.childVariable: setting, "SWIFT_BACKTRACE": "enable=no"
        ]) { _, new in new }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let start = Date()
        var timedOut = false
        while process.isRunning {
            if !timedOut, Date().timeIntervalSince(start) > 60 {
                timedOut = true
                process.terminate()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try output.close()
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        // Preserve all child evidence in the CI log before removing its temp file.
        poolReport("CHILD \(setting) exit=\(process.terminationStatus)\n\(text)")
        return PoolProcessResult(setting: setting, status: process.terminationStatus,
                                 timedOut: timedOut, output: text)
    }

    private func runChild(_ setting: String) async -> Never {
        poolReport("started \(setting)")
        let servers = [WindowsPoolHTTPServer()]
        servers.forEach { $0.start() }
        let workload = PoolWorkload(setting: setting, servers: servers)
        // Keep caller sessions and servers alive right through exit, as in #466.
        _ = Unmanaged.passRetained(workload)
        await workload.run()
        try? await Task.sleep(nanoseconds: 500_000_000)
        poolReport("finished")
        exit(0)
    }
}

private func poolReport(_ text: String) {
    FileHandle.standardOutput.write(Data("POOLMEASURE \(text)\n".utf8))
}

private struct PoolProcessResult: Sendable {
    let setting: String
    let status: Int32
    let timedOut: Bool
    let output: String
    var started: Bool { output.contains("POOLMEASURE started") }
    var finished: Bool { output.contains("POOLMEASURE finished") }
    var crashed: Bool { !timedOut && status != 0 }
    var lostReply: Bool { output.contains("POOLMEASURE failed -1001") }
    var otherError: Bool { output.contains("POOLMEASURE otherError") }
    var line: String {
        "exit=\(UInt32(bitPattern: status)) crashed=\(crashed) lostReply=\(lostReply)"
        + " timeout=\(timedOut) finished=\(finished)"
    }
}

private final class PoolWorkload: @unchecked Sendable {
    let setting: String
    let servers: [WindowsPoolHTTPServer]
    let sessions: [URLSession]
    let pooled: Bool
    private let lock = NSLock()
    private var answered = 0
    private var failures = 0
    private var heartbeatBytes = 0
    private let rounds = 6

    init(setting: String, servers: [WindowsPoolHTTPServer]) {
        self.setting = setting
        self.servers = servers
        pooled = setting.hasPrefix("pool-")
        sessions = (0..<8).map { _ in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 2
            // Open streams must outlive the parent's 60-second child limit.
            config.timeoutIntervalForResource = 120
            config.httpMaximumConnectionsPerHost = 0
            return URLSession(configuration: config)
        }
    }

    func run() async {
        await withTaskGroup(of: Void.self) { group in
            for (worker, session) in sessions.enumerated() {
                group.addTask { await self.runWorker(session, worker: worker) }
            }
        }
        let completionDeadline = Date().addingTimeInterval(5)
        while pooled && StreamingSessions.pool.diagnostics.inFlightStreams > 0 && Date() < completionDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let diagnostics = StreamingSessions.pool.diagnostics
        poolReport("after-cancellation poolSessions=\(diagnostics.sessions) poolInFlight=\(diagnostics.inFlightStreams)")
        if pooled && diagnostics.inFlightStreams != 0 { poolReport("otherError reservations not released") }
        let counts = lock.withLock { (answered, failures) }
        let expected = sessions.count * rounds * 10
        poolReport("totals answered=\(counts.0) failed=\(counts.1) expected=\(expected)")
        if counts.0 + counts.1 != expected { poolReport("otherError incomplete workload") }
        poolReport("heartbeatBytes \(lock.withLock { heartbeatBytes })")
    }

    private func runWorker(_ session: URLSession, worker: Int) async {
        let started = Date()
        var readers: [Task<Void, Never>] = []
        for stream in 0..<4 {
            do {
                let (bytes, _) = try await session.streamingBytes(
                    for: URLRequest(url: servers[0].url("/stream"), timeoutInterval: 2), pooled: pooled)
                readers.append(Task {
                    do {
                        for try await _ in bytes {
                            self.lock.withLock { self.heartbeatBytes += 1 }
                        }
                        if !Task.isCancelled { poolReport("otherError stream ended before cancellation") }
                    } catch {
                        if !Task.isCancelled {
                            self.record(error, phase: "stream-body")
                            poolReport("otherError stream failed before cancellation")
                        }
                    }
                })
                poolReport("worker \(worker) stream \(stream) opened elapsed=\(Date().timeIntervalSince(started))")
            } catch { record(error, phase: "stream-headers") }
        }
        poolReport("worker \(worker) streams-ready count=\(readers.count)")
        if readers.count != 4 { poolReport("otherError missing open streams") }
        for round in 0..<rounds {
            let roundStart = Date()
            await withTaskGroup(of: Void.self) { group in
                for request in 0..<10 {
                    group.addTask {
                        var phase = "finite-headers"
                        let requestStart = Date()
                        do {
                            let (bytes, response) = try await session.streamingBytes(
                                for: URLRequest(url: self.servers[0].url(), timeoutInterval: 2), pooled: self.pooled)
                            phase = "finite-body"
                            var body: [UInt8] = []
                            for try await byte in bytes { body.append(byte) }
                            if (response as? HTTPURLResponse)?.statusCode != 200 || body != Array("ok".utf8) {
                                poolReport("otherError bad reply")
                                self.lock.withLock { self.failures += 1 }
                            } else {
                                self.lock.withLock { self.answered += 1 }
                            }
                        } catch {
                            self.lock.withLock { self.failures += 1 }
                            self.record(error, phase: phase)
                            poolReport("worker \(worker) round \(round) request \(request) failed elapsed=\(Date().timeIntervalSince(requestStart))")
                        }
                    }
                }
            }
            let diagnostics = StreamingSessions.pool.diagnostics
            poolReport("worker \(worker) round \(round) completed 10 attempts"
                + " elapsed=\(Date().timeIntervalSince(roundStart))"
                + " poolSessions=\(diagnostics.sessions) poolInFlight=\(diagnostics.inFlightStreams)")
        }
        poolReport("worker \(worker) finite-finished elapsed=\(Date().timeIntervalSince(started))")
        readers.forEach { $0.cancel() }
        for reader in readers { await reader.value }
        poolReport("worker \(worker) streams-cancelled elapsed=\(Date().timeIntervalSince(started))")
    }

    private func record(_ error: Error, phase: String) {
        let code = (error as NSError).code
        poolReport("failed \(code) phase=\(phase)")
        if code != -1001 { poolReport("otherError \(code)") }
    }
}
#endif
