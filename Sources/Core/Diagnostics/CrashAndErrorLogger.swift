import Darwin
import Foundation
import Observation

public enum LogSeverity: String, Sendable, Codable, CaseIterable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
    case crash = "CRASH"
}

public struct AppLogEntry: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: TimeInterval
    public let severity: LogSeverity
    public let category: String
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        severity: LogSeverity,
        category: String,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.severity = severity
        self.category = category
        self.message = message
    }
}

/// Pre-allocated C buffers for strictly async-signal-safe POSIX crash logging
/// (zero Swift String, zero snprintf, zero heap allocation inside signal handler).
private nonisolated(unsafe) var gKairosCrashFilePath: UnsafeMutablePointer<CChar>?
private nonisolated(unsafe) var gKairosSignalPrefix: UnsafeMutablePointer<CChar>?
private nonisolated(unsafe) var gKairosSignalPrefixLen: Int = 0
private nonisolated(unsafe) var gKairosSignalDigitBuf: UnsafeMutablePointer<UInt8>?

/// Objective-C NSException crash writer (allowed to use Swift String outside POSIX signal context).
private func kairosWriteNSExceptionCrashSync(_ text: String) {
    guard let pathPtr = gKairosCrashFilePath else { return }
    let fd = Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o644))
    guard fd >= 0 else { return }
    text.withCString { cstr in
        let len = strlen(cstr)
        _ = Darwin.write(fd, cstr, len)
    }
    _ = Darwin.fsync(fd)
    Darwin.close(fd)
}

private func kairosUncaughtNSExceptionHandler(_ exception: NSException) {
    let stack = exception.callStackSymbols.joined(separator: "\n")
    let report = """
    === KAIROS UNCAUGHT OBJECTIVE-C EXCEPTION ===
    Timestamp: \(ISO8601DateFormatter().string(from: Date()))
    Name: \(exception.name.rawValue)
    Reason: \(exception.reason ?? "(nil)")
    Call Stack:
    \(stack)
    """
    kairosWriteNSExceptionCrashSync(report)
}

/// Top-level non-capturing `@convention(c)` POSIX signal handler.
/// Uses strictly async-signal-safe POSIX syscalls (`open`, `write`, `fsync`, `close`, `raise`)
/// and pure base-10 integer formatting into a pre-allocated C buffer.
private let kairosSignalHandler: @convention(c) (Int32) -> Void = { sig in
    if let pathPtr = gKairosCrashFilePath {
        let fd = Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o644))
        if fd >= 0 {
            if let prefixPtr = gKairosSignalPrefix, gKairosSignalPrefixLen > 0 {
                _ = Darwin.write(fd, prefixPtr, gKairosSignalPrefixLen)
            }
            if let buf = gKairosSignalDigitBuf {
                var value: Int64 = Int64(sig)
                var pos = 0
                if value < 0 {
                    buf[pos] = 45 // '-'
                    pos += 1
                    value = -value
                }
                if value == 0 {
                    buf[pos] = 48 // '0'
                    pos += 1
                } else {
                    var revStart = pos
                    var tmp = value
                    while tmp > 0 && pos < 28 {
                        buf[pos] = UInt8(48 + (tmp % 10))
                        pos += 1
                        tmp /= 10
                    }
                    var revEnd = pos - 1
                    while revStart < revEnd {
                        let swap = buf[revStart]
                        buf[revStart] = buf[revEnd]
                        buf[revEnd] = swap
                        revStart += 1
                        revEnd -= 1
                    }
                }
                buf[pos] = 10 // '\n'
                pos += 1
                _ = Darwin.write(fd, buf, pos)
            }
            _ = Darwin.fsync(fd)
            Darwin.close(fd)
        }
    }
    Darwin.raise(sig)
}

private func installAsyncSignalSafeTrap(for sig: Int32) {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = kairosSignalHandler
    sigemptyset(&action.sa_mask)
    action.sa_flags = SA_RESETHAND
    _ = sigaction(sig, &action, nil)
}

/// Background serial disk writer with <= 512 KB log rotation so routine log I/O never blocks `@MainActor`.
private actor RuntimeLogFileWriter {
    private static let maxFileBytes: UInt64 = 512 * 1024 // 512 KB

    private var fileURL: URL?
    private let formatter = ISO8601DateFormatter()

    func configure(url: URL) {
        self.fileURL = url
    }

    func append(_ entry: AppLogEntry) {
        guard let url = fileURL else { return }
        let line = "[\(formatter.string(from: Date(timeIntervalSince1970: entry.timestamp)))] [\(entry.severity.rawValue)] [\(entry.category)] \(entry.message)\n"
        guard let data = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let fileSize = attrs[.size] as? UInt64,
               fileSize + UInt64(data.count) > Self.maxFileBytes
            {
                // Rotate by keeping the newer half of the file so size stays <= 512 KB
                if let existing = try? Data(contentsOf: url) {
                    let keepBytes = Int(Self.maxFileBytes / 2)
                    let tail = existing.count > keepBytes ? existing.suffix(keepBytes) : existing
                    var rotated = Data(tail)
                    rotated.append(data)
                    try? rotated.write(to: url, options: .atomic)
                    return
                }
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Persistent Crash & Error Logger capturing:
/// 1. Uncaught Objective-C `NSException`s (with full call stack) persisted to disk before termination.
/// 2. Fatal POSIX signals (`SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`) via `sigaction` (`SA_RESETHAND`).
/// 3. Rolling 300-entry structured runtime Error & Event log written on a background actor with 512 KB rotation.
@MainActor
@Observable
public final class CrashAndErrorLogger {
    public static let shared = CrashAndErrorLogger()

    public private(set) var entries: [AppLogEntry] = []
    public private(set) var previousCrashReport: String?
    public private(set) var hasUnreadCrashReport: Bool = false

    private let maxEntries = 300
    private var crashFileURL: URL?
    private var errorLogFileURL: URL?
    private var isInstalled = false
    @ObservationIgnored private let diskWriter = RuntimeLogFileWriter()

    private init() {}

    /// Installs exception/signal traps and loads any crash report captured during the previous run.
    public func install(paths: RuntimeContainerPaths) {
        guard !isInstalled else { return }
        isInstalled = true

        try? paths.ensureDirectoriesExist()
        let crashURL = paths.databaseDirectory.appendingPathComponent("last_crash_report.txt")
        let logURL = paths.databaseDirectory.appendingPathComponent("kairos_error_log.txt")
        self.crashFileURL = crashURL
        self.errorLogFileURL = logURL

        let writer = diskWriter
        Task.detached(priority: .utility) {
            await writer.configure(url: logURL)
        }

        if let existingCrash = try? String(contentsOf: crashURL, encoding: .utf8),
           !existingCrash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            self.previousCrashReport = existingCrash
            self.hasUnreadCrashReport = true
            log(.crash, category: "CrashTrap", "Loaded previous crash report (\(existingCrash.count) chars)")
        }

        if let dup = strdup(crashURL.path) {
            gKairosCrashFilePath = dup
        }
        let prefixText = "=== KAIROS FATAL POSIX SIGNAL ===\nSignal: "
        if let prefixDup = strdup(prefixText) {
            gKairosSignalPrefix = prefixDup
            gKairosSignalPrefixLen = strlen(prefixDup)
        }
        if gKairosSignalDigitBuf == nil {
            gKairosSignalDigitBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
            gKairosSignalDigitBuf?.initialize(repeating: 0, count: 32)
        }

        NSSetUncaughtExceptionHandler(kairosUncaughtNSExceptionHandler)
        installAsyncSignalSafeTrap(for: SIGABRT)
        installAsyncSignalSafeTrap(for: SIGSEGV)
        installAsyncSignalSafeTrap(for: SIGBUS)
        installAsyncSignalSafeTrap(for: SIGILL)
        installAsyncSignalSafeTrap(for: SIGTRAP)

        log(.info, category: "Lifecycle", "Kairos Crash & Error Logger armed")
    }

    public func log(_ severity: LogSeverity, category: String, _ message: String) {
        let entry = AppLogEntry(severity: severity, category: category, message: message)
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        let writer = diskWriter
        Task.detached(priority: .utility) {
            await writer.append(entry)
        }
    }

    public func markCrashReportRead() {
        hasUnreadCrashReport = false
    }

    public func clearCrashReport() {
        previousCrashReport = nil
        hasUnreadCrashReport = false
        if let crashFileURL {
            try? FileManager.default.removeItem(at: crashFileURL)
        }
    }

    public func clearRuntimeLogs() {
        entries.removeAll()
        let writer = diskWriter
        Task.detached(priority: .utility) {
            await writer.clear()
        }
    }

    public func exportFullDiagnosticBundleText() -> String {
        let df = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("=== KAIROS DIAGNOSTIC & CRASH LOG ===")
        lines.append("Generated: \(df.string(from: Date()))")
        lines.append("Bundle ID: com.kairos.signal.ios")
        lines.append("iOS Version: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Thermal State: \(ProcessInfo.processInfo.thermalState.rawValue)")
        lines.append("")

        if let crash = previousCrashReport {
            lines.append("--- PREVIOUS CRASH REPORT ---")
            lines.append(crash)
            lines.append("")
        } else {
            lines.append("--- PREVIOUS CRASH REPORT: NONE ---")
            lines.append("")
        }

        lines.append("--- RUNTIME LOGS (Latest \(entries.count)) ---")
        for e in entries {
            let ts = df.string(from: Date(timeIntervalSince1970: e.timestamp))
            lines.append("[\(ts)] [\(e.severity.rawValue)] [\(e.category)] \(e.message)")
        }
        return lines.joined(separator: "\n")
    }
}
