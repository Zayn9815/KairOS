import Foundation
import GRDB

/// Typed keys stored in `market_candles.sqlite` (`app_meta` table) so critical state
/// never relies on UserDefaults inside LiveContainer.
public enum AppMetaKey: String, Sendable, CaseIterable {
    case disclosureAcceptedVersion = "disclosure_accepted_version"
    case disclosureAcceptedAt = "disclosure_accepted_at"
    case signingInstalledAt = "signing_installed_at"
    case signingLastRefreshedAt = "signing_last_refreshed_at"
    case scanMode = "scan_mode"
    case day1SpikeChecklistJSON = "day1_spike_checklist_json"
    case demoLiveSignalPreview = "demo_live_signal_preview"
    // KairOS v2 additive settings & theme keys
    case selectedThemeID = "selected_theme_id"
    case recoveryPolicy = "recovery_policy"
    case minPayoutRatio = "min_payout_ratio"
    case historyTargetBars = "history_target_bars"
    case audioEnabled = "audio_enabled"
    case hapticsEnabled = "haptics_enabled"
    case hudDockPosition = "hud_dock_position"
    // KairOS v2.1 additive fast-start & friendly HUD keys
    case fastStartMinBars = "fast_start_min_bars"
    case autoScanEnabled = "auto_scan_enabled"
    case voiceReadoutsEnabled = "voice_readouts_enabled"
}

public enum MarketDataStoreError: Error, LocalizedError, Sendable {
    case maxPinnedPairsExceeded(limit: Int)
    case invalidJSONPayload(String)

    public var errorDescription: String? {
        switch self {
        case .maxPinnedPairsExceeded(let limit):
            return "Pinned watchlist cannot exceed \(limit) selected pairs."
        case .invalidJSONPayload(let context):
            return "Failed to decode persisted JSON payload for \(context)."
        }
    }
}

public struct PayoutCaptureSample: Sendable, Equatable {
    public let symbol: String
    public let standardPayoutPct: Double
    public let turboPayoutPct: Double
    public let isOpen: Bool
    public let capturedAt: TimeInterval

    public init(
        symbol: String,
        standardPayoutPct: Double,
        turboPayoutPct: Double,
        isOpen: Bool,
        capturedAt: TimeInterval
    ) {
        self.symbol = symbol
        self.standardPayoutPct = standardPayoutPct
        self.turboPayoutPct = turboPayoutPct
        self.isOpen = isOpen
        self.capturedAt = capturedAt
    }
}

/// Pool 1 (`market_candles.sqlite`): Environment-agnostic closed candles, live payout captures,
/// tap-lag checkpoints, `scan_selection` preferences, `protocol_config`, and `app_meta`.
public actor MarketDataStore {
    public static let maxPinnedWatchlistPairs = 5
    private static let payoutCaptureRetentionDays = 30

    private let dbPool: DatabasePool

    public init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    public static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_market_data") { db in
            try db.execute(sql: """
                CREATE TABLE closed_candles (
                    symbol TEXT NOT NULL,
                    timeframe_sec INTEGER NOT NULL,
                    open_time REAL NOT NULL,
                    open REAL NOT NULL,
                    high REAL NOT NULL,
                    low REAL NOT NULL,
                    close REAL NOT NULL,
                    payout_pct REAL,
                    payout_source TEXT NOT NULL,
                    price_at_t0 REAL,
                    price_at_t05 REAL,
                    price_at_t10 REAL,
                    price_at_t20 REAL,
                    second_55_price REAL,
                    PRIMARY KEY (symbol, timeframe_sec, open_time)
                );
                CREATE INDEX idx_closed_candles_tf_time
                    ON closed_candles (timeframe_sec, open_time);
                CREATE INDEX idx_closed_candles_symbol_tf_time
                    ON closed_candles (symbol, timeframe_sec, open_time DESC);

                CREATE TABLE live_payout_captures (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    symbol TEXT NOT NULL,
                    standard_payout_pct REAL NOT NULL,
                    turbo_payout_pct REAL NOT NULL,
                    is_open INTEGER NOT NULL,
                    captured_at REAL NOT NULL
                );
                CREATE INDEX idx_live_payout_captures_symbol_time
                    ON live_payout_captures (symbol, captured_at DESC);

                CREATE TABLE scan_selection (
                    symbol TEXT PRIMARY KEY NOT NULL,
                    display_name TEXT NOT NULL,
                    market_kind TEXT NOT NULL,
                    sort_order INTEGER NOT NULL,
                    enabled_timeframes_json TEXT NOT NULL,
                    entry_mode_by_tf_json TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX idx_scan_selection_sort_order
                    ON scan_selection (sort_order ASC);

                CREATE TABLE protocol_config (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    config_json TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE app_meta (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );
                """)
        }

        return migrator
    }

    // MARK: - Closed Candles & Tap-Lag Checkpoints

    /// Batch upserts closed candles with integer-second normalized `open_time` while preserving
    /// previously captured `.liveCaptured` rows (OHLC, payouts, and real post-open checkpoints)
    /// against synthetic backfills.
    public func upsertCandles(_ candles: [ClosedCandle]) async throws {
        guard !candles.isEmpty else { return }

        try await dbPool.write { db in
            for candle in candles {
                guard candle.openTime.isFinite,
                      candle.open.isFinite, candle.high.isFinite, candle.low.isFinite, candle.close.isFinite,
                      candle.open > 0, candle.high > 0, candle.low > 0, candle.close > 0
                else { continue }
                let normalizedOpenTime = Double(Int64(candle.openTime.rounded()))
                try db.execute(
                    sql: """
                    INSERT INTO closed_candles (
                        symbol, timeframe_sec, open_time,
                        open, high, low, close,
                        payout_pct, payout_source,
                        price_at_t0, price_at_t05, price_at_t10, price_at_t20, second_55_price
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(symbol, timeframe_sec, open_time) DO UPDATE SET
                        open = CASE
                            WHEN closed_candles.payout_source = 'liveCaptured' AND excluded.payout_source != 'liveCaptured'
                            THEN closed_candles.open
                            ELSE excluded.open
                        END,
                        high = CASE
                            WHEN closed_candles.payout_source = 'liveCaptured' AND excluded.payout_source != 'liveCaptured'
                            THEN closed_candles.high
                            ELSE excluded.high
                        END,
                        low = CASE
                            WHEN closed_candles.payout_source = 'liveCaptured' AND excluded.payout_source != 'liveCaptured'
                            THEN closed_candles.low
                            ELSE excluded.low
                        END,
                        close = CASE
                            WHEN closed_candles.payout_source = 'liveCaptured' AND excluded.payout_source != 'liveCaptured'
                            THEN closed_candles.close
                            ELSE excluded.close
                        END,
                        payout_pct = CASE
                            WHEN closed_candles.payout_source = 'liveCaptured' AND excluded.payout_source != 'liveCaptured'
                            THEN closed_candles.payout_pct
                            ELSE COALESCE(excluded.payout_pct, closed_candles.payout_pct)
                        END,
                        payout_source = CASE
                            WHEN closed_candles.payout_source = 'liveCaptured' OR excluded.payout_source = 'liveCaptured'
                            THEN 'liveCaptured'
                            ELSE excluded.payout_source
                        END,
                        price_at_t0 = COALESCE(excluded.price_at_t0, closed_candles.price_at_t0),
                        price_at_t05 = COALESCE(excluded.price_at_t05, closed_candles.price_at_t05),
                        price_at_t10 = COALESCE(excluded.price_at_t10, closed_candles.price_at_t10),
                        price_at_t20 = COALESCE(excluded.price_at_t20, closed_candles.price_at_t20),
                        second_55_price = COALESCE(excluded.second_55_price, closed_candles.second_55_price)
                    """,
                    arguments: [
                        candle.symbol,
                        candle.timeframe.rawValue,
                        normalizedOpenTime,
                        candle.open,
                        candle.high,
                        candle.low,
                        candle.close,
                        candle.payoutPct,
                        candle.payoutSource.rawValue,
                        candle.priceAtT0,
                        candle.priceAtT05,
                        candle.priceAtT10,
                        candle.priceAtT20,
                        candle.second55Price,
                    ]
                )
            }
        }
    }

    /// Returns the most recent `limit` closed candles in chronological ascending order (`open_time ASC`).
    public func fetchCandles(symbol: String, timeframe: Timeframe, limit: Int = 250) async throws -> [ClosedCandle] {
        guard limit > 0 else { return [] }
        return try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT * FROM (
                    SELECT symbol, timeframe_sec, open_time,
                           open, high, low, close,
                           payout_pct, payout_source,
                           price_at_t0, price_at_t05, price_at_t10, price_at_t20, second_55_price
                    FROM closed_candles
                    WHERE symbol = ? AND timeframe_sec = ?
                    ORDER BY open_time DESC
                    LIMIT ?
                ) sub
                ORDER BY open_time ASC
                """,
                arguments: [symbol, timeframe.rawValue, limit]
            )
            return rows.compactMap(Self.decodeCandle(from:))
        }
    }

    public func candleCount(symbol: String, timeframe: Timeframe) async throws -> Int {
        try await dbPool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM closed_candles WHERE symbol = ? AND timeframe_sec = ?",
                arguments: [symbol, timeframe.rawValue]
            ) ?? 0
        }
    }

    public func totalCandleCount() async throws -> Int {
        try await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM closed_candles") ?? 0
        }
    }

    /// Daily launch-time horizon retention pruner:
    /// - 1m: 60 days
    /// - 5m: 90 days
    /// - 30m / 1h: 365 days
    /// - live_payout_captures: 30 days
    @discardableResult
    public func pruneExpiredCandles(nowEpoch: TimeInterval = Date().timeIntervalSince1970) async throws -> Int {
        try await dbPool.write { db in
            var totalDeleted = 0
            for tf in Timeframe.allCases {
                let cutoff = nowEpoch - Double(tf.retentionDays) * 86_400.0
                try db.execute(
                    sql: "DELETE FROM closed_candles WHERE timeframe_sec = ? AND open_time < ?",
                    arguments: [tf.rawValue, cutoff]
                )
                totalDeleted += db.changesCount
            }

            let payoutCutoff = nowEpoch - Double(Self.payoutCaptureRetentionDays) * 86_400.0
            try db.execute(
                sql: "DELETE FROM live_payout_captures WHERE captured_at < ?",
                arguments: [payoutCutoff]
            )
            return totalDeleted
        }
    }

    // MARK: - Live Payout Captures

    public func recordPayoutCapture(_ info: InstrumentInfo) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO live_payout_captures (
                    symbol, standard_payout_pct, turbo_payout_pct, is_open, captured_at
                ) VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [
                    info.symbol,
                    info.standardPayoutPct,
                    info.turboPayoutPct,
                    info.isOpen ? 1 : 0,
                    info.updatedAt,
                ]
            )
        }
    }

    public func fetchRecentPayoutCaptures(symbol: String, since epoch: TimeInterval) async throws -> [PayoutCaptureSample] {
        try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT symbol, standard_payout_pct, turbo_payout_pct, is_open, captured_at
                FROM live_payout_captures
                WHERE symbol = ? AND captured_at >= ?
                ORDER BY captured_at ASC
                """,
                arguments: [symbol, epoch]
            )
            return rows.map { row in
                PayoutCaptureSample(
                    symbol: row["symbol"],
                    standardPayoutPct: row["standard_payout_pct"],
                    turboPayoutPct: row["turbo_payout_pct"],
                    isOpen: (row["is_open"] as Int) != 0,
                    capturedAt: row["captured_at"]
                )
            }
        }
    }

    // MARK: - Selected Pairs (`scan_selection`) & Scan Mode

    public func loadSelectedPairs() async throws -> [SelectedPairConfig] {
        try await dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT symbol, display_name, market_kind, sort_order,
                       enabled_timeframes_json, entry_mode_by_tf_json
                FROM scan_selection
                ORDER BY sort_order ASC, symbol ASC
                """
            )
            let decoder = JSONDecoder()
            return try rows.compactMap { row -> SelectedPairConfig? in
                let symbol: String = row["symbol"]
                let displayName: String = row["display_name"]
                let marketKindRaw: String = row["market_kind"]
                guard let marketKind = MarketKind(rawValue: marketKindRaw) else { return nil }
                let sortOrder: Int = row["sort_order"]

                let tfJSON: String = row["enabled_timeframes_json"]
                let tfRawValues = try decoder.decode([Int].self, from: Data(tfJSON.utf8))
                let enabledTFs = Set(tfRawValues.compactMap(Timeframe.init(rawValue:)))

                let modeJSON: String = row["entry_mode_by_tf_json"]
                let rawModes = try decoder.decode([String: EntryMode].self, from: Data(modeJSON.utf8))
                var entryModes: [Timeframe: EntryMode] = [:]
                for (k, v) in rawModes {
                    if let rawInt = Int(k), let tf = Timeframe(rawValue: rawInt) {
                        entryModes[tf] = v
                    }
                }

                return SelectedPairConfig(
                    symbol: symbol,
                    displayName: displayName,
                    marketKind: marketKind,
                    sortOrder: sortOrder,
                    enabledTimeframes: enabledTFs,
                    entryModeByTimeframe: SelectedPairConfig.sanitizedEntryModes(entryModes)
                )
            }
        }
    }

    /// Inserts or updates a selected pair, enforcing the max-5 pinned watchlist cap and
    /// hard-blocking `EntryMode.currentCandle` on `.m1`.
    public func saveSelectedPair(_ config: SelectedPairConfig) async throws {
        let sanitizedModes = SelectedPairConfig.sanitizedEntryModes(config.entryModeByTimeframe)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        let tfJSONData = try encoder.encode(config.enabledTimeframes.sorted().map(\.rawValue))
        guard let tfJSON = String(data: tfJSONData, encoding: .utf8) else {
            throw MarketDataStoreError.invalidJSONPayload("enabledTimeframes")
        }

        let stringModes = Dictionary(
            uniqueKeysWithValues: sanitizedModes.map { (String($0.key.rawValue), $0.value) }
        )
        let modeJSONData = try encoder.encode(stringModes)
        guard let modeJSON = String(data: modeJSONData, encoding: .utf8) else {
            throw MarketDataStoreError.invalidJSONPayload("entryModeByTimeframe")
        }

        let now = Date().timeIntervalSince1970
        try await dbPool.write { db in
            let alreadyExists = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM scan_selection WHERE symbol = ?",
                arguments: [config.symbol]
            ) ?? 0

            if alreadyExists == 0 {
                let currentCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM scan_selection") ?? 0
                if currentCount >= Self.maxPinnedWatchlistPairs {
                    throw MarketDataStoreError.maxPinnedPairsExceeded(limit: Self.maxPinnedWatchlistPairs)
                }
            }

            try db.execute(
                sql: """
                INSERT INTO scan_selection (
                    symbol, display_name, market_kind, sort_order,
                    enabled_timeframes_json, entry_mode_by_tf_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(symbol) DO UPDATE SET
                    display_name = excluded.display_name,
                    market_kind = excluded.market_kind,
                    sort_order = excluded.sort_order,
                    enabled_timeframes_json = excluded.enabled_timeframes_json,
                    entry_mode_by_tf_json = excluded.entry_mode_by_tf_json,
                    updated_at = excluded.updated_at
                """,
                arguments: [
                    config.symbol,
                    config.displayName,
                    config.marketKind.rawValue,
                    config.sortOrder,
                    tfJSON,
                    modeJSON,
                    now,
                ]
            )
        }
    }

    public func removeSelectedPair(symbol: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM scan_selection WHERE symbol = ?", arguments: [symbol])
        }
    }

    public func reorderSelectedPairs(_ orderedSymbols: [String]) async throws {
        let now = Date().timeIntervalSince1970
        try await dbPool.write { db in
            for (index, symbol) in orderedSymbols.enumerated() {
                try db.execute(
                    sql: "UPDATE scan_selection SET sort_order = ?, updated_at = ? WHERE symbol = ?",
                    arguments: [index, now, symbol]
                )
            }
        }
    }

    public func loadScanMode() async throws -> ScanMode {
        guard let raw = try await getMeta(.scanMode), let mode = ScanMode(rawValue: raw) else {
            return .focus
        }
        return mode
    }

    public func saveScanMode(_ mode: ScanMode) async throws {
        try await setMeta(.scanMode, value: mode.rawValue)
    }

    // MARK: - Protocol Config Storage (`protocol_config`)

    public func loadRawProtocolConfigJSON() async throws -> String? {
        try await dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT config_json FROM protocol_config WHERE id = 1")
        }
    }

    public func saveRawProtocolConfigJSON(_ json: String) async throws {
        let now = Date().timeIntervalSince1970
        try await dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO protocol_config (id, config_json, updated_at)
                VALUES (1, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    config_json = excluded.config_json,
                    updated_at = excluded.updated_at
                """,
                arguments: [json, now]
            )
        }
    }

    // MARK: - App Metadata (`app_meta`)

    public func getMeta(_ key: AppMetaKey) async throws -> String? {
        try await dbPool.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT value FROM app_meta WHERE key = ?",
                arguments: [key.rawValue]
            )
        }
    }

    public func setMeta(_ key: AppMetaKey, value: String) async throws {
        let now = Date().timeIntervalSince1970
        try await dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO app_meta (key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET
                    value = excluded.value,
                    updated_at = excluded.updated_at
                """,
                arguments: [key.rawValue, value, now]
            )
        }
    }

    public func deleteMeta(_ key: AppMetaKey) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM app_meta WHERE key = ?", arguments: [key.rawValue])
        }
    }

    // MARK: - Helpers

    private static func decodeCandle(from row: Row) -> ClosedCandle? {
        let tfRaw: Int = row["timeframe_sec"]
        let payoutSourceRaw: String = row["payout_source"]
        let rawOpenTime: Double = row["open_time"]
        guard
            rawOpenTime.isFinite,
            let timeframe = Timeframe(rawValue: tfRaw),
            let payoutSource = PayoutSource(rawValue: payoutSourceRaw)
        else {
            return nil
        }

        return ClosedCandle(
            symbol: row["symbol"],
            timeframe: timeframe,
            openTime: Double(Int64(rawOpenTime.rounded())),
            open: row["open"],
            high: row["high"],
            low: row["low"],
            close: row["close"],
            payoutPct: row["payout_pct"],
            payoutSource: payoutSource,
            priceAtT0: row["price_at_t0"],
            priceAtT05: row["price_at_t05"],
            priceAtT10: row["price_at_t10"],
            priceAtT20: row["price_at_t20"],
            second55Price: row["second_55_price"]
        )
    }
}
