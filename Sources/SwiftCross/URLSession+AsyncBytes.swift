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

    // Internal switch is solely for the draft's baseline measurement. Public
    // entry points always use the platform default.
    func streamingBytes(
        for request: URLRequest, pooled: Bool = StreamingSessions.poolByDefault
    ) async throws -> (AsyncBytes, URLResponse) {
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()

        // swift-corelibs URLSession can't attach a data delegate to an
        // existing session (task-level delegates never see body chunks, and
        // `URLSession.shared` has no delegate), so streaming runs on a
        // companion session that carries this session's configuration and a
        // delegate that routes callbacks to the right stream. Companions are
        // long-lived and shared by every caller with an equivalent
        // configuration -- see `StreamingSessions` for why they are never
        // created per request and released.
        let source = configuration
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            let response = try await withCheckedThrowingContinuation {
                (responseContinuation: CheckedContinuation<URLResponse, Error>) in
                let state = StreamState(chunkContinuation: continuation,
                                        responseContinuation: responseContinuation,
                                        configuration: source, box: box, pooled: pooled)
                StreamingSessions.start(request, state: state)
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
/// Windows additionally partitions companions by origin and reserves at most
/// four tasks per companion (curl 8.9.1's connection cache close-order fault).
/// Other platforms keep one companion per configuration. Pool size follows
/// peak concurrency per configuration and origin; sessions are never evicted.
/// Per-stream state is removed only when its task completes.
/// Cookie, credential and cache storages are matched
/// by identity so streams never share a cookie jar they didn't share before;
/// a caller that builds a brand-new `.ephemeral` configuration (and with it a
/// fresh in-memory cookie store) for every request therefore gets a companion
/// per store, and should keep one configuration instead.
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

    #if os(Windows)
    static let poolByDefault = true
    #else
    static let poolByDefault = false
    #endif

    static let pool = StreamingSessionPool<StreamingCompanion>()

    fileprivate static func start(_ request: URLRequest, state: StreamState) {
        guard state.pooled else {
            companion(for: state.configuration).start(request, state: state, completion: {})
            return
        }
        let origin = StreamingOrigin(request.url)
        let reservation = pool.reserve(matching: {
            $0.origin == origin && $0.matches(state.configuration)
        }, create: {
            StreamingCompanion(configuration: state.configuration, origin: origin)
        })
        reservation.resource.start(request, state: state, completion: { reservation.complete() })
    }

    /// Number of companion sessions and of streams currently in flight.
    /// Exposed for tests.
    static var diagnostics: (sessions: Int, inFlightStreams: Int) {
        #if os(Windows)
        return pool.diagnostics
        #else
        let all = lock.withLock { companions }
        return (all.count, all.reduce(0) { $0 + $1.inFlightCount })
        #endif
    }
}

/// One long-lived streaming session plus the router that dispatches its
/// delegate callbacks to per-task streams.
final class StreamingCompanion: @unchecked Sendable {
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

    fileprivate func start(_ request: URLRequest, state: StreamState,
                           completion: @escaping @Sendable () -> Void) {
        let task = session.dataTask(with: request)
        router.register(task, state, completion: completion)
        state.box.set(task)
        task.resume()
    }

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
    var configuration: URLSessionConfiguration
    let box: TaskBox
    let pooled: Bool
    // Accessed on a serial delegate queue, before handoff to the next task.
    var redirect: URLRequest?
    var redirectCount = 0
    var redirectError: Error?

    init(chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation,
         responseContinuation: CheckedContinuation<URLResponse, Error>,
         configuration: URLSessionConfiguration, box: TaskBox, pooled: Bool) {
        self.pooled = pooled
        self.configuration = configuration
        self.box = box
        self.chunkContinuation = chunkContinuation
        self.responseContinuation = responseContinuation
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
    private struct Transfer {
        let state: StreamState
        let completion: @Sendable () -> Void
    }
    private var streams: [Int: Transfer] = [:]

    var count: Int { lock.withLock { streams.count } }

    func register(_ task: URLSessionTask, _ state: StreamState,
                  completion: @escaping @Sendable () -> Void) {
        lock.withLock { streams[task.taskIdentifier] = Transfer(state: state, completion: completion) }
    }

    private func state(for task: URLSessionTask) -> StreamState? {
        lock.withLock { streams[task.taskIdentifier]?.state }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let state = state(for: task) else { completionHandler(nil); return }
        guard state.pooled else { completionHandler(request); return }
        state.redirectCount += 1
        guard state.redirectCount <= 20 else {
            state.redirectError = URLError(.httpTooManyRedirects)
            completionHandler(nil)
            task.cancel()
            return
        }
        guard StreamingOrigin(task.currentRequest?.url) != StreamingOrigin(request.url) else {
            completionHandler(request)
            return
        }
        let (next, config) = StreamingRedirect.withoutSourceCredentials(request, configuration: state.configuration)
        state.configuration = config
        state.redirect = next
        // Reject automatic following. Completion frees the old reservation
        // before starting on the destination origin's session.
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let state = state(for: dataTask), state.redirect == nil, state.redirectError == nil {
            state.takeResponseContinuation()?.resume(returning: response)
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        if let state = state(for: dataTask), state.redirect == nil, state.redirectError == nil {
            state.chunkContinuation.yield(data)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let transfer = lock.withLock({ streams.removeValue(forKey: task.taskIdentifier) }) else { return }
        transfer.completion()
        let state = transfer.state
        if let redirect = state.redirect {
            state.redirect = nil
            StreamingSessions.start(redirect, state: state)
            return
        }
        if let error = state.redirectError ?? error {
            state.takeResponseContinuation()?.resume(throwing: error)
            state.chunkContinuation.finish(throwing: error)
        } else {
            // Completing without ever delivering headers means the task
            // ended before `didReceive(response:)` fired; surface it as an
            // error so a caller awaiting the response doesn't hang.
            state.takeResponseContinuation()?.resume(throwing: URLError(.badServerResponse))
            state.chunkContinuation.finish()
        }
    }
}

#endif
