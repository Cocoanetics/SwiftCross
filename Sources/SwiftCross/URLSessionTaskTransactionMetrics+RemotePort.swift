//
//  URLSessionTaskTransactionMetrics+RemotePort.swift
//  SwiftCross
//
//  Apple Foundation exposes the remote port as `Int?`, while
//  swift-corelibs-foundation exposes it as `String?`.
//

import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension URLSessionTaskTransactionMetrics {

    /// The remote port as an integer, or `nil` if no port was recorded or
    /// the recorded value cannot be represented as an `Int`.
    public var remotePortNumber: Int? {
        Self.swiftCrossRemotePortNumber(remotePort)
    }

    #if canImport(FoundationNetworking)
    internal static func swiftCrossRemotePortNumber(_ port: String?) -> Int? {
        port.flatMap(Int.init)
    }
    #else
    internal static func swiftCrossRemotePortNumber(_ port: Int?) -> Int? {
        port
    }
    #endif
}
