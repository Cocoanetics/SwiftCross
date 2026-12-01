//
//  ProcessInfo+ResolveAddresses.swift
//  SwiftCross
//
//  Hide the libc / Winsock differences behind one hostname resolver.
//

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(WinSDK)
import WinSDK
#endif

extension ProcessInfo {

    /// The IP address family to include when resolving a hostname.
    public enum AddressFamily: Sendable {
        case any
        case ipv4
        case ipv6
    }

    /// Resolves `host` to numeric IP addresses in the order returned by the OS.
    ///
    /// This is a synchronous lookup using the system resolver. Duplicate
    /// addresses are preserved. Returns `[]` for invalid input, lookup failures,
    /// or platforms without a system resolver.
    public func resolveAddresses(host: String, family: AddressFamily = .any) -> [String] {
        guard !host.isEmpty, !host.utf8.contains(0) else { return [] }

        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl) || canImport(Android) || os(Windows)
        #if os(Windows)
        var wsaData = WSADATA()
        guard WSAStartup(0x0202, &wsaData) == 0 else { return [] }
        defer { WSACleanup() }
        #endif

        var hints = addrinfo()
        switch family {
        case .any: hints.ai_family = AF_UNSPEC
        case .ipv4: hints.ai_family = AF_INET
        case .ipv6: hints.ai_family = AF_INET6
        }
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif

        var first: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &first)
        defer { if let first { freeaddrinfo(first) } }
        guard status == 0 else { return [] }

        var addresses: [String] = []
        var cursor = first
        while let entry = cursor {
            let info = entry.pointee
            cursor = info.ai_next
            guard info.ai_family == AF_INET || info.ai_family == AF_INET6,
                  let address = info.ai_addr else { continue }

            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(address, numericCast(info.ai_addrlen),
                                     &buffer, numericCast(buffer.count), nil, 0, NI_NUMERICHOST)
            guard result == 0,
                  let numeric = String(cString: buffer, encoding: .utf8), !numeric.isEmpty else { continue }
            addresses.append(numeric)
        }
        return addresses
        #else
        return []
        #endif
    }
}
