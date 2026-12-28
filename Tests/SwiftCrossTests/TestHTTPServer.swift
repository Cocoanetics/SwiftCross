// Loopback HTTP/1.1 keep-alive server for the streaming tests.
// Adapted from SwiftMCP #466, commit 7a7ae93.
#if !os(Android)
import Foundation
#if os(Windows)
import WinSDK
private let streamSocket = SOCK_STREAM
private let sendFlags: Int32 = 0
#elseif canImport(Glibc)
import Glibc
private typealias SOCKET = Int32
private let streamSocket = Int32(SOCK_STREAM.rawValue)
private let sendFlags = Int32(MSG_NOSIGNAL)
private func closesocket(_ socket: SOCKET) { close(socket) }
#else
import Darwin
private typealias SOCKET = Int32
private let streamSocket = SOCK_STREAM
private let sendFlags: Int32 = 0
private func closesocket(_ socket: SOCKET) { close(socket) }
#endif

final class TestHTTPServer: @unchecked Sendable {
    private static let startup: Int32 = {
        #if os(Windows)
        var data = WSADATA()
        return WSAStartup(0x0202, &data)
        #else
        return 0
        #endif
    }()
    let port: UInt16
    private let listener: SOCKET
    /// Where `/redirect…` paths lead. Set before `start()`.
    var redirectPort: UInt16 = 0
    private let lock = NSLock()
    private var receivedPaths: [String] = []

    /// The paths requested so far.
    var paths: [String] { lock.withLock { receivedPaths } }

    init() {
        precondition(Self.startup == 0)
        listener = socket(AF_INET, streamSocket, 0)
        var address = sockaddr_in()
        address.sin_family = numericCast(AF_INET)
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        #if os(Windows)
        var length = Int32(MemoryLayout<sockaddr_in>.size)
        #else
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #endif
        let fd = listener
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(fd, $0, length) == 0)
                precondition(getsockname(fd, $0, &length) == 0)
            }
        }
        precondition(listen(fd, 200) == 0)
        port = UInt16(bigEndian: address.sin_port)
    }

    func start() {
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                #if os(Windows)
                guard connection != INVALID_SOCKET else { return }
                #else
                guard connection >= 0 else { return }
                #endif
                Thread.detachNewThread { self.serve(connection) }
            }
        }
    }

    func url(_ path: String = "/body", host: String = "127.0.0.1") -> URL {
        URL(string: "http://\(host):\(port)\(path)")!
    }

    private func serve(_ connection: SOCKET) {
        defer { closesocket(connection) }
        #if os(Windows)
        let noDelay: Int32 = 1
        _ = withUnsafeBytes(of: noDelay) {
            setsockopt(connection, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY,
                       $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
        }
        #elseif canImport(Darwin)
        var noSignal: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var pending = ""
        while true {
            while let end = pending.range(of: "\r\n\r\n") {
                let head = String(pending[..<end.lowerBound])
                var rest = String(pending[end.upperBound...])
                let length = contentLength(head)
                while rest.utf8.count < length {
                    guard let more = receive(connection) else { return }
                    rest += more
                }
                let body = String(decoding: rest.utf8.prefix(length), as: UTF8.self)
                pending = String(decoding: rest.utf8.dropFirst(length), as: UTF8.self)
                guard answer(connection, head: head, body: body) else { return }
            }
            guard let more = receive(connection) else { return }
            pending += more
        }
    }

    /// - `/body`: a short reply. `/echo`: the request's head and body.
    /// - `/stream`: a heartbeat every 0.1 s until the client goes away.
    /// - `/redirect<status>/<path>`: redirects to `/<path>` at `redirectPort`.
    /// - `/slow…`: any of these a second later. `/stall`: never answers.
    /// - `/drip`: a body that takes 2 s. `/unauthorized`: asks for a password.
    private func answer(_ connection: SOCKET, head: String, body: String) -> Bool {
        var path = String(head.split(separator: " ").dropFirst().first ?? "/")
        lock.withLock { receivedPaths.append(path) }
        if path.hasPrefix("/slow") {
            Thread.sleep(forTimeInterval: 1)
            path = "/" + path.dropFirst("/slow".count)
        }
        if path.hasPrefix("/stall") {
            return receive(connection) != nil
        }
        if path.hasPrefix("/stream") {
            guard send(connection, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                + "Transfer-Encoding: chunked\r\n\r\n3\r\nok\n\r\n") else { return false }
            while send(connection, "3\r\nok\n\r\n") { Thread.sleep(forTimeInterval: 0.1) }
            return false
        }
        if path.hasPrefix("/unauthorized"), !head.contains("Authorization:") {
            return send(connection, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"test\"\r\n"
                + "Content-Length: 6\r\n\r\ndenied")
        }
        if path.hasPrefix("/drip") {
            guard send(connection, "HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n") else { return false }
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.1)
                guard send(connection, ".") else { return false }
            }
            return true
        }
        if path.hasPrefix("/redirect") {
            let parts = path.dropFirst("/redirect".count).split(separator: "/", maxSplits: 1)
            let target = path.hasSuffix("/loop") ? path : "/" + (parts.count > 1 ? parts[1] : "body")
            return send(connection, "HTTP/1.1 \(parts.first ?? "302") Redirect\r\n"
                + "Location: http://127.0.0.1:\(redirectPort)\(target)\r\nContent-Length: 5\r\n\r\nmoved")
        }
        let reply = path.hasPrefix("/echo") ? head + "\r\n\r\n" + body : "ok"
        return send(connection, "HTTP/1.1 200 OK\r\nContent-Length: \(reply.utf8.count)\r\n\r\n\(reply)")
    }

    /// The parts of an `/echo` reply: the request line, each header's name and
    /// value, and the body. Header names ignore case, and values the spaces
    /// around them, as in HTTP.
    static func parts(ofEcho echo: String) -> Set<String> {
        guard let end = echo.range(of: "\r\n\r\n") else { return [] }
        let head = echo[..<end.lowerBound].components(separatedBy: "\r\n")
        let headers = head.dropFirst().map { line in
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return "header \(parts[0].lowercased()) = \(value)"
        }
        return Set(headers + ["request \(head[0])", "body \(echo[end.upperBound...])"])
    }

    private func contentLength(_ head: String) -> Int {
        for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }

    private func receive(_ connection: SOCKET) -> String? {
        var buffer = [CChar](repeating: 0, count: 8192)
        #if os(Windows)
        let count = recv(connection, &buffer, Int32(buffer.count), 0)
        #else
        let count = recv(connection, &buffer, buffer.count, 0)
        #endif
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func send(_ connection: SOCKET, _ text: String) -> Bool {
        let bytes = text.utf8.map { CChar(bitPattern: $0) }
        return bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count {
                let rest = buffer.baseAddress!.advanced(by: offset)
                #if os(Windows)
                let count = WinSDK.send(connection, rest, Int32(buffer.count - offset), sendFlags)
                #elseif canImport(Glibc)
                let count = Glibc.send(connection, rest, buffer.count - offset, sendFlags)
                #else
                let count = Darwin.send(connection, rest, buffer.count - offset, sendFlags)
                #endif
                guard count > 0 else { return false }
                offset += Int(count)
            }
            return true
        }
    }
}
#endif
