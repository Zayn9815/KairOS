import Foundation

/// Resolves all LiveContainer-safe persistent, backup, and cache filesystem paths.
///
/// LiveContainer Persistence Contract:
/// - `Library/Application Support/Database/` holds all 4 live WAL SQLite pools.
///   Preserved across same-bundle-ID (`com.kairos.signal.ios`) updates and immune
///   to LiveContainer 3.8 cache purging.
/// - `Documents/` holds WAL-safe on-demand/daily backups and Strategy Lab CSV exports.
/// - `Library/Caches/` holds strictly disposable artifacts (e.g., 1h ForexFactory JSON cache).
public struct RuntimeContainerPaths: Sendable, Equatable {
    public let applicationSupportDirectory: URL
    public let databaseDirectory: URL
    public let documentsDirectory: URL
    public let backupsDirectory: URL
    public let exportsDirectory: URL
    public let cachesDirectory: URL
    public let newsCacheDirectory: URL

    public var marketCandlesDBURL: URL {
        databaseDirectory.appendingPathComponent("market_candles.sqlite", isDirectory: false)
    }

    public var shadowSignalsDBURL: URL {
        databaseDirectory.appendingPathComponent("shadow_signals.sqlite", isDirectory: false)
    }

    public var ledgerRealDBURL: URL {
        databaseDirectory.appendingPathComponent("ledger_real.sqlite", isDirectory: false)
    }

    public var ledgerDemoDBURL: URL {
        databaseDirectory.appendingPathComponent("ledger_demo.sqlite", isDirectory: false)
    }

    /// Standard iOS / LiveContainer container layout.
    public static func liveContainerDefault(fileManager: FileManager = .default) throws -> RuntimeContainerPaths {
        let appSupportRoot = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let documentsRoot = try fileManager.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let cachesRoot = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )

        return RuntimeContainerPaths(
            applicationSupportDirectory: appSupportRoot,
            documentsDirectory: documentsRoot,
            cachesDirectory: cachesRoot
        )
    }

    /// Isolated directory root for deterministic unit tests and sandboxes.
    public static func temporarySandbox(rootDirectory: URL) -> RuntimeContainerPaths {
        RuntimeContainerPaths(
            applicationSupportDirectory: rootDirectory.appendingPathComponent("Library/Application Support", isDirectory: true),
            documentsDirectory: rootDirectory.appendingPathComponent("Documents", isDirectory: true),
            cachesDirectory: rootDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        )
    }

    public init(
        applicationSupportDirectory: URL,
        documentsDirectory: URL,
        cachesDirectory: URL
    ) {
        self.applicationSupportDirectory = applicationSupportDirectory
        self.databaseDirectory = applicationSupportDirectory.appendingPathComponent("Database", isDirectory: true)
        self.documentsDirectory = documentsDirectory
        self.backupsDirectory = documentsDirectory.appendingPathComponent("Backups", isDirectory: true)
        self.exportsDirectory = documentsDirectory.appendingPathComponent("Exports", isDirectory: true)
        self.cachesDirectory = cachesDirectory
        self.newsCacheDirectory = cachesDirectory.appendingPathComponent("MacroNews", isDirectory: true)
    }

    /// Creates all required container subdirectories if absent.
    public func ensureDirectoriesExist(fileManager: FileManager = .default) throws {
        let requiredDirectories = [
            applicationSupportDirectory,
            databaseDirectory,
            documentsDirectory,
            backupsDirectory,
            exportsDirectory,
            cachesDirectory,
            newsCacheDirectory
        ]

        for directory in requiredDirectories {
            if !fileManager.fileExists(atPath: directory.path) {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            }
        }
    }
}
