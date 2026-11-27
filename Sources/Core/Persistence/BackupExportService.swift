import Foundation
import GRDB

public struct BackupSnapshotResult: Sendable, Equatable {
    public let backupDirectoryURL: URL
    public let exportedFileURLs: [URL]
    public let createdAt: Date
}

/// WAL-safe GRDB backup & Strategy Lab CSV export service writing exclusively to
/// `Documents/Backups/<ISO8601>/` and `Documents/Exports/` (never opens live WAL
/// databases over SMB or portable drives).
public actor BackupExportService {
    private let pools: DatabasePools
    private let protocolConfigStore: ProtocolConfigStore

    public init(pools: DatabasePools, protocolConfigStore: ProtocolConfigStore) {
        self.pools = pools
        self.protocolConfigStore = protocolConfigStore
    }

    /// Performs a WAL-safe GRDB backup of all 4 isolated SQLite pools plus JSON config.
    public func exportFullBackupNow() async throws -> BackupSnapshotResult {
        try pools.paths.ensureDirectoriesExist()

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = iso.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = pools.paths.backupsDirectory.appendingPathComponent("Kairos-\(stamp)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let dbTargets: [(name: String, pool: DatabasePool)] = [
            ("market_candles.sqlite", pools.marketPool),
            ("shadow_signals.sqlite", pools.shadowPool),
            ("ledger_real.sqlite", pools.ledgerRealPool),
            ("ledger_demo.sqlite", pools.ledgerDemoPool),
        ]

        var urls: [URL] = []
        for target in dbTargets {
            let destURL = folder.appendingPathComponent(target.name)
            let destQueue = try DatabaseQueue(path: destURL.path)
            try target.pool.backup(to: destQueue)
            urls.append(destURL)
        }

        let config = try await protocolConfigStore.loadConfig()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let configData = try encoder.encode(config)
        let configURL = folder.appendingPathComponent("protocol_config.json")
        try configData.write(to: configURL, options: .atomic)
        urls.append(configURL)

        return BackupSnapshotResult(
            backupDirectoryURL: folder,
            exportedFileURLs: urls,
            createdAt: Date()
        )
    }

    /// Exports a Strategy Lab Walk-Forward report as a CSV file inside `Documents/Exports/`.
    public func exportStrategyLabCSV(report: WalkForwardReport) throws -> URL {
        try pools.paths.ensureDirectoriesExist()
        let csv = WalkForwardEngine.exportCSV(report: report)
        let filename = "kairos_lab_\(report.pooledKey.strategyID.rawValue)_\(report.effectiveExpiryHorizon.displayLabel)_\(Int(Date().timeIntervalSince1970)).csv"
        let fileURL = pools.paths.exportsDirectory.appendingPathComponent(filename)
        try csv.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }
}
