//
//  StreamingRedirect.swift
//  SwiftCross
//
//  How `bytes(for:)` continues a redirect as a new task. The Windows session
//  pool needs this for redirects to another origin, and every platform with
//  FoundationNetworking for requests that have a delegate. It has no other
//  dependencies, so its unit tests run on every platform.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
