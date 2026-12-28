// Prototype measurement only. Process launching/retention adapted from SwiftMCP
// #466, commit 7a7ae93. No socket hooks or external endpoints are involved.
#if os(Windows)
import Foundation
import FoundationNetworking
import Testing
import WinSDK
@testable import SwiftCross

@Suite("Windows session pool measurement")
struct WindowsSessionPoolMeasurement {
    private static let childVariable = "SWIFTCROSS_POOL_MEASUREMENT"
    private static let settings = ["single", "five", "redirect", "open"].flatMap { scenario in
        ["baseline-\(scenario)", "pool-\(scenario)"]
    }

    @Test("Thirty processes per setting; crashes and lost replies are separate")
    func measure() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let setting = environment[Self.childVariable] {
            await runChild(setting)
        }
        for key in ["ImageOS", "ImageVersion", "GITHUB_SHA", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"] {
            poolReport("\(key) \(environment[key] ?? "unknown")")
        }
        poolReport("system \(ProcessInfo.processInfo.operatingSystemVersionString)")
        try reportBundledCurlVersion()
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
                        guard Date().timeIntervalSince(start) < 22 * 60 else { break }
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
            #expect(own.allSatisfy { $0.started }, "A process never entered the workload")
            #expect(own.allSatisfy { $0.crashed || $0.finished }, "A non-crashing process did not finish")
        }
    }

    /// Ask the loaded FoundationNetworking DLL for its linked curl version,
    /// not the unrelated curl.exe supplied by the runner's operating system.
    private func reportBundledCurlVersion() throws {
        let module = "FoundationNetworking.dll".withCString(encodedAs: UTF16.self) { GetModuleHandleW($0) }
        let loaded = try #require(module, "FoundationNetworking.dll is not loaded")
        var path = [WCHAR](repeating: 0, count: 32768)
        let length = GetModuleFileNameW(loaded, &path, DWORD(path.count))
        try #require(length > 0 && length < path.count, "Cannot locate loaded FoundationNetworking.dll")
        let url = URL(fileURLWithPath: String(decoding: path.prefix(Int(length)), as: UTF16.self))
        poolReport("FoundationNetworking DLL \(url.path)")
        if let symbol = GetProcAddress(loaded, "CFURLSessionCurlVersionString") {
            // CFURLSessionInterface.h: char *CFURLSessionCurlVersionString(void).
            typealias CurlVersion = @convention(c) () -> UnsafePointer<CChar>?
            let getVersion = unsafeBitCast(symbol, to: CurlVersion.self)
            if let pointer = getVersion() {
                let version = String(cString: pointer)
                poolReport("bundled curl runtime version \(version)")
                let identifier = version.split(separator: " ").first
                #expect(identifier == "libcurl/8.9.1", "Unexpected linked curl version")
                return
            }
        }
        // The Windows DLL can internalize the C entry points. curl_version_info
        // still needs its null-terminated LIBCURL_VERSION literal; unlike the
        // assembled curl_version() output, that literal exists in the image.
        let binary = try Data(contentsOf: url)
        let hasVersion = binary.range(of: Data("8.9.1\0".utf8)) != nil
        let hasCurl = binary.range(of: Data("libcurl".utf8)) != nil
        poolReport("curl version evidence: embedded 8.9.1 literal=\(hasVersion), libcurl marker=\(hasCurl); runtime entry point unavailable")
        // Record an identification failure, but still collect all samples so
        // that version reporting cannot discard the requested comparison.
        #expect(hasVersion && hasCurl, "Loaded DLL did not identify expected curl 8.9.1")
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
        let servers = (0..<5).map { _ in WindowsPoolHTTPServer() }
        for index in servers.indices {
            servers[index].redirectPort = servers[(index + 1) % servers.count].port
        }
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

    init(setting: String, servers: [WindowsPoolHTTPServer]) {
        self.setting = setting
        self.servers = servers
        pooled = setting.hasPrefix("pool-")
        sessions = (0..<8).map { _ in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 6
            // Open streams must outlive the parent's 60-second child limit.
            config.timeoutIntervalForResource = setting.hasSuffix("-open") ? 120 : 10
            config.httpMaximumConnectionsPerHost = 0
            return URLSession(configuration: config)
        }
    }

    func run() async {
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask { await self.runWorker(session) }
            }
        }
        let counts = lock.withLock { (answered, failures) }
        poolReport("totals answered=\(counts.0) failed=\(counts.1) expected=4800")
        if counts.0 + counts.1 != 4800 { poolReport("otherError incomplete workload") }
    }

    private func runWorker(_ session: URLSession) async {
        var held: [URLSession.AsyncBytes] = []
        if setting.hasSuffix("-open") {
            do {
                for _ in 0..<4 {
                    let (bytes, _) = try await session.streamingBytes(for: URLRequest(url: servers[0].url("/stream")), pooled: pooled)
                    held.append(bytes)
                }
            } catch { record(error) }
        }
        for round in 0..<60 {
            await withTaskGroup(of: Void.self) { group in
                for request in 0..<10 {
                    group.addTask {
                        let multiple = self.setting.hasSuffix("-five") || self.setting.hasSuffix("-redirect")
                        let server = self.servers[multiple ? request % 5 : 0]
                        let path = self.setting.hasSuffix("-redirect") ? "/redirect" : "/body"
                        do {
                            let (bytes, response) = try await session.streamingBytes(
                                for: URLRequest(url: server.url(path)), pooled: self.pooled)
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
                            self.record(error)
                        }
                    }
                }
            }
            poolReport("round \(round) completed 10 attempts")
        }
        // Cancel the open streams by abandoning their iterators; retain them
        // through all finite bursts so reservations cannot be reused early.
        withExtendedLifetime(held) {}
    }

    private func record(_ error: Error) {
        let code = (error as NSError).code
        poolReport("failed \(code)")
        if code != -1001 { poolReport("otherError \(code)") }
    }
}
#endif
