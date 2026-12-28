// The Windows session pool's bookkeeping and redirect rules. Nothing here
// opens a connection, so it runs on every platform.

import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftCross

final class StreamingSessionPoolTests: XCTestCase {

    private final class Session: Sendable {
        let key: String
        init(_ key: String) { self.key = key }
    }

    /// A pool on a clock that only moves when told to.
    private final class Bench: @unchecked Sendable {
        private let lock = NSLock()
        private var time: TimeInterval = 1_000
        private var work: [(deadline: TimeInterval, run: @Sendable () -> Void)] = []
        private var reported: [(session: Session, closed: @Sendable () -> Void)] = []
        private(set) var pool: StreamingSessionPool<Session>!

        init() {
            pool = StreamingSessionPool(
                clock: { [unowned self] in lock.withLock { time } },
                schedule: { [unowned self] delay, run in
                    lock.withLock { work.append((time + delay, run)) }
                },
                close: { [unowned self] session, closed in
                    lock.withLock { reported.append((session, closed)) }
                }
            )
        }

        /// Sessions the pool asked to close, in order.
        var closed: [String] { lock.withLock { reported.map(\.session.key) } }
        var scheduled: Int { lock.withLock { work.count } }

        func lease(_ key: String) -> StreamingSessionPool<Session>.Lease {
            pool.lease(matching: { $0.key == key }, create: { Session(key) })
        }

        func advance(_ seconds: TimeInterval) {
            let end = lock.withLock { time + seconds }
            while true {
                let next = lock.withLock { () -> (@Sendable () -> Void)? in
                    guard let index = work.indices.min(by: { work[$0].deadline < work[$1].deadline }),
                          work[index].deadline <= end else {
                        time = end
                        return nil
                    }
                    time = max(time, work[index].deadline)
                    return work.remove(at: index).run
                }
                guard let next else { return }
                next()
            }
        }

        func reportClosed() {
            let all = lock.withLock { () -> [@Sendable () -> Void] in
                defer { reported = [] }
                return reported.map(\.closed)
            }
            all.forEach { $0() }
        }
    }

    // MARK: Places

    func testTenRequestsTakeFourFourTwoWithoutWaiting() {
        let bench = Bench()
        let leases = (0..<10).map { _ in bench.lease("a") }
        let counts = Dictionary(grouping: leases) { ObjectIdentifier($0.resource) }.values.map(\.count)
        XCTAssertEqual(counts.sorted(), [2, 4, 4])
        XCTAssertEqual(bench.pool.diagnostics.sessions, 3)
        XCTAssertEqual(bench.pool.diagnostics.peakPlaces, 4)
        leases.forEach { $0.release() }
        XCTAssertEqual(bench.pool.diagnostics.inFlightStreams, 0)
    }

    func testDifferentKeysDoNotShareASession() {
        let bench = Bench()
        let leases = (0..<10).map { bench.lease("\($0)") }
        XCTAssertEqual(bench.pool.diagnostics.sessions, 10)
        leases.forEach { $0.release() }
    }

    func testReleasingTwiceFreesOnePlace() {
        let bench = Bench()
        let first = bench.lease("a")
        let second = bench.lease("a")
        first.release()
        first.release()
        XCTAssertEqual(bench.pool.diagnostics.inFlightStreams, 1)
        XCTAssertEqual(bench.pool.diagnostics.leasesReleased, 1)
        second.release()
        XCTAssertEqual(bench.pool.diagnostics.inFlightStreams, 0)
    }

    func testFullestSessionWithAFreePlaceIsPreferred() {
        let bench = Bench()
        let leases = (0..<8).map { _ in bench.lease("a") }
        // One place left in the first session, three in the second.
        leases[0].release()
        leases[4].release()
        leases[5].release()
        leases[6].release()
        XCTAssertTrue(bench.lease("a").resource === leases[1].resource)
        XCTAssertTrue(bench.lease("a").resource === leases[7].resource)
    }

    func testConcurrentLeasesAreAtomic() {
        let bench = Bench()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in _ = bench.lease("a") }
        XCTAssertEqual(bench.pool.diagnostics.sessions, 25)
        XCTAssertEqual(bench.pool.diagnostics.inFlightStreams, 100)
        XCTAssertEqual(bench.pool.diagnostics.peakPlaces, 4)
    }

    // MARK: Closing

    func testIdleSessionIsClosedAfterItsLifetime() {
        let bench = Bench()
        bench.lease("a").release()
        bench.advance(59)
        XCTAssertEqual(bench.closed, [])
        bench.advance(1)
        XCTAssertEqual(bench.closed, ["a"])
        // Kept alive until it reported that it is closed.
        XCTAssertEqual(bench.pool.diagnostics.sessions, 0)
        XCTAssertEqual(bench.pool.diagnostics.closing, 1)
        bench.reportClosed()
        XCTAssertEqual(bench.pool.diagnostics.closing, 0)
    }

    func testReuseRestartsTheIdleLifetime() {
        let bench = Bench()
        bench.lease("a").release()
        bench.advance(50)
        bench.lease("a").release()
        bench.advance(59)
        XCTAssertEqual(bench.closed, [])
        bench.advance(1)
        XCTAssertEqual(bench.closed, ["a"])
        XCTAssertEqual(bench.pool.diagnostics.opened, 1)
    }

    func testOverTheLimitTheLongestIdleAreClosedAfterTheQuietPeriod() {
        let bench = Bench()
        let leases = (0..<10).map { bench.lease("\($0)") }
        for lease in leases {
            lease.release()
            bench.advance(0.1)
        }
        XCTAssertEqual(bench.pool.diagnostics.idle, 10)
        bench.advance(3.9)
        XCTAssertEqual(bench.closed, [], "nothing closes within 5 s of its last task")
        bench.advance(1)
        XCTAssertEqual(bench.closed, ["0", "1"])
        XCTAssertEqual(bench.pool.diagnostics.idle, 8)
        bench.advance(60)
        XCTAssertEqual(bench.closed.count, 10)
    }

    func testSessionsInUseSurviveEveryLimit() {
        let bench = Bench()
        let streams = (0..<20).map { bench.lease("open \($0)") }
        (0..<20).map { bench.lease("idle \($0)") }.forEach { $0.release() }
        bench.advance(10_000)
        XCTAssertEqual(bench.closed.count, 20)
        XCTAssertTrue(bench.closed.allSatisfy { $0.hasPrefix("idle") })
        XCTAssertEqual(bench.pool.diagnostics.sessions, 20)
        XCTAssertEqual(bench.pool.diagnostics.inFlightStreams, 20)
        streams.forEach { $0.release() }
    }

    func testAClosingSessionIsNotHandedOut() {
        let bench = Bench()
        let first = bench.lease("a")
        first.release()
        bench.advance(60)
        let second = bench.lease("a")
        XCTAssertFalse(second.resource === first.resource)
        XCTAssertEqual(bench.pool.diagnostics.opened, 2)
        second.release()
    }

    func testReleasingALeaseOfAClosedSessionTouchesNoOther() {
        let bench = Bench()
        let old = bench.lease("a")
        old.release()
        bench.advance(60)
        let current = bench.lease("b")
        old.release()
        XCTAssertEqual(bench.pool.diagnostics.inFlightStreams, 1)
        current.release()
    }

    func testRepeatedUseDoesNotPileUpSweeps() {
        let bench = Bench()
        for _ in 0..<1_000 {
            bench.lease("a").release()
            bench.advance(0.01)
        }
        XCTAssertLessThanOrEqual(bench.scheduled, 1)
        bench.advance(200)
        XCTAssertEqual(bench.scheduled, 0)
        XCTAssertEqual(bench.pool.diagnostics.sessions, 0)
    }

    func testLeasingAndClosingConcurrently() {
        let closedInUse = Counter()
        let queue = DispatchQueue(label: "sweeps", attributes: .concurrent)
        let pending = DispatchGroup()
        let pool = StreamingSessionPool<Users>(
            limits: .init(maximumIdle: 0, idleLifetime: 0, quietPeriod: 0),
            clock: { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
            schedule: { _, run in queue.async(group: pending, execute: run) },
            close: { users, closed in
                if users.count.value != 0 { closedInUse.add(1) }
                users.isClosed.add(1)
                closed()
            }
        )
        DispatchQueue.concurrentPerform(iterations: 5_000) { _ in
            let lease = pool.lease(matching: { _ in true }, create: { Users() })
            lease.resource.count.add(1)
            if lease.resource.isClosed.value != 0 { closedInUse.add(1) }
            lease.resource.count.add(-1)
            lease.release()
        }
        pending.wait()
        XCTAssertEqual(closedInUse.value, 0)
        let end = pool.diagnostics
        XCTAssertEqual(end.leasesTaken, 5_000)
        XCTAssertEqual(end.leasesReleased, 5_000)
        XCTAssertEqual(end.inFlightStreams, 0)
        XCTAssertEqual(end.sessions, 0)
        XCTAssertEqual(end.opened, end.closed)
        XCTAssertLessThanOrEqual(end.peakPlaces, 4)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        var value: Int { lock.withLock { total } }
        func add(_ amount: Int) { lock.withLock { total += amount } }
    }

    private final class Users: Sendable {
        let count = Counter()
        let isClosed = Counter()
    }

    // MARK: Origins and redirects

    func testOriginNormalizesCaseAndDefaultPorts() {
        XCTAssertEqual(StreamingOrigin(URL(string: "https://EXAMPLE.com/a")),
                       StreamingOrigin(URL(string: "https://example.com:443/b")))
        XCTAssertNotEqual(StreamingOrigin(URL(string: "http://example.com")),
                          StreamingOrigin(URL(string: "https://example.com")))
        XCTAssertNotEqual(StreamingOrigin(URL(string: "http://example.com:80")),
                          StreamingOrigin(URL(string: "http://example.com:81")))
        XCTAssertTrue(StreamingOrigin(URL(string: "HTTPS://example.com")).isHTTP)
        XCTAssertFalse(StreamingOrigin(URL(string: "ftp://example.com")).isHTTP)
        XCTAssertFalse(StreamingOrigin(URL(string: "data:,x")).isHTTP)
    }

    func testRedirectKeepsHeadersAndDropsTheBody() {
        var proposed = URLRequest(url: URL(string: "https://destination.example")!)
        proposed.httpMethod = "POST"
        proposed.httpBody = Data("secret".utf8)
        proposed.timeoutInterval = 7
        proposed.setValue("Bearer token", forHTTPHeaderField: "Authorization")
        var redirects = StreamingRedirect()
        let next = redirects.request(following: proposed)
        XCTAssertEqual(next.url, proposed.url)
        XCTAssertEqual(next.httpMethod, "POST")
        XCTAssertNil(next.httpBody)
        XCTAssertNil(next.httpBodyStream)
        XCTAssertEqual(next.timeoutInterval, 7)
        XCTAssertEqual(next.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(next.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")

        proposed.setValue("application/json", forHTTPHeaderField: "Content-Type")
        redirects = StreamingRedirect()
        let typed = redirects.request(following: proposed)
        XCTAssertEqual(typed.value(forHTTPHeaderField: "Content-Type"), "application/json")
        var get = typed
        get.httpMethod = "GET"
        XCTAssertEqual(redirects.adjusted(get).value(forHTTPHeaderField: "Content-Type"), "application/json",
                       "the caller's own type stays")
    }

    func testAddedContentTypeEndsWithThePost() {
        var proposed = URLRequest(url: URL(string: "https://destination.example")!)
        proposed.httpMethod = "POST"
        proposed.httpBody = Data("body".utf8)
        var redirects = StreamingRedirect()
        var next = redirects.request(following: redirects.adjusted(proposed))
        // Another 307: still a POST.
        next = redirects.request(following: redirects.adjusted(next))
        XCTAssertEqual(next.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        // A 302: Foundation proposes a GET with the same headers.
        next.httpMethod = "GET"
        XCTAssertNil(redirects.adjusted(next).value(forHTTPHeaderField: "Content-Type"))
    }

    func testRedirectAddsNoCookiesAndLeavesTheCallersConfigurationAlone() {
        let source = URLSessionConfiguration.ephemeral
        source.httpAdditionalHeaders = ["X-Test": "kept"]
        let next = StreamingRedirect.configuration(following: source)
        XCTAssertFalse(next.httpShouldSetCookies)
        XCTAssertTrue(source.httpShouldSetCookies)
        XCTAssertTrue(next.httpCookieStorage === source.httpCookieStorage)
        XCTAssertEqual(next.httpAdditionalHeaders?["X-Test"] as? String, "kept")
    }
}
