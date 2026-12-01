import XCTest
import SwiftCross

final class HostnameResolutionTests: XCTestCase {

    func testLocalhostResolvesToLoopback() {
        let addresses = ProcessInfo.processInfo.resolveAddresses(host: "localhost")
        XCTAssertFalse(addresses.isEmpty)
        XCTAssertTrue(addresses.contains { $0.hasPrefix("127.") || $0 == "::1" })
    }

    func testIPv4Family() {
        let addresses = ProcessInfo.processInfo.resolveAddresses(host: "localhost", family: .ipv4)
        XCTAssertFalse(addresses.isEmpty)
        XCTAssertTrue(addresses.allSatisfy { $0.hasPrefix("127.") })
    }

    func testIPv6Family() {
        // A numeric address avoids depending on the runner's IPv6 localhost
        // entry or a configured IPv6 interface.
        XCTAssertEqual(ProcessInfo.processInfo.resolveAddresses(host: "::1", family: .ipv6), ["::1"])
        XCTAssertTrue(ProcessInfo.processInfo.resolveAddresses(host: "127.0.0.1", family: .ipv6).isEmpty)
    }

    func testInvalidHostnameReturnsNoAddresses() {
        // Spaces cannot occur in a DNS name; no external DNS service is needed.
        XCTAssertTrue(ProcessInfo.processInfo.resolveAddresses(host: "invalid host name.invalid").isEmpty)
    }

    func testEmptyAndNullContainingHostnamesReturnNoAddresses() {
        XCTAssertTrue(ProcessInfo.processInfo.resolveAddresses(host: "").isEmpty)
        XCTAssertTrue(ProcessInfo.processInfo.resolveAddresses(host: "localhost\0.invalid").isEmpty)
    }
}
