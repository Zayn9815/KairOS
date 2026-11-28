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

/// Pre-allocated C path/prefix pointers and saved prior signal/exception handlers
/// for strictly async-signal-safe POSIX crash logging (zero Swift heap/String/Array allocations).
private nonisolated(unsafe) var gKairosCrashFilePath: UnsafeMutablePointer<CChar>?
private nonisolated(unsafe) var gKairosSignalPrefix: UnsafeMutablePointer<CChar>?
private nonisolated(unsafe) var gKairosSignalPrefixLen: Int = 0
private nonisolated(unsafe) var gKairosPriorExceptionHandler: NSUncaughtExceptionHandler?

private nonisolated(unsafe) var gPriorSigAbrt = sigaction()
private nonisolated(unsafe) var gHasPriorSigAbrt: Bool = false
private nonisolated(unsafe) var gPriorSigSegv = sigaction()
private nonisolated(unsafe) var gHasPriorSigSegv: Bool = false
private nonisolated(unsafe) var gPriorSigBus = sigaction()
private nonisolated(unsafe) var gHasPriorSigBus: Bool = false
private nonisolated(unsafe) var gPriorSigIll = sigaction()
private nonisolated(unsafe) var gHasPriorSigIll: Bool = false
private nonisolated(unsafe) var gPriorSigTrap = sigaction()
private nonisolated(unsafe) var gHasPriorSigTrap: Bool = false

private func kairosWriteAllAsyncSignalSafe(_ fd: Int32, _ ptr: UnsafeRawPointer, _ totalLen: Int) {
    var written = 0
    while written < totalLen {
        let rc = Darwin.write(fd, ptr.advanced(by: written), totalLen - written)
        if rc > 0 {
            written += rc
        } else if rc < 0 && errno == EINTR {
            continue
        } else {
            break
        }
    }
}

/// Objective-C NSException crash writer (allowed to use Swift String outside POSIX signal context).
private func kairosWriteNSExceptionCrashSync(_ text: String) {
    guard let pathPtr = gKairosCrashFilePath else { return }
    let fd = Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o644))
    guard fd >= 0 else { return }
    text.withCString { cstr in
        let len = strlen(cstr)
        kairosWriteAllAsyncSignalSafe(fd, cstr, len)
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
    if let prior = gKairosPriorExceptionHandler {
        prior(exception)
    }
}

private func restorePriorSignalAction(for sig: Int32) {
    var restored = false
    switch sig {
    case SIGABRT where gHasPriorSigAbrt:
        var prev = gPriorSigAbrt
        _ = sigaction(sig, &prev, nil)
        restored = true
    case SIGSEGV where gHasPriorSigSegv:
        var prev = gPriorSigSegv
        _ = sigaction(sig, &prev, nil)
        restored = true
    case SIGBUS where gHasPriorSigBus:
        var prev = gPriorSigBus
        _ = sigaction(sig, &prev, nil)
        restored = true
    case SIGILL where gHasPriorSigIll:
        var prev = gPriorSigIll
        _ = sigaction(sig, &prev, nil)
        restored = true
    case SIGTRAP where gHasPriorSigTrap:
        var prev = gPriorSigTrap
        _ = sigaction(sig, &prev, nil)
        restored = true
    default:
        break
    }

    if !restored {
        var defAction = sigaction()
        defAction.__sigaction_u.__sa_handler = SIG_DFL
        sigemptyset(&defAction.sa_mask)
        defAction.sa_flags = 0
        _ = sigaction(sig, &defAction, nil)
    }
}

/// Top-level non-capturing `@convention(c)` POSIX signal handler.
/// Uses strictly async-signal-safe POSIX syscalls (`open`, `write` retry loop, `fsync`, `close`,
/// `sigaction`, `raise`) and a stack-local fixed C-tuple byte buffer (zero global digit buffer,
/// zero Swift heap/String/Array allocations).
private let kairosSignalHandler: @convention(c) (Int32) -> Void = { sig in
    if let pathPtr = gKairosCrashFilePath {
        let fd = Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o644))
        if fd >= 0 {
            if let prefixPtr = gKairosSignalPrefix, gKairosSignalPrefixLen > 0 {
                kairosWriteAllAsyncSignalSafe(fd, prefixPtr, gKairosSignalPrefixLen)
            }

            // Stack-local 32-byte fixed C-tuple buffer
            var stackBuf: (
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
            ) = (
                0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0
            )

            withUnsafeMutableBytes(of: &stackBuf) { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                let buf = base.assumingMemoryBound(to: UInt8.self)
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
                kairosWriteAllAsyncSignalSafe(fd, base, pos)
            }

            _ = Darwin.fsync(fd)
            Darwin.close(fd)
        }
    }

    restorePriorSignalAction(for: sig)
    Darwin.raise(sig)
}

private func installAsyncSignalSafeTrap(for sig: Int32) {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = kairosSignalHandler
    sigemptyset(&action.sa_mask)
    action.sa_flags = SA_NODEFER

    var prior = sigaction()
    if sigaction(sig, &action, &prior) == 0 {
        switch sig {
        case SIGABRT:
            gPriorSigAbrt = prior
            gHasPriorSigAbrt = true
        case SIGSEGV:
            gPriorSigSegv = prior
            gHasPriorSigSegv = true
        case SIGBUS:
            gPriorSigBus = prior
            gHasPriorSigBus = true
        case SIGILL:
            gPriorSigIll = prior
            gHasPriorSigIll = true
        case SIGTRAP:
            gPriorSigTrap = prior
            gHasPriorSigTrap = true
        default:
            break
        }
    }
}

private enum RuntimeLogWriteOp: Sendable {
    case configure(URL)
    case append(AppLogEntry)
    case clear
}

/// Strictly serialized background disk writer with <= 512 KB log rotation so routine log I/O
/// never blocks `@MainActor` and never reorders entries.
private final class SerialRuntimeLogWriter: Sendable {
    private static let maxFileBytes: UInt64 = 512 * 1024 // 512 KB
    private let continuation: AsyncStream<RuntimeLogWriteOp>.Continuation

    init() {
        let (stream, cont) = AsyncStream<RuntimeLogWriteOp>.makeStream(bufferingPolicy: .bufferingNewest(1024))
        self.continuation = cont

        Task.detached(priority: .utility) {
            var fileURL: URL?
            let formatter = ISO8601DateFormatter()
            for await op in stream {
                switch op {
                case .configure(let url):
                    fileURL = url
                case .clear:
                    if let url = fileURL {
                        try? FileManager.default.removeItem(at: url)
                    }
                case .append(let entry):
                    guard let url = fileURL else { continue }
                    let line = "[\(formatter.string(from: Date(timeIntervalSince1970: entry.timestamp)))] [\(entry.severity.rawValue)] [\(entry.category)] \(entry.message)\n"
                    guard let data = line.data(using: .utf8) else { continue }

                    let fm = FileManager.default
                    if fm.fileExists(atPath: url.path) {
                        if let attrs = try? fm.attributesOfItem(atPath: url.path),
                           let fileSize = attrs[.size] as? UInt64,
                           fileSize + UInt64(data.count) > Self.maxFileBytes
                        {
                            if let existing = try? Data(contentsOf: url) {
                                let keepBytes = Int(Self.maxFileBytes / 2)
                                let tail = existing.count > keepBytes ? existing.suffix(keepBytes) : existing
                                var rotated = Data(tail)
                                rotated.append(data)
                                try? rotated.write(to: url, options: .atomic)
                                continue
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
            }
        }
    }

    func enqueue(_ op: RuntimeLogWriteOp) {
        continuation.yield(op)
    }
}

/// Persistent Crash & Error Logger capturing:
/// 1. Uncaught Objective-C `NSException`s (chaining prior handler) persisted to disk before termination.
/// 2. Fatal POSIX signals (`SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`) via `sigaction` (`SA_NODEFER`)
///    with stack-local formatting, partial-write retry loop, and restoration of prior signal handlers.
/// 3. Rolling 300-entry structured runtime Error & Event log written on a single serialized FIFO stream with 512 KB rotation.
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
    @ObservationIgnored private let diskWriter = SerialRuntimeLogWriter()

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

        diskWriter.enqueue(.configure(logURL))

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

        gKairosPriorExceptionHandler = NSGetUncaughtExceptionHandler()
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
        diskWriter.enqueue(.append(entry))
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
        diskWriter.enqueue(.clear)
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
