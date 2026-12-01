//
//  SystemProcess.swift
//  SwiftCross
//
//  Process inspection through libproc on macOS, /proc on Linux and Android,
//  and Toolhelp32 / GetProcessTimes on Windows.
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

/// Best-effort inspection of running processes.
///
/// A process may exit or become inaccessible between calls. Missing processes,
/// permission failures, and unsupported platforms return `nil` or an empty
/// array. Process inspection is unavailable on iOS, tvOS, watchOS, and visionOS.
/// Linux and Android require a readable `/proc` filesystem; Android may limit
/// inspection to processes owned by the current application.
public enum SystemProcess {

    /// The positive process identifiers visible to the current process.
    /// The result is a snapshot; its order is unspecified.
    public static func allProcessIDs() -> [Int32] {
        #if os(macOS)
        return processIDsDarwin(type: UInt32(PROC_ALL_PIDS), info: 0)
        #elseif os(Linux) || os(Android)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
        return entries.compactMap(Int32.init).filter { $0 > 0 }
        #elseif os(Windows)
        return processEntriesWindows().compactMap { Int32(exactly: $0.th32ProcessID) }.filter { $0 > 0 }
        #else
        return []
        #endif
    }

    /// The parent process identifier, or `nil` if it can't be determined.
    /// A parent identifier of zero means the process has no userspace parent.
    public static func parentProcessID(of pid: Int32) -> Int32? {
        guard pid > 0 else { return nil }
        #if os(macOS)
        guard let info = processInfoDarwin(pid) else { return nil }
        return Int32(exactly: info.pbi_ppid)
        #elseif os(Linux) || os(Android)
        return processStat(pid)?.parentProcessID
        #elseif os(Windows)
        guard let entry = processEntriesWindows().first(where: { $0.th32ProcessID == DWORD(pid) }) else { return nil }
        return Int32(exactly: entry.th32ParentProcessID)
        #else
        return nil
        #endif
    }

    /// The process identifiers whose immediate parent is `pid`.
    /// The result is a snapshot; its order is unspecified.
    public static func childProcessIDs(of pid: Int32) -> [Int32] {
        guard pid > 0 else { return [] }
        #if os(macOS)
        return processIDsDarwin(type: UInt32(PROC_PPID_ONLY), info: UInt32(pid))
        #elseif os(Windows)
        return processEntriesWindows()
            .filter { $0.th32ParentProcessID == DWORD(pid) }
            .compactMap { Int32(exactly: $0.th32ProcessID) }
            .filter { $0 > 0 }
        #else
        return allProcessIDs().filter { parentProcessID(of: $0) == pid }
        #endif
    }

    /// The process name, or `nil` if it can't be determined.
    /// The operating system may truncate the name; it isn't an executable path.
    public static func name(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        #if os(macOS)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        guard let name = String(cString: buffer, encoding: .utf8), !name.isEmpty else { return nil }
        return name
        #elseif os(Linux) || os(Android)
        guard let name = processStat(pid)?.name, !name.isEmpty else { return nil }
        return name
        #elseif os(Windows)
        guard var entry = processEntriesWindows().first(where: { $0.th32ProcessID == DWORD(pid) }) else { return nil }
        let name = withUnsafePointer(to: &entry.szExeFile) {
            $0.withMemoryRebound(to: WCHAR.self, capacity: Int(MAX_PATH)) {
                String(decodingCString: $0, as: UTF16.self)
            }
        }
        return name.isEmpty ? nil : name
        #else
        return nil
        #endif
    }

    /// The wall-clock date when the process started, or `nil` if unavailable.
    /// Linux and Android derive this from boot time and clock ticks, so the
    /// result has approximately one-second precision.
    public static func startDate(of pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        #if os(macOS)
        guard let info = processInfoDarwin(pid) else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
        #elseif os(Linux) || os(Android)
        guard let stat = processStat(pid),
              let contents = try? String(contentsOfFile: "/proc/stat", encoding: .utf8),
              let bootLine = contents.split(separator: "\n").first(where: { $0.hasPrefix("btime ") }),
              let bootTime = Double(bootLine.dropFirst(6)) else { return nil }
        let ticksPerSecond = sysconf(Int32(_SC_CLK_TCK))
        guard ticksPerSecond > 0 else { return nil }
        return Date(timeIntervalSince1970: bootTime + Double(stat.startTimeTicks) / Double(ticksPerSecond))
        #elseif os(Windows)
        guard let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else { return nil }
        defer { CloseHandle(handle) }

        var creation = FILETIME()
        var exit = FILETIME()
        var kernel = FILETIME()
        var user = FILETIME()
        guard GetProcessTimes(handle, &creation, &exit, &kernel, &user) else { return nil }
        let ticks = (UInt64(creation.dwHighDateTime) << 32) | UInt64(creation.dwLowDateTime)
        // FILETIME counts 100-nanosecond intervals since 1601-01-01.
        return Date(timeIntervalSince1970: Double(ticks) / 10_000_000 - 11_644_473_600)
        #else
        return nil
        #endif
    }

    /// Shared parser for Linux's `/proc/<pid>/stat`. `comm` may itself contain
    /// spaces and parentheses, so numeric fields begin after the last `)`.
    struct ProcStat {
        let name: String
        let parentProcessID: Int32
        let startTimeTicks: UInt64

        init?(_ contents: String) {
            guard let opening = contents.firstIndex(of: "("),
                  let closing = contents.lastIndex(of: ")"), opening < closing,
                  let pid = Int32(contents[..<opening].trimmingCharacters(in: .whitespaces)), pid > 0 else { return nil }
            let fields = contents[contents.index(after: closing)...].split(whereSeparator: \.isWhitespace)
            // Field 3 (state) is index 0; parent PID and start ticks are
            // fields 4 and 22 in proc(5).
            guard fields.count > 19,
                  let parent = Int32(fields[1]), parent >= 0,
                  let ticks = UInt64(fields[19]) else { return nil }
            name = String(contents[contents.index(after: opening)..<closing])
            parentProcessID = parent
            startTimeTicks = ticks
        }
    }
}

#if os(macOS)
private extension SystemProcess {

    static func processIDsDarwin(type: UInt32, info: UInt32) -> [Int32] {
        let bytes = proc_listpids(type, info, nil, 0)
        guard bytes > 0 else { return [] }
        // Leave room for processes created between sizing and filling.
        var pids = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.stride + 32)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(type, info, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled) / MemoryLayout<Int32>.stride).filter { $0 > 0 }
    }

    static func processInfoDarwin(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }
}
#endif

#if os(Linux) || os(Android)
private extension SystemProcess {

    static func processStat(_ pid: Int32) -> ProcStat? {
        guard let contents = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else { return nil }
        return ProcStat(contents)
    }
}
#endif

#if os(Windows)
private extension SystemProcess {

    static func processEntriesWindows() -> [PROCESSENTRY32W] {
        guard let snapshot = CreateToolhelp32Snapshot(DWORD(TH32CS_SNAPPROCESS), 0),
              snapshot != INVALID_HANDLE_VALUE else { return [] }
        defer { CloseHandle(snapshot) }

        var entry = PROCESSENTRY32W()
        entry.dwSize = DWORD(MemoryLayout<PROCESSENTRY32W>.size)
        guard Process32FirstW(snapshot, &entry) else { return [] }
        var entries: [PROCESSENTRY32W] = []
        repeat {
            entries.append(entry)
        } while Process32NextW(snapshot, &entry)
        return entries
    }
}
#endif
