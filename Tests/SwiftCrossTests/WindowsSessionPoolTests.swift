#if os(Windows)
import Foundation
import FoundationNetworking
import Testing
@testable import SwiftCross

@Suite(.serialized)
struct WindowsSessionPoolTests {
    private func session(headers: [String: String] = [:]) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = headers
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 10
        config.httpMaximumConnectionsPerHost = 0
        return URLSession(configuration: config)
    }

    @Test func openStreamsKeepAllTenReservationsUntilCancellationCompletes() async throws {
        let server = WindowsPoolHTTPServer()
        server.start()
        let caller = session()
        let before = StreamingSessions.pool.diagnostics
        var held: [URLSession.AsyncBytes] = []
        for _ in 0..<10 {
            let (bytes, _) = try await caller.bytes(from: server.url("/stream"))
            held.append(bytes)
        }
        let during = StreamingSessions.pool.diagnostics
        #expect(during.sessions == before.sessions + 3)
        #expect(during.inFlightStreams == before.inFlightStreams + 10)
        // Each stream has delivered headers and one chunk but has no EOF.
        let readers = held.map { bytes in
            Task {
                do { for try await _ in bytes {} } catch {}
            }
        }
        readers.forEach { $0.cancel() }
        for reader in readers { await reader.value }
        let deadline = Date().addingTimeInterval(5)
        while StreamingSessions.pool.diagnostics.inFlightStreams > before.inFlightStreams, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(StreamingSessions.pool.diagnostics.inFlightStreams == before.inFlightStreams)
        // Completed slots are reused; cancelled sessions stay retained.
        let (bytes, _) = try await caller.bytes(from: server.url())
        for try await _ in bytes {}
        #expect(StreamingSessions.pool.diagnostics.sessions == during.sessions)
    }

    @Test func crossOriginRedirectUsesDestinationPoolAndStripsCredentials() async throws {
        let source = WindowsPoolHTTPServer()
        let destination = WindowsPoolHTTPServer()
        source.redirectPort = destination.port
        source.start()
        destination.start()
        let caller = session(headers: ["Authorization": "Bearer config-secret",
                                       "Cookie": "config=secret", "X-Test": "preserved"])
        let before = StreamingSessions.pool.diagnostics.sessions
        var request = URLRequest(url: source.url("/redirect-headers"))
        request.setValue("Bearer request-secret", forHTTPHeaderField: "Authorization")
        request.setValue("request=secret", forHTTPHeaderField: "Cookie")
        let (bytes, response) = try await caller.bytes(for: request)
        var data: [UInt8] = []
        for try await byte in bytes { data.append(byte) }
        let headers = String(decoding: data, as: UTF8.self).lowercased()
        #expect(response.url?.port == Int(destination.port))
        #expect(!headers.contains("secret"))
        #expect(headers.contains("x-test: preserved"))
        #expect(StreamingSessions.pool.diagnostics.sessions == before + 2)
    }

    @Test func sameOriginRedirectKeepsCredentials() async throws {
        let server = WindowsPoolHTTPServer()
        server.redirectPort = server.port
        server.start()
        let caller = session(headers: ["Authorization": "Bearer retained"])
        let (bytes, _) = try await caller.bytes(from: server.url("/redirect-headers"))
        var data: [UInt8] = []
        for try await byte in bytes { data.append(byte) }
        #expect(String(decoding: data, as: UTF8.self).contains("Bearer retained"))
    }

    @Test func crossOriginRedirectLoopHasFiniteLimit() async throws {
        let first = WindowsPoolHTTPServer()
        let second = WindowsPoolHTTPServer()
        first.redirectPort = second.port
        second.redirectPort = first.port
        first.start()
        second.start()
        do {
            _ = try await session().bytes(from: first.url("/loop"))
            Issue.record("Redirect loop unexpectedly succeeded")
        } catch {
            #expect((error as NSError).code == URLError.httpTooManyRedirects.rawValue)
        }
    }

    @Test func cancellationBeforeHeadersDoesNotLeakReservation() async throws {
        let server = WindowsPoolHTTPServer()
        server.start()
        let caller = session()
        let before = StreamingSessions.pool.diagnostics.inFlightStreams
        let request = Task {
            try await caller.bytes(from: server.url("/delayedheaders"))
        }
        let startedDeadline = Date().addingTimeInterval(2)
        while StreamingSessions.pool.diagnostics.inFlightStreams == before, Date() < startedDeadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(StreamingSessions.pool.diagnostics.inFlightStreams == before + 1)
        request.cancel()
        _ = try? await request.value
        let deadline = Date().addingTimeInterval(5)
        while StreamingSessions.pool.diagnostics.inFlightStreams > before, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(StreamingSessions.pool.diagnostics.inFlightStreams == before)
    }
}
#endif
