import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftCross

final class StreamingSessionPoolTests: XCTestCase {
    private struct Resource: Sendable, Equatable {
        let id = UUID()
        let configuration: Int
        let origin: StreamingOrigin
    }

    func testTenRequestsReserveFourFourTwoWithoutWaiting() {
        let pool = StreamingSessionPool<Resource>()
        let origin = StreamingOrigin(URL(string: "https://example.com/a"))
        let reservations = (0..<10).map { _ in
            pool.reserve(matching: { $0.configuration == 1 && $0.origin == origin },
                         create: { Resource(configuration: 1, origin: origin) })
        }
        let counts = Dictionary(grouping: reservations, by: { $0.resource.id }).values.map(\.count).sorted()
        XCTAssertEqual(counts, [2, 4, 4])
        XCTAssertEqual(pool.diagnostics.inFlightStreams, 10)
        // Merely retaining an open stream does not release its reservation.
        XCTAssertEqual(pool.diagnostics.sessions, 3)
        reservations.forEach { $0.complete(); $0.complete() }
        XCTAssertEqual(pool.diagnostics.inFlightStreams, 0)
        let next = pool.reserve(matching: { $0.origin == origin }, create: { fatalError("must reuse") })
        XCTAssertEqual(pool.diagnostics.sessions, 3)
        next.complete()
    }

    func testOriginsAndConfigurationsDoNotShare() {
        let pool = StreamingSessionPool<Resource>()
        var reservations: [StreamingSessionPool<Resource>.Reservation] = []
        for config in 0..<2 {
            for port in 8000..<8005 {
                let origin = StreamingOrigin(URL(string: "http://localhost:\(port)/"))
                reservations.append(pool.reserve(
                    matching: { $0.configuration == config && $0.origin == origin },
                    create: { Resource(configuration: config, origin: origin) }))
            }
        }
        XCTAssertEqual(pool.diagnostics.sessions, 10)
        reservations.forEach { $0.complete() }
    }

    func testOriginNormalizesCaseAndDefaultPorts() {
        XCTAssertEqual(StreamingOrigin(URL(string: "https://EXAMPLE.com/a")),
                       StreamingOrigin(URL(string: "https://example.com:443/b")))
        XCTAssertNotEqual(StreamingOrigin(URL(string: "http://example.com")),
                          StreamingOrigin(URL(string: "https://example.com")))
        XCTAssertNotEqual(StreamingOrigin(URL(string: "http://example.com:80")),
                          StreamingOrigin(URL(string: "http://example.com:81")))
    }

    func testRedirectStripsRequestAndConfigurationCredentialsWithoutMutatingSource() {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["aUtHoRiZaTiOn": "secret", "Cookie": "secret",
                                        "Proxy-Authorization": "secret", "X-Test": "keep"]
        var request = URLRequest(url: URL(string: "https://destination.example")!)
        request.setValue("secret", forHTTPHeaderField: "Authorization")
        request.setValue("secret", forHTTPHeaderField: "Cookie")
        request.setValue("keep", forHTTPHeaderField: "X-Test")
        let (next, target) = StreamingRedirect.withoutSourceCredentials(request, configuration: config)
        XCTAssertNil(next.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(next.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(next.value(forHTTPHeaderField: "X-Test"), "keep")
        XCTAssertEqual(target.httpAdditionalHeaders?.count, 1)
        XCTAssertEqual(config.httpAdditionalHeaders?.count, 4)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "secret")
        XCTAssertTrue(target.httpCookieStorage === config.httpCookieStorage)
        XCTAssertTrue(target.urlCredentialStorage === config.urlCredentialStorage)
    }

    func testConcurrentReservationsAreAtomic() {
        let pool = StreamingSessionPool<Resource>()
        let origin = StreamingOrigin(URL(string: "https://example.com"))
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            _ = pool.reserve(matching: { $0.origin == origin },
                             create: { Resource(configuration: 0, origin: origin) })
        }
        XCTAssertEqual(pool.diagnostics.sessions, 25)
        XCTAssertEqual(pool.diagnostics.inFlightStreams, 100)
    }
}
