import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Atomic, non-waiting reservations. Resources stay alive because destroying
/// a corelibs session with cached TLS sockets can itself crash (#5203).
final class StreamingSessionPool<Resource: Sendable>: @unchecked Sendable {
    private struct Entry {
        let resource: Resource
        var active: Int
    }
    private let lock = NSLock()
    private var entries: [Entry] = []

    final class Reservation: @unchecked Sendable {
        let resource: Resource
        private let lock = NSLock()
        private var completion: (@Sendable () -> Void)?

        init(resource: Resource, completion: @escaping @Sendable () -> Void) {
            self.resource = resource
            self.completion = completion
        }

        /// Called at task completion, never at headers or cancellation request.
        func complete() {
            let action = lock.withLock {
                let action = completion
                completion = nil
                return action
            }
            action?()
        }
    }

    func reserve(matching: (Resource) -> Bool, create: () -> Resource) -> Reservation {
        lock.withLock {
            let index: Int
            if let available = entries.firstIndex(where: { $0.active < 4 && matching($0.resource) }) {
                index = available
                entries[index].active += 1
            } else {
                index = entries.count
                entries.append(Entry(resource: create(), active: 1))
            }
            return Reservation(resource: entries[index].resource) { [self] in
                lock.withLock { entries[index].active -= 1 }
            }
        }
    }

    var diagnostics: (sessions: Int, inFlightStreams: Int) {
        lock.withLock { (entries.count, entries.reduce(0) { $0 + $1.active }) }
    }
}

/// Scheme, host and effective port define an origin; paths do not.
struct StreamingOrigin: Equatable, Sendable {
    let scheme: String?
    let host: String?
    let port: Int?

    init(_ url: URL?) {
        scheme = url?.scheme?.lowercased()
        host = url?.host?.lowercased()
        port = url?.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
    }
}


// New redirect tasks must not reapply credentials from the source configuration.
enum StreamingRedirect {
    static func withoutSourceCredentials(
        _ request: URLRequest, configuration: URLSessionConfiguration
    ) -> (URLRequest, URLSessionConfiguration) {
        var next = request
        let config = configuration.copy() as! URLSessionConfiguration
        let sensitive = ["authorization", "proxy-authorization", "cookie", "cookie2"]
        for name in sensitive { next.setValue(nil, forHTTPHeaderField: name) }
        config.httpAdditionalHeaders = config.httpAdditionalHeaders?.filter {
            !sensitive.contains(String(describing: $0.key).lowercased())
        }
        return (next, config)
    }
}
