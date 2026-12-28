//
//  URLSession+AsyncBytes.swift
//  SwiftCross
//
//  swift-corelibs-foundation (Linux / Windows / Android) keeps its
//  networking in `FoundationNetworking` and does NOT provide Apple's
//  `URLSession.bytes(for:)` / `bytes(from:)` async APIs or the
//  `URLSession.AsyncBytes` sequence. This file supplies a source-compatible
//  implementation on exactly those platforms, so `for try await byte in
//  bytes { … }` and `for try await line in bytes.lines { … }` compile and
//  behave the same everywhere. On Apple platforms the native APIs are used
//  unchanged (this whole file is compiled out there).
//
//  This is a *real* incremental stream, not a buffer-the-whole-body-then-
//  replay shim: a long-lived companion `URLSession` with a data delegate
//  forwards each `didReceive(data:)` chunk into an `AsyncThrowingStream` and resolves the
//  response the moment the headers arrive — so server-sent events and other
//  long-lived streaming responses progress with the network instead of
//  waiting for the body to finish.
//

#if canImport(FoundationNetworking)

import Foundation
import FoundationNetworking

extension URLSession {

    /// A cross-platform stand-in for Apple's `URLSession.AsyncBytes`: an
    /// `AsyncSequence` over the response body's bytes, with a `lines` helper.
    public struct AsyncBytes: AsyncSequence, Sendable {
        public typealias Element = UInt8

        let chunks: AsyncThrowingStream<Data, Error>

        public struct AsyncIterator: AsyncIteratorProtocol {
            var chunkIterator: AsyncThrowingStream<Data, Error>.AsyncIterator
            var current: Data = Data()
            var index: Data.Index = 0

            public mutating func next() async throws -> UInt8? {
                // Pull chunks until one has a byte left to hand out (skips
                // any empty chunks) or the stream ends.
                while index >= current.endIndex {
                    guard let chunk = try await chunkIterator.next() else { return nil }
                    current = chunk
                    index = current.startIndex
                }
                let byte = current[index]
                index = current.index(after: index)
                return byte
            }
        }

        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(chunkIterator: chunks.makeAsyncIterator())
        }

        /// The body split into lines, mirroring Apple's
        /// `URLSession.AsyncBytes.lines`. Both `\n` and `\r\n` terminate a
        /// line, and a trailing newline does not yield an extra empty line.
        public var lines: AsyncLineSequence { AsyncLineSequence(bytes: self) }

        public struct AsyncLineSequence: AsyncSequence, Sendable {
            public typealias Element = String
            let bytes: AsyncBytes

            public struct AsyncIterator: AsyncIteratorProtocol {
                var byteIterator: AsyncBytes.AsyncIterator
                var buffer: [UInt8] = []
                var didEmitTrailing = false

                public mutating func next() async throws -> String? {
                    while let byte = try await byteIterator.next() {
                        if byte == 0x0A { // "\n"
                            if buffer.last == 0x0D { buffer.removeLast() } // "\r\n"
                            let line = String(decoding: buffer, as: UTF8.self)
                            buffer.removeAll(keepingCapacity: true)
                            return line
                        }
                        buffer.append(byte)
                    }
                    // EOF: surface a final line that wasn't newline-terminated.
                    if didEmitTrailing || buffer.isEmpty { return nil }
                    didEmitTrailing = true
                    if buffer.last == 0x0D { buffer.removeLast() }
                    return String(decoding: buffer, as: UTF8.self)
                }
            }

            public func makeAsyncIterator() -> AsyncIterator {
                AsyncIterator(byteIterator: bytes.makeAsyncIterator())
            }
        }
    }

    /// Cross-platform port of Apple's `URLSession.bytes(for:delegate:)`.
    ///
    /// On Windows with Swift 6.1 to 6.4, concurrent requests to a server are
    /// spread over several sessions, and the configuration's
    /// `httpMaximumConnectionsPerHost` applies to each of them, not to all
    /// together.
    public func bytes(for request: URLRequest) async throws -> (AsyncBytes, URLResponse) {
        try await streamingBytes(for: request)
    }

    /// Cross-platform port of Apple's `URLSession.bytes(from:delegate:)`.
    public func bytes(from url: URL) async throws -> (AsyncBytes, URLResponse) {
        try await streamingBytes(for: URLRequest(url: url))
    }

    /// Replace only the URLSession timeouts that swift-corelibs-foundation
    /// can't handle, leaving every other value untouched.
    ///
    /// corelibs computes `Int(timeout) * 1000` for libcurl in
    /// `configureEasyHandle`, so a non-finite timeout (`Int(.infinity)` /
    /// `Int(.nan)` trap with SIGILL) or one large enough to overflow `Int`
    /// crashes. Those — and only those — are clamped to the largest safe
    /// value. Realistic finite timeouts (days, weeks, months, …) pass through
    /// unchanged, so a caller's configured duration is never silently shortened.
    ///
    /// `2^53` is the largest `TimeInterval` that is exactly representable and
    /// still keeps `Int(timeout) * 1000` within `Int`.
    static func swiftCrossSafeTimeout(_ timeout: TimeInterval) -> TimeInterval {
        let maxSafe = TimeInterval(1 << 53)
        return (timeout.isFinite && timeout <= maxSafe) ? timeout : maxSafe
    }

    private func streamingBytes(for request: URLRequest) async throws -> (AsyncBytes, URLResponse) {
        #if os(Windows) && compiler(<6.5)
        // Swift 6.1 to 6.4 bundle curl 8.9.1, whose crash the pool avoids. curl
        // 8.10.0 fixes it (curl/curl@a58b50f), and the Swift 6.5 branch pins
        // 8.20.0, so later toolchains don't use the pool. REMOVE THE POOL when
        // Swift 6.5 is the oldest supported Windows toolchain.
        // See Documentation/WindowsSessionPool.md.
        return try await pooledStreamingBytes(for: request)
        #else
        return try await unpooledStreamingBytes(for: request)
        #endif
    }

    #if os(Windows) && compiler(<6.5)
    /// Stream through a session with at most four running transfers.
    func pooledStreamingBytes(for request: URLRequest) async throws -> (AsyncBytes, URLResponse) {
        let source = configuration
        return try await streamingBytes { chunkContinuation, responseContinuation, box in
            StreamingSessions.startPooled(request, state: StreamState(
                chunkContinuation: chunkContinuation,
                responseContinuation: responseContinuation,
                pooled: PooledStream(configuration: source, box: box)
            ))
        }
    }
    #endif

    /// Stream through the one companion session for this configuration. Where
    /// the pool is used, only tests do so, to compare the two.
    func unpooledStreamingBytes(for request: URLRequest) async throws -> (AsyncBytes, URLResponse) {
        // swift-corelibs URLSession can't attach a data delegate to an
        // existing session (task-level delegates never see body chunks, and
        // `URLSession.shared` has no delegate), so streaming runs on a
        // companion session that carries this session's configuration and a
        // delegate that routes callbacks to the right stream. Companions are
        // long-lived and shared by every caller with an equivalent
        // configuration -- see `StreamingSessions` for why they are never
        // created per request and released.
        let companion = StreamingSessions.companion(for: configuration)
        return try await streamingBytes { chunkContinuation, responseContinuation, box in
            box.set(companion.startStream(
                for: request,
                chunkContinuation: chunkContinuation,
                responseContinuation: responseContinuation
            ))
        }
    }

    private func streamingBytes(
        starting start: (
            AsyncThrowingStream<Data, Error>.Continuation,
            CheckedContinuation<URLResponse, Error>,
            TaskBox
        ) -> Void
    ) async throws -> (AsyncBytes, URLResponse) {
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            let response = try await withCheckedThrowingContinuation {
                (responseContinuation: CheckedContinuation<URLResponse, Error>) in
                start(continuation, responseContinuation, box)
                // Consumer stopped reading (end of body, early break, or its
                // Task was cancelled): cancel the transfer. Per-stream state is
                // dropped when the task reports completion.
                continuation.onTermination = { @Sendable _ in box.cancel() }
            }
            return (AsyncBytes(chunks: chunks), response)
        } onCancel: {
            box.cancel()
        }
    }
}

/// Holds the data task so `@Sendable` cancellation paths can reach it.
/// `@unchecked Sendable`: access is lock-protected and `URLSessionTask.cancel()`
/// is safe from any thread.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func set(_ task: URLSessionDataTask) {
        let cancelNow = lock.withLock { () -> Bool in
            self.task = task
            return cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    #if os(Windows) && compiler(<6.5)
    var isCancelled: Bool { lock.withLock { cancelled } }

    /// Forget the completed task, so that a stream the caller still holds
    /// doesn't keep its session alive.
    func clear() { lock.withLock { task = nil } }

    /// Answer a redirect unless the stream was cancelled.
    ///
    /// Foundation traps when it is told how to continue a task whose
    /// cancellation it has already handled. Answering under the lock puts a
    /// later `cancel()` behind the answer. After an earlier one the answer is
    /// left out, and the cancellation completes the task.
    ///
    /// - Parameter endsTask: The answer ends the task, so a later `cancel()`
    ///   must not reach it. Whoever handles its completion checks `isCancelled`.
    /// - Returns: Whether the redirect was answered.
    func answerRedirect(endsTask: Bool, _ answer: () -> Void) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            if endsTask { task = nil }
            answer()
            return true
        }
    }
    #endif
}

/// The companion sessions that back `bytes(for:)` / `bytes(from:)`.
///
/// They are deliberately reused rather than created per request and released:
/// on swift-corelibs-foundation, deallocating a `URLSession` that still has a
/// pooled TLS connection aborts the process with "_MultiHandle deallocated
/// with non-zero retain count". `_MultiHandle.deinit` calls
/// `curl_multi_cleanup`, libcurl (8.11 and newer) sends the TLS close_notify
/// for each pooled connection, and the socket callbacks it fires turn the
/// unretained pointer back into a strong reference to the handle that is
/// already in `deinit`. See swiftlang/swift-corelibs-foundation#5203 and the
/// pending fix in #5491. No invalidation call avoids it, because invalidation
/// does not close pooled connections.
///
/// So there is one companion per distinct configuration (in practice one or
/// two per process), and all per-stream state lives in the router and is
/// removed when its task completes. Memory is bounded by the number of distinct
/// configurations and the number of streams in flight, not by how many
/// requests a process makes. Cookie, credential and cache storages are matched
/// by identity so streams never share a cookie jar they didn't share before;
/// a caller that builds a brand-new `.ephemeral` configuration (and with it a
/// fresh in-memory cookie store) for every request therefore gets a companion
/// per store, and should keep one configuration instead.
///
/// On Windows, Swift 6.1 to 6.4 don't use these companions but `pool`, which
/// opens more sessions per configuration and closes idle ones.
enum StreamingSessions {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var companions: [StreamingCompanion] = []

    static func companion(for configuration: URLSessionConfiguration) -> StreamingCompanion {
        lock.withLock {
            if let existing = companions.first(where: { $0.matches(configuration) }) {
                return existing
            }
            let created = StreamingCompanion(configuration: configuration)
            companions.append(created)
            return created
        }
    }

    /// Number of companion sessions and of streams currently in flight.
    /// Exposed for tests.
    static var diagnostics: (sessions: Int, inFlightStreams: Int) {
        let all = lock.withLock { companions }
        return (all.count, all.reduce(0) { $0 + $1.inFlightCount })
    }

    #if os(Windows) && compiler(<6.5)
    typealias Pool = StreamingSessionPool<StreamingCompanion>

    private static let poolQueue = DispatchQueue(label: "SwiftCross.StreamingSessionPool")

    /// Closes idle sessions, which is only safe with the curl these toolchains
    /// bundle, 8.9.1. From 8.11 on, releasing a session can abort
    /// (swiftlang/swift-corelibs-foundation#5203).
    static let pool = Pool(
        clock: { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
        schedule: { delay, work in poolQueue.asyncAfter(deadline: .now() + delay, execute: work) },
        close: { companion, closed in
            // Leave the session's own delegate queue before letting go of it.
            companion.close { poolQueue.async(execute: closed) }
        }
    )

    /// Start a request, or the next hop of a redirected one, in the pool.
    fileprivate static func startPooled(_ request: URLRequest, state: StreamState) {
        guard let stream = state.pooled else { return }
        guard !stream.box.isCancelled else {
            // No task yet, so no place was taken.
            state.finish(throwing: URLError(.cancelled))
            return
        }
        let origin = StreamingOrigin(request.url)
        let configuration = stream.configuration
        let lease = pool.lease(
            matching: { $0.origin == origin && $0.matches(configuration) },
            create: { StreamingCompanion(configuration: configuration, origin: origin) }
        )
        stream.origin = origin
        stream.lease = lease
        lease.resource.startPooledStream(for: request, state: state, box: stream.box)
    }
    #endif
}

#if os(Windows) && compiler(<6.5)
/// What a pooled request carries from session to session.
///
/// `@unchecked Sendable`: only the starter and then the delegate queue of the
/// session running the current task use it, never two at a time.
private final class PooledStream: @unchecked Sendable {
    let box: TaskBox
    var configuration: URLSessionConfiguration
    var origin: StreamingOrigin?
    var lease: StreamingSessions.Pool.Lease?
    var redirectCount = 0
    var redirects = StreamingRedirect()
    /// Set while the current task ends only to be continued or failed.
    var redirect: Redirect?

    enum Redirect {
        case follow(URLRequest)
        case fail(URLError)
    }

    init(configuration: URLSessionConfiguration, box: TaskBox) {
        self.configuration = configuration
        self.box = box
    }
}
#endif

/// One long-lived streaming session plus the router that dispatches its
/// delegate callbacks to per-task streams.
final class StreamingCompanion: @unchecked Sendable {
    /// The only origin a pooled session talks to; nil outside the pool.
    let origin: StreamingOrigin?
    private let source: URLSessionConfiguration
    private let session: URLSession
    private let router: StreamingRouter

    init(configuration: URLSessionConfiguration, origin: StreamingOrigin? = nil) {
        self.origin = origin
        // Keep an untouched copy for matching later callers.
        source = configuration.copy() as! URLSessionConfiguration
        // Clamp non-finite / oversized timeouts before they reach
        // corelibs-foundation's libcurl setup (`configureEasyHandle`), where
        // `Int(.infinity)` would trap.
        let safe = configuration.copy() as! URLSessionConfiguration
        safe.timeoutIntervalForRequest = URLSession.swiftCrossSafeTimeout(safe.timeoutIntervalForRequest)
        safe.timeoutIntervalForResource = URLSession.swiftCrossSafeTimeout(safe.timeoutIntervalForResource)
        router = StreamingRouter()
        session = URLSession(configuration: safe, delegate: router, delegateQueue: nil)
    }

    var inFlightCount: Int { router.count }

    func startStream(
        for request: URLRequest,
        chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation,
        responseContinuation: CheckedContinuation<URLResponse, Error>
    ) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        // Register before resuming so no callback can arrive unrouted.
        router.register(task, StreamState(chunkContinuation: chunkContinuation,
                                          responseContinuation: responseContinuation))
        task.resume()
        return task
    }

    #if os(Windows) && compiler(<6.5)
    fileprivate func startPooledStream(for request: URLRequest, state: StreamState, box: TaskBox) {
        let task = session.dataTask(with: request)
        router.register(task, state)
        // Before resuming, so that a redirect finds the task in the box. If the
        // stream was cancelled meanwhile, this cancels the task, which then
        // completes and gives its place back like any other.
        box.set(task)
        task.resume()
    }

    /// Close the session, which must have no tasks.
    func close(completion: @escaping @Sendable () -> Void) {
        router.setInvalidationHandler(completion)
        session.finishTasksAndInvalidate()
    }
    #endif

    /// Whether `other` would configure a session the same way as this one.
    func matches(_ other: URLSessionConfiguration) -> Bool {
        let a = source, b = other
        return a.identifier == b.identifier
            && a.requestCachePolicy == b.requestCachePolicy
            && a.timeoutIntervalForRequest.bitPattern == b.timeoutIntervalForRequest.bitPattern
            && a.timeoutIntervalForResource.bitPattern == b.timeoutIntervalForResource.bitPattern
            && a.networkServiceType == b.networkServiceType
            && a.allowsCellularAccess == b.allowsCellularAccess
            && a.isDiscretionary == b.isDiscretionary
            && a.httpShouldSetCookies == b.httpShouldSetCookies
            && a.httpCookieAcceptPolicy == b.httpCookieAcceptPolicy
            && a.httpMaximumConnectionsPerHost == b.httpMaximumConnectionsPerHost
            && a.httpCookieStorage === b.httpCookieStorage
            && a.urlCredentialStorage === b.urlCredentialStorage
            && a.urlCache === b.urlCache
            && Self.sameClasses(a.protocolClasses, b.protocolClasses)
            && Self.sameDictionary(a.httpAdditionalHeaders, b.httpAdditionalHeaders)
            && Self.sameDictionary(a.connectionProxyDictionary, b.connectionProxyDictionary)
    }

    private static func sameClasses(_ a: [AnyClass]?, _ b: [AnyClass]?) -> Bool {
        (a ?? []).map(ObjectIdentifier.init) == (b ?? []).map(ObjectIdentifier.init)
    }

    private static func sameDictionary(_ a: [AnyHashable: Any]?, _ b: [AnyHashable: Any]?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return NSDictionary(dictionary: a).isEqual(to: b)
        default: return false
        }
    }
}

/// Per-stream continuations, owned by the router until the task completes.
private final class StreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?
    let chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation
    #if os(Windows) && compiler(<6.5)
    /// Nil for a stream outside the pool.
    let pooled: PooledStream?

    init(chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation,
         responseContinuation: CheckedContinuation<URLResponse, Error>,
         pooled: PooledStream? = nil) {
        self.chunkContinuation = chunkContinuation
        self.responseContinuation = responseContinuation
        self.pooled = pooled
    }
    #else

    init(chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation,
         responseContinuation: CheckedContinuation<URLResponse, Error>) {
        self.chunkContinuation = chunkContinuation
        self.responseContinuation = responseContinuation
    }
    #endif

    /// End the stream, and fail the response if it never arrived.
    func finish(throwing error: Error?) {
        if let error {
            takeResponseContinuation()?.resume(throwing: error)
            chunkContinuation.finish(throwing: error)
        } else {
            // Completing without ever delivering headers means the task
            // ended before `didReceive(response:)` fired; surface it as an
            // error so a caller awaiting the response doesn't hang.
            takeResponseContinuation()?.resume(throwing: URLError(.badServerResponse))
            chunkContinuation.finish()
        }
    }

    /// Pop the response continuation atomically so "headers arrived" and
    /// "task finished with an error" can't both try to resume it.
    func takeResponseContinuation() -> CheckedContinuation<URLResponse, Error>? {
        lock.withLock {
            let continuation = responseContinuation
            responseContinuation = nil
            return continuation
        }
    }
}

/// `URLSessionDataDelegate` for a companion session: resolves each stream's
/// response as soon as headers arrive, forwards body chunks into its
/// `AsyncThrowingStream`, and forgets the stream when its task completes.
private final class StreamingRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [Int: StreamState] = [:]

    var count: Int { lock.withLock { streams.count } }

    func register(_ task: URLSessionTask, _ state: StreamState) {
        lock.withLock { streams[task.taskIdentifier] = state }
    }

    private func state(for task: URLSessionTask) -> StreamState? {
        lock.withLock { streams[task.taskIdentifier] }
    }

    #if os(Windows) && compiler(<6.5)
    private var invalidationHandler: (@Sendable () -> Void)?

    func setInvalidationHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { invalidationHandler = handler }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { invalidationHandler = nil }
            return invalidationHandler
        }
        handler?()
    }

    /// Let Foundation follow redirects within an origin. One to another origin
    /// ends this task, and its completion continues in that origin's session.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let stream = state(for: task)?.pooled else {
            completionHandler(request)
            return
        }
        stream.redirectCount += 1
        let request = stream.redirects.adjusted(request)
        let destination = StreamingOrigin(request.url)
        let redirect: PooledStream.Redirect?
        if stream.redirectCount > StreamingRedirect.maximumCount {
            redirect = .fail(URLError(.httpTooManyRedirects))
        } else if destination.isHTTP, destination != stream.origin {
            redirect = .follow(stream.redirects.request(following: request))
        } else {
            redirect = nil
        }
        let answered = stream.box.answerRedirect(endsTask: redirect != nil) {
            completionHandler(redirect == nil ? request : nil)
        }
        if answered { stream.redirect = redirect }
    }

    /// Give the place back, then continue a redirect to another origin.
    /// - Returns: Whether the stream has been taken care of.
    private func completePooled(_ state: StreamState) -> Bool {
        guard let stream = state.pooled else { return false }
        stream.box.clear()
        stream.lease?.release()
        stream.lease = nil
        guard let redirect = stream.redirect else { return false }
        stream.redirect = nil
        switch redirect {
        case .follow(let request):
            stream.configuration = StreamingRedirect.configuration(following: stream.configuration)
            StreamingSessions.startPooled(request, state: state)
        case .fail(let error):
            state.finish(throwing: error)
        }
        return true
    }
    #endif

    /// The stream to deliver to. A redirect response that ends a pooled task is
    /// not for the caller.
    private func receiver(for task: URLSessionTask) -> StreamState? {
        let state = state(for: task)
        #if os(Windows) && compiler(<6.5)
        if state?.pooled?.redirect != nil { return nil }
        #endif
        return state
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        receiver(for: dataTask)?.takeResponseContinuation()?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        receiver(for: dataTask)?.chunkContinuation.yield(data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let state = lock.withLock({ streams.removeValue(forKey: task.taskIdentifier) }) else { return }
        #if os(Windows) && compiler(<6.5)
        if completePooled(state) { return }
        #endif
        state.finish(throwing: error)
    }
}

#endif
