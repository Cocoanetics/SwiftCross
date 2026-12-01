import XCTest
@testable import SwiftCross

final class TransactionMetricsTests: XCTestCase {

    // FoundationNetworking exposes neither a public metrics initializer nor
    // an overridable remotePort. Exercise the exact conversion used by the
    // property with fixture values for each Foundation representation.
    func testRemotePortNumberPreservesNumericPorts() {
        #if canImport(FoundationNetworking)
        let ports = ["0", "80", "443", "65535"]
        #else
        let ports = [0, 80, 443, 65535]
        #endif

        let numbers = ports.map {
            URLSessionTaskTransactionMetrics.swiftCrossRemotePortNumber($0)
        }
        XCTAssertEqual(numbers, [0, 80, 443, 65535])
    }

    func testMissingRemotePortNumberIsNil() {
        XCTAssertNil(URLSessionTaskTransactionMetrics.swiftCrossRemotePortNumber(nil))
    }

    #if canImport(FoundationNetworking)
    func testInvalidRemotePortNumberIsNil() {
        for port in ["", "https", "443x", "999999999999999999999999999999"] {
            XCTAssertNil(URLSessionTaskTransactionMetrics.swiftCrossRemotePortNumber(port))
        }
    }
    #endif
}
