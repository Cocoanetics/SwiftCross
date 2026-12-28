//
//  StreamingSessionPool.swift
//  SwiftCross
//
//  The bookkeeping behind the Windows session pool: who has a place in which
//  session, and when a session nobody uses may be closed. It knows nothing
//  about URLSession, so its unit tests run on every platform. Only Windows
//  with Swift older than 6.5 uses it; see `Documentation/WindowsSessionPool.md`.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Hands out places in sessions without ever waiting, and closes sessions that
/// have been idle for a while.
///
/// A session with a place taken is *in use*: it is never closed and counts
/// against no limit. When no matching session has a free place, a new one is
/// opened at once. Only idle sessions are limited.
final class StreamingSessionPool<Resource: AnyObject & Sendable>: @unchecked Sendable {

    struct Limits: Sendable {
        /// curl 8.9.1 keeps four cached connections per running transfer, so a
        /// session with at most four transfers never closes one early.
        var placesPerSession = 4
        /// Idle sessions kept; beyond it the longest-idle are closed first.
        var maximumIdle = 8
        /// Seconds an idle session is kept for reuse.
        var idleLifetime: TimeInterval = 60
        /// Seconds after its last task during which a session is never closed,
        /// even over `maximumIdle`.
        var quietPeriod: TimeInterval = 5
    }

    struct Diagnostics: Sendable {
        /// Sessions that can be handed out, and how many of them are idle.
        var sessions = 0
        var idle = 0
        /// Sessions being closed.
        var closing = 0
        /// Places currently taken.
        var inFlightStreams = 0
        /// Totals since the pool was created.
        var opened = 0
        var closed = 0
        var leasesTaken = 0
        var leasesReleased = 0
        /// Most sessions open at once, and most places taken in one session.
        var peakSessions = 0
        var peakPlaces = 0
    }

    private final class Entry {
        let resource: Resource
        var placesTaken = 0
        var idleSince: TimeInterval = 0

        init(_ resource: Resource) { self.resource = resource }
    }

    /// One place in one session. It is tied to the session itself rather than
    /// to a position in the table, and gives the place back once.
    final class Lease: @unchecked Sendable {
        let resource: Resource
        private let pool: StreamingSessionPool
        /// Protected by the pool's lock; nil once released.
        fileprivate var entry: AnyObject?

        fileprivate init(resource: Resource, entry: AnyObject, pool: StreamingSessionPool) {
            self.resource = resource
            self.entry = entry
            self.pool = pool
        }

        /// Call when the task has completed, not when its headers arrived or
        /// its cancellation was requested. Further calls do nothing.
        func release() { pool.release(self) }
    }

    typealias Clock = @Sendable () -> TimeInterval
    typealias Scheduler = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Void
    /// Closes a session and calls back when it reported that it is closed.
    typealias Closer = @Sendable (_ resource: Resource, _ closed: @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    private let clock: Clock
    private let schedule: Scheduler
    private let close: Closer
    private var currentLimits: Limits
    private var entries: [Entry] = []
    /// Keeps sessions alive until they reported that they are closed.
    private var closing: [ObjectIdentifier: Resource] = [:]
    private var pendingSweep: (id: Int, deadline: TimeInterval)?
    private var sweepCount = 0
    private var totals = Diagnostics()

    init(limits: Limits = Limits(), clock: @escaping Clock, schedule: @escaping Scheduler, close: @escaping Closer) {
        currentLimits = limits
        self.clock = clock
        self.schedule = schedule
        self.close = close
    }

    /// Replaceable so tests can shorten the times.
    var limits: Limits {
        get { lock.withLock { currentLimits } }
        set { lock.withLock { currentLimits = newValue } }
    }

    var diagnostics: Diagnostics {
        lock.withLock {
            var result = totals
            result.sessions = entries.count
            result.idle = entries.filter { $0.placesTaken == 0 }.count
            result.closing = closing.count
            result.inFlightStreams = entries.reduce(0) { $0 + $1.placesTaken }
            return result
        }
    }

    /// Take a place in a matching session, opening one if all are full.
    ///
    /// Prefers the fullest session that has a place left, so that lightly used
    /// sessions run empty and can be closed.
    func lease(matching: (Resource) -> Bool, create: () -> Resource) -> Lease {
        lock.withLock {
            let available = entries.filter {
                $0.placesTaken < currentLimits.placesPerSession && matching($0.resource)
            }
            let entry: Entry
            if let fullest = available.max(by: { $0.placesTaken < $1.placesTaken }) {
                entry = fullest
            } else {
                entry = Entry(create())
                entries.append(entry)
                totals.opened += 1
                totals.peakSessions = max(totals.peakSessions, entries.count)
            }
            entry.placesTaken += 1
            totals.leasesTaken += 1
            totals.peakPlaces = max(totals.peakPlaces, entry.placesTaken)
            return Lease(resource: entry.resource, entry: entry, pool: self)
        }
    }

    private func release(_ lease: Lease) {
        let sweep = lock.withLock { () -> (id: Int, delay: TimeInterval)? in
            guard let entry = lease.entry as? Entry else { return nil }
            lease.entry = nil
            entry.placesTaken -= 1
            totals.leasesReleased += 1
            guard entry.placesTaken == 0 else { return nil }
            let now = clock()
            entry.idleSince = now
            return planSweep(now: now)
        }
        start(sweep)
    }

    /// Close every idle session that is due, then plan the next sweep.
    private func sweep(id: Int) {
        let (due, next) = lock.withLock { () -> ([Resource], (id: Int, delay: TimeInterval)?) in
            // An earlier sweep has replaced this one.
            guard pendingSweep?.id == id else { return ([], nil) }
            pendingSweep = nil
            let now = clock()
            let due = closingTimes().filter { $0.deadline <= now }.map(\.entry)
            // Taking the session out of the table under the lock that grants
            // places means no task can start in a session being closed.
            entries.removeAll { entry in due.contains { $0 === entry } }
            for entry in due { closing[ObjectIdentifier(entry.resource)] = entry.resource }
            totals.closed += due.count
            return (due.map(\.resource), planSweep(now: now))
        }
        for resource in due {
            close(resource) { [self] in
                _ = lock.withLock { closing.removeValue(forKey: ObjectIdentifier(resource)) }
            }
        }
        start(next)
    }

    /// When each idle session is to be closed. Requires the lock.
    private func closingTimes() -> [(entry: Entry, deadline: TimeInterval)] {
        let idle = entries.filter { $0.placesTaken == 0 }.sorted { $0.idleSince < $1.idleSince }
        let excess = idle.count - currentLimits.maximumIdle
        return idle.enumerated().map { index, entry in
            let wait = index < excess
                ? currentLimits.quietPeriod
                : max(currentLimits.idleLifetime, currentLimits.quietPeriod)
            return (entry, entry.idleSince + wait)
        }
    }

    /// Returns a sweep to start unless one is already due early enough.
    /// Requires the lock.
    private func planSweep(now: TimeInterval) -> (id: Int, delay: TimeInterval)? {
        guard let deadline = closingTimes().map(\.deadline).min() else { return nil }
        if let pendingSweep, pendingSweep.deadline <= deadline { return nil }
        sweepCount += 1
        pendingSweep = (sweepCount, deadline)
        return (sweepCount, max(0, deadline - now))
    }

    private func start(_ sweep: (id: Int, delay: TimeInterval)?) {
        guard let sweep else { return }
        schedule(sweep.delay) { [weak self] in self?.sweep(id: sweep.id) }
    }
}

/// Scheme, host and effective port of a URL.
struct StreamingOrigin: Equatable, Sendable {
    let scheme: String?
    let host: String?
    let port: Int?

    init(_ url: URL?) {
        scheme = url?.scheme?.lowercased()
        host = url?.host?.lowercased()
        port = url?.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
    }

    var isHTTP: Bool { (scheme == "http" || scheme == "https") && host != nil }
}

/// Continues a redirect as a new task in another session, sending exactly what
/// swift-corelibs-foundation sends when it follows the redirect itself.
///
/// One value accompanies a request through its chain of redirects.
struct StreamingRedirect {
    /// Foundation's limit, applied across all sessions of one request.
    static let maximumCount = 20

    /// Whether the request carries a content type that Foundation would not
    /// have stored in it.
    private var addedContentType = false

    /// The request Foundation proposed, without a content type added for an
    /// earlier hop if this one is no longer a `POST`.
    ///
    /// Foundation adds the type anew to each `POST` it sends, so it doesn't
    /// survive a change to `GET`. Applies to every redirect, also one that
    /// Foundation follows itself.
    mutating func adjusted(_ proposed: URLRequest) -> URLRequest {
        guard addedContentType, proposed.httpMethod != "POST" else { return proposed }
        addedContentType = false
        var next = proposed
        next.setValue(nil, forHTTPHeaderField: "Content-Type")
        return next
    }

    /// The request Foundation proposed, without its body.
    ///
    /// Foundation follows a redirect without a body, whatever the status code
    /// (`knownBody = .none` in `_HTTPURLProtocol`), but still labels a `POST`
    /// that had one. A new task would send the body to the other server.
    mutating func request(following proposed: URLRequest) -> URLRequest {
        var next = proposed
        let hadBody = proposed.httpBody?.isEmpty == false || proposed.httpBodyStream != nil
        if hadBody, next.httpMethod == "POST", next.value(forHTTPHeaderField: "Content-Type") == nil {
            next.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            addedContentType = true
        }
        next.httpBodyStream = nil
        next.httpBody = nil
        return next
    }

    /// The caller's configuration, except that the new task adds no cookies
    /// from the cookie store: Foundation only does that for the first request.
    /// Cookies the server sets are still stored.
    static func configuration(following source: URLSessionConfiguration) -> URLSessionConfiguration {
        let next = source.copy() as! URLSessionConfiguration
        next.httpShouldSetCookies = false
        return next
    }
}
