import Foundation
import GRDB

/// Errors thrown while opening or validating the 4 physically isolated SQLite pools.
public enum DatabaseBootstrapError: Error, LocalizedError, Sendable {
    case duplicatePoolPaths(String)

    public var errorDescription: String? {
        switch self {
        case .duplicatePoolPaths(let detail):
            return "Database pool isolation invariant violated: \(detail)"
        }
    }
}

/// Container holding all 4 physically isolated GRDB 7 WAL database pools.
///
/// Pool separation (non-negotiable architectural invariant):
/// 1. `marketPool`     -> `market_candles.sqlite`  (candles, payouts, scan_selection, protocol_config, app_meta)
/// 2. `shadowPool`     -> `shadow_signals.sqlite`  (account-agnostic signal grading, quarantine, Holm-Bonferroni)
/// 3. `ledgerRealPool` -> `ledger_real.sqlite`     (Real passive fills, equity, RiskGuard, CHECK is_demo = 0)
/// 4. `ledgerDemoPool` -> `ledger_demo.sqlite`     (Demo passive fills, equity, RiskGuard, CHECK is_demo = 1)
public struct DatabasePools: Sendable {
    public let paths: RuntimeContainerPaths
    public let marketPool: DatabasePool
    public let shadowPool: DatabasePool
    public let ledgerRealPool: DatabasePool
    public let ledgerDemoPool: DatabasePool

    /// Creates a lock-free WAL snapshot pool over `market_candles.sqlite` for Strategy Lab replay.
    public func makeMarketSnapshotPool() throws -> DatabaseSnapshotPool {
        try marketPool.makeSnapshotPool()
    }
}

/// Opens, configures (WAL + busy timeout + foreign keys), and migrates all 4 isolated SQLite pools.
public enum DatabaseBootstrap {
    public static func openAll(paths: RuntimeContainerPaths) throws -> DatabasePools {
        try paths.ensureDirectoriesExist()

        let canonicalPaths = Set([
            paths.marketCandlesDBURL.standardizedFileURL.path,
            paths.shadowSignalsDBURL.standardizedFileURL.path,
            paths.ledgerRealDBURL.standardizedFileURL.path,
            paths.ledgerDemoDBURL.standardizedFileURL.path,
        ])
        guard canonicalPaths.count == 4 else {
            throw DatabaseBootstrapError.duplicatePoolPaths("Expected 4 distinct SQLite file paths under Database/")
        }

        let marketPool = try openPool(
            at: paths.marketCandlesDBURL,
            label: "com.kairos.db.market_candles"
        )
        try MarketDataStore.makeMigrator().migrate(marketPool)

        let shadowPool = try openPool(
            at: paths.shadowSignalsDBURL,
            label: "com.kairos.db.shadow_signals"
        )
        try ShadowSignalStore.makeMigrator().migrate(shadowPool)

        let ledgerRealPool = try openPool(
            at: paths.ledgerRealDBURL,
            label: "com.kairos.db.ledger_real"
        )
        try LedgerStore<RealMode>.makeMigrator().migrate(ledgerRealPool)

        let ledgerDemoPool = try openPool(
            at: paths.ledgerDemoDBURL,
            label: "com.kairos.db.ledger_demo"
        )
        try LedgerStore<DemoMode>.makeMigrator().migrate(ledgerDemoPool)

        return DatabasePools(
            paths: paths,
            marketPool: marketPool,
            shadowPool: shadowPool,
            ledgerRealPool: ledgerRealPool,
            ledgerDemoPool: ledgerDemoPool
        )
    }

    private static func openPool(at url: URL, label: String) throws -> DatabasePool {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5.0)
        config.maximumReaderCount = 4
        config.observesSuspensionNotifications = true
        config.label = label
        return try DatabasePool(path: url.path, configuration: config)
    }
}
