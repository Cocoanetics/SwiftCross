// Lifecycle tests for the companion URLSession behind the AsyncBytes shim.
//
// Streams must not create a URLSession per request: on swift-corelibs-
// foundation, releasing a session with a pooled TLS connection aborts with
// "_MultiHandle deallocated with non-zero retain count" (libcurl's TLS
// shutdown re-enters _MultiHandle during its deinit; see
// swiftlang/swift-corelibs-foundation#5203). These tests run many real
// streams against a loopback keep-alive HTTP server and check that they all
// share one session and that no per-stream state is left behind, so memory
// stays bounded however many requests a process makes.
#if canImport(FoundationNetworking) && canImport(Glibc)

import XCTest
import Foundation
import FoundationNetworking
import Glibc
@testable import SwiftCross

final class AsyncBytesSessionLifecycleTests: XCTestCase {

    func testManyCompleteStreamsLeaveNothingBehind() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }
        let url = URL(string: "http://127.0.0.1:\(server.port)/body")!
        let sessionsBefore = StreamingSessions.diagnostics.sessions

        for _ in 0..<50 {
            let (bytes, response) = try await URLSession.shared.bytes(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            var lines: [String] = []
            for try await line in bytes.lines { lines.append(line) }
            XCTAssertEqual(lines, ["hello", "world"])
        }
        try await assertNoStreamsInFlight()
        // All 50 requests went through URLSession.shared's configuration.
        XCTAssertLessThanOrEqual(StreamingSessions.diagnostics.sessions, sessionsBefore + 1)
    }

    func testManyStreamsAbandonedMidBodyLeaveNothingBehind() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }
        let url = URL(string: "http://127.0.0.1:\(server.port)/stream")!

        for _ in 0..<50 {
            let (bytes, _) = try await URLSession.shared.bytes(from: url)
            // Read one SSE-style line of a response that never ends, then
            // stop: the consumer walking away must cancel and release.
            for try await line in bytes.lines {
                XCTAssertEqual(line, "data: tick")
                break
            }
        }
        try await assertNoStreamsInFlight()
    }

    func testEquivalentConfigurationsShareOneCompanionSession() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }
        let url = URL(string: "http://127.0.0.1:\(server.port)/body")!
        let before = StreamingSessions.diagnostics.sessions

        for _ in 0..<20 {
            // A fresh caller session per request (a common pattern) must not
            // add a companion per request either.
            let configuration = URLSessionConfiguration.default
            configuration.httpAdditionalHeaders = ["X-SwiftCross-Test": "shared"]
            let caller = URLSession(configuration: configuration)
            let (bytes, _) = try await caller.bytes(from: url)
            for try await _ in bytes {}
        }
        XCTAssertEqual(StreamingSessions.diagnostics.sessions, before + 1)

        let other = URLSessionConfiguration.default
        other.httpAdditionalHeaders = ["X-SwiftCross-Test": "different"]
        let (bytes, _) = try await URLSession(configuration: other).bytes(from: url)
        for try await _ in bytes {}
        XCTAssertEqual(StreamingSessions.diagnostics.sessions, before + 2)
        try await assertNoStreamsInFlight()
    }

    /// The crash itself needs TLS, which the loopback server doesn't speak.
    /// Set SWIFTCROSS_TLS_TEST_URL (e.g. https://www.apple.com) to run many
    /// streams against a real HTTPS endpoint.
    func testManyHTTPSStreamsDoNotCrash() async throws {
        guard let raw = ProcessInfo.processInfo.environment["SWIFTCROSS_TLS_TEST_URL"],
              let url = URL(string: raw) else {
            throw XCTSkip("SWIFTCROSS_TLS_TEST_URL not set")
        }
        for _ in 0..<30 {
            let configuration = URLSessionConfiguration.default
            let (bytes, _) = try await URLSession(configuration: configuration).bytes(from: url)
            for try await _ in bytes {}
        }
        try await assertNoStreamsInFlight()
    }

    private func assertNoStreamsInFlight(file: StaticString = #filePath, line: UInt = #line) async throws {
        // Cancellation completes asynchronously on corelibs' queues.
        let deadline = Date().addingTimeInterval(10)
        while StreamingSessions.diagnostics.inFlightStreams > 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(StreamingSessions.diagnostics.inFlightStreams, 0,
                       "per-stream state must be dropped once a stream ends", file: file, line: line)
    }
}

/// Minimal HTTP/1.1 keep-alive server on 127.0.0.1 for the tests above.
/// `/body` answers with a short Content-Length body and keeps the connection
/// open for reuse; `/stream` sends an endless chunked SSE-style body.
private final class LoopbackHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var clientFDs: [Int32] = []

    init() throws {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        listenFD = fd
        port = UInt16(bigEndian: actual.sin_port)
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    func stop() {
        lock.withLock {
            stopped = true
            clientFDs.forEach { shutdown($0, Int32(SHUT_RDWR)) }
        }
        shutdown(listenFD, Int32(SHUT_RDWR))
        close(listenFD)
    }

    private func acceptLoop() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            let isStopped = lock.withLock { () -> Bool in
                if !stopped { clientFDs.append(fd) }
                return stopped
            }
            if isStopped { close(fd); return }
            Thread.detachNewThread { [self] in serve(fd) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var pending = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return }
            pending.append(contentsOf: buffer[0..<n])
            // Answer every complete request head in the buffer (keep-alive).
            while let end = headerEnd(pending) {
                let head = String(decoding: pending[0..<end], as: UTF8.self)
                pending.removeFirst(end + 4)
                if head.hasPrefix("GET /stream") {
                    guard send(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n") else { return }
                    let chunk = "data: tick\n\n"
                    let framed = String(chunk.utf8.count, radix: 16) + "\r\n" + chunk + "\r\n"
                    while send(fd, framed) { usleep(5_000) }
                    return
                } else {
                    let body = "hello\nworld\n"
                    guard send(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)") else { return }
                }
            }
        }
    }

    private func headerEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i
        }
        return nil
    }

    private func send(_ fd: Int32, _ string: String) -> Bool {
        let data = Array(string.utf8)
        var offset = 0
        while offset < data.count {
            let n = data[offset...].withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

#endif
