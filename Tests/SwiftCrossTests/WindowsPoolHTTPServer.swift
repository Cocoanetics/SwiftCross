// Loopback HTTP/1.1 keep-alive server for the Windows session pool tests.
// Adapted from SwiftMCP #466, commit 7a7ae93.
#if os(Windows) && compiler(<6.5)
import Foundation
import WinSDK

final class WindowsPoolHTTPServer: @unchecked Sendable {
    private static let startup: Int32 = {
        var data = WSADATA()
        return WSAStartup(0x0202, &data)
    }()
    let port: UInt16
    private let listener: SOCKET
    /// Where `/redirect…` paths lead. Set before `start()`.
    var redirectPort: UInt16 = 0

    init() {
        precondition(Self.startup == 0)
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        var length = Int32(MemoryLayout<sockaddr_in>.size)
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
                guard connection != INVALID_SOCKET else { return }
                Thread.detachNewThread { self.serve(connection) }
            }
        }
    }

    func url(_ path: String = "/body", host: String = "127.0.0.1") -> URL {
        URL(string: "http://\(host):\(port)\(path)")!
    }

    private func serve(_ connection: SOCKET) {
        defer { closesocket(connection) }
        let noDelay: Int32 = 1
        _ = withUnsafeBytes(of: noDelay) {
            setsockopt(connection, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY,
                       $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
        }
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
    /// - `/drip`: a body that takes 2 s.
    private func answer(_ connection: SOCKET, head: String, body: String) -> Bool {
        var path = String(head.split(separator: " ").dropFirst().first ?? "/")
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

    private func contentLength(_ head: String) -> Int {
        for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }

    private func receive(_ connection: SOCKET) -> String? {
        var buffer = [CChar](repeating: 0, count: 8192)
        let count = recv(connection, &buffer, Int32(buffer.count), 0)
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func send(_ connection: SOCKET, _ text: String) -> Bool {
        let bytes = text.utf8.map { CChar(bitPattern: $0) }
        return bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = WinSDK.send(connection, buffer.baseAddress!.advanced(by: offset),
                                        Int32(buffer.count - offset), 0)
                guard count > 0 else { return false }
                offset += Int(count)
            }
            return true
        }
    }
}
#endif
