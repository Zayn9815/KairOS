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

/// Global crash file path C-buffer for async-signal-safe POSIX crash logging.
private nonisolated(unsafe) var gKairosCrashFilePath: UnsafeMutablePointer<CChar>?

private func kairosWriteCrashSync(_ text: String) {
    guard let pathPtr = gKairosCrashFilePath else { return }
    let fd = Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { return }
    text.withCString { cstr in
        let len = strlen(cstr)
        _ = Darwin.write(fd, cstr, len)
    }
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
    kairosWriteCrashSync(report)
}

private func kairosSignalHandler(_ sig: Int32) {
    let report = "=== KAIROS FATAL POSIX SIGNAL ===\nSignal: \(sig)\n"
    kairosWriteCrashSync(report)
    Darwin.signal(sig, SIG_DFL)
    Darwin.raise(sig)
}

/// Persistent Crash & Error Logger capturing:
/// 1. Uncaught Objective-C `NSException`s (with full call stack) persisted to disk before termination.
/// 2. Fatal POSIX signals (`SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`).
/// 3. Rolling 300-entry structured runtime Error & Event log (WebView, PiP, Audio, SQLite, Signal Engine)
///    persisted to `Library/Application Support/Database/kairos_error_log.txt` for 1-tap Copy/Share.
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

        NSSetUncaughtExceptionHandler(kairosUncaughtNSExceptionHandler)
        Darwin.signal(SIGABRT, kairosSignalHandler)
        Darwin.signal(SIGSEGV, kairosSignalHandler)
        Darwin.signal(SIGBUS, kairosSignalHandler)
        Darwin.signal(SIGILL, kairosSignalHandler)
        Darwin.signal(SIGTRAP, kairosSignalHandler)

        log(.info, category: "Lifecycle", "Kairos Crash & Error Logger armed")
    }

    public func log(_ severity: LogSeverity, category: String, _ message: String) {
        let entry = AppLogEntry(severity: severity, category: category, message: message)
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        persistLogLine(entry)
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
        if let errorLogFileURL {
            try? FileManager.default.removeItem(at: errorLogFileURL)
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

    private func persistLogLine(_ entry: AppLogEntry) {
        guard let url = errorLogFileURL else { return }
        let df = ISO8601DateFormatter()
        let line = "[\(df.string(from: Date(timeIntervalSince1970: entry.timestamp)))] [\(entry.severity.rawValue)] [\(entry.category)] \(entry.message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
