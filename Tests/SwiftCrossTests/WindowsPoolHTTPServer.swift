// Adapted from SwiftMCP #466, commit 7a7ae93, startCloseOrderServer.
// Kept separate from socket tracing: this measurement needs only crash/reply counts.
#if os(Windows)
import Foundation
import WinSDK

final class WindowsPoolHTTPServer: @unchecked Sendable {
    private static let startup: Int32 = {
        var data = WSADATA()
        return WSAStartup(0x0202, &data)
    }()
    let port: UInt16
    private let listener: SOCKET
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

    // Configure all redirect ports before starting, then never mutate them.
    func start() {
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                guard connection != INVALID_SOCKET else { return }
                Thread.detachNewThread { self.answer(connection) }
            }
        }
    }

    func url(_ path: String = "/body") -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    private func answer(_ connection: SOCKET) {
        defer { closesocket(connection) }
        let noDelay: Int32 = 1
        _ = withUnsafeBytes(of: noDelay) {
            setsockopt(connection, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY,
                       $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
        }
        var pending = ""
        var buffer = [CChar](repeating: 0, count: 8192)
        while true {
            let count = recv(connection, &buffer, Int32(buffer.count), 0)
            guard count > 0 else { return }
            pending += String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            while let end = pending.range(of: "\r\n\r\n") {
                let head = String(pending[..<end.lowerBound])
                pending.removeSubrange(..<end.upperBound)
                if head.hasPrefix("GET /delayedheaders") { Thread.sleep(forTimeInterval: 1) }
                if head.hasPrefix("GET /stream") {
                    guard sendAll(connection, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nok\n\r\n") else { return }
                    // Heartbeats keep the idle timeout from ending the stream.
                    // No terminal chunk: only cancellation ends this response.
                    while sendAll(connection, "3\r\nok\n\r\n") { Thread.sleep(forTimeInterval: 0.1) }
                    return
                }
                if head.hasPrefix("GET /redirect") || head.hasPrefix("GET /loop") {
                    let path = head.hasPrefix("GET /loop") ? "/loop" : head.hasPrefix("GET /redirect-headers") ? "/headers" : "/body"
                    guard sendAll(connection, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(redirectPort)\(path)\r\nContent-Length: 0\r\n\r\n") else { return }
                } else {
                    let body = head.hasPrefix("GET /headers") ? head : "ok"
                    guard sendAll(connection, "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)") else { return }
                }
            }
        }
    }

    private func sendAll(_ socket: SOCKET, _ text: String) -> Bool {
        let bytes = text.utf8.map { CChar(bitPattern: $0) }
        return bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = send(socket, buffer.baseAddress!.advanced(by: offset), Int32(buffer.count - offset), 0)
                guard count > 0 else { return false }
                offset += Int(count)
            }
            return true
        }
    }
}
#endif
