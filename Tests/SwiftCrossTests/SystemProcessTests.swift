import XCTest
@testable import SwiftCross

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

final class SystemProcessTests: XCTestCase {

    func testProcStatParsesNameContainingSpacesAndParentheses() throws {
        let fixture = "123 (worker (with) spaces) and )) S 42 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 123456 0 0\n"
        let stat = try XCTUnwrap(SystemProcess.ProcStat(fixture))
        XCTAssertEqual(stat.name, "worker (with) spaces) and )")
        XCTAssertEqual(stat.parentProcessID, 42)
        XCTAssertEqual(stat.startTimeTicks, 123456)
    }

    func testProcStatRejectsMissingOrInvalidFields() {
        XCTAssertNil(SystemProcess.ProcStat("123 missing parentheses"))
        XCTAssertNil(SystemProcess.ProcStat("123 (truncated) S 42"))
        XCTAssertNil(SystemProcess.ProcStat("not-a-pid (worker) S 42"))
        XCTAssertNil(SystemProcess.ProcStat("123 (worker) S not-a-parent " + Array(repeating: "0", count: 18).joined(separator: " ")))
        XCTAssertNil(SystemProcess.ProcStat("123 (worker) S 42 " + Array(repeating: "0", count: 17).joined(separator: " ") + " invalid-ticks"))
    }

    func testInvalidProcessIDsReturnNoInformation() {
        for pid: Int32 in [-1, 0] {
            XCTAssertNil(SystemProcess.parentProcessID(of: pid))
            XCTAssertTrue(SystemProcess.childProcessIDs(of: pid).isEmpty)
            XCTAssertNil(SystemProcess.name(of: pid))
            XCTAssertNil(SystemProcess.startDate(of: pid))
        }
    }

    #if os(macOS) || os(Linux) || os(Windows)
    func testCurrentProcessAndParent() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        XCTAssertTrue(SystemProcess.allProcessIDs().contains(pid))
        let parent = try XCTUnwrap(SystemProcess.parentProcessID(of: pid))
        XCTAssertGreaterThan(parent, 0)
        #if !os(Windows)
        XCTAssertEqual(parent, getppid())
        #endif
        XCTAssertTrue(SystemProcess.childProcessIDs(of: parent).contains(pid))
        XCTAssertFalse(try XCTUnwrap(SystemProcess.name(of: pid)).isEmpty)
        let startDate = try XCTUnwrap(SystemProcess.startDate(of: pid))
        XCTAssertGreaterThan(startDate.timeIntervalSince1970, 0)
        XCTAssertLessThanOrEqual(startDate, Date())
    }
    #endif

    #if os(macOS) || os(Linux) || os(Windows)
    func testSpawnedChild() throws {
        let testStart = Date()
        let child = Process()
        #if os(Windows)
        let windowsDirectory = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        child.executableURL = URL(fileURLWithPath: windowsDirectory + "\\System32\\ping.exe")
        child.arguments = ["-n", "60", "127.0.0.1"]
        #else
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        #endif
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        let pid = child.processIdentifier
        let parent = ProcessInfo.processInfo.processIdentifier
        XCTAssertTrue(SystemProcess.allProcessIDs().contains(pid))
        XCTAssertTrue(SystemProcess.childProcessIDs(of: parent).contains(pid))
        XCTAssertEqual(SystemProcess.parentProcessID(of: pid), parent)
        XCTAssertFalse(try XCTUnwrap(SystemProcess.name(of: pid)).isEmpty)
        let startDate = try XCTUnwrap(SystemProcess.startDate(of: pid))
        XCTAssertGreaterThanOrEqual(startDate, testStart.addingTimeInterval(-2))
        XCTAssertLessThanOrEqual(startDate, Date())
    }
    #endif

    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    func testSandboxedApplePlatformsReturnNoInformation() {
        let pid = ProcessInfo.processInfo.processIdentifier
        XCTAssertTrue(SystemProcess.allProcessIDs().isEmpty)
        XCTAssertNil(SystemProcess.parentProcessID(of: pid))
        XCTAssertTrue(SystemProcess.childProcessIDs(of: pid).isEmpty)
        XCTAssertNil(SystemProcess.name(of: pid))
        XCTAssertNil(SystemProcess.startDate(of: pid))
    }
    #endif
}
