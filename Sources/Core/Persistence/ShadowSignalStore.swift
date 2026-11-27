import Darwin
import Foundation
import GRDB

// MARK: - Section 9.5 Shadow Signal Contracts

public struct PooledCalibrationStats: Sendable, Equatable {
    public let pooledKey: PooledStrategyKey
    public let totalNonTie: Int
    public let wins: Int
    public let trailing20Wins: Int
    public let trailing20Count: Int
    public let consecutiveLosses: Int
    /// Triggered at <= 7/20 trailing wins OR >= 4 consecutive regime losses.
    public let isCoolingDownQuarantine: Bool
    /// Requires >= 15 shadow trades above p_BE + 0.05 to unmute.
    public let shadowRecoveryCount: Int
    public let shadowRecoveryWinRate: Double?
    public let wilsonLower95: Double
    public let wilsonUpper95: Double
    public let rawBinomialPValue: Double
    /// Evaluated strictly across M evaluated pooled buckets on selected pairs.
    public let holmAdjustedSignificant: Bool
    public let totalBucketsTestedM: Int
    /// Populated for `.currentCandle` buckets.
    public let repaintRate: Double?
    public let promotionStatus: StrategyPromotionStatus
    public let isAutoMuted: Bool

    public init(
        pooledKey: PooledStrategyKey,
        totalNonTie: Int,
        wins: Int,
        trailing20Wins: Int,
        trailing20Count: Int,
        consecutiveLosses: Int,
        isCoolingDownQuarantine: Bool,
        shadowRecoveryCount: Int,
        shadowRecoveryWinRate: Double?,
        wilsonLower95: Double,
        wilsonUpper95: Double,
        rawBinomialPValue: Double,
        holmAdjustedSignificant: Bool,
        totalBucketsTestedM: Int,
        repaintRate: Double?,
        promotionStatus: StrategyPromotionStatus,
        isAutoMuted: Bool
    ) {
        self.pooledKey = pooledKey
        self.totalNonTie = totalNonTie
        self.wins = wins
        self.trailing20Wins = trailing20Wins
        self.trailing20Count = trailing20Count
        self.consecutiveLosses = consecutiveLosses
        self.isCoolingDownQuarantine = isCoolingDownQuarantine
        self.shadowRecoveryCount = shadowRecoveryCount
        self.shadowRecoveryWinRate = shadowRecoveryWinRate
        self.wilsonLower95 = wilsonLower95
        self.wilsonUpper95 = wilsonUpper95
        self.rawBinomialPValue = rawBinomialPValue
        self.holmAdjustedSignificant = holmAdjustedSignificant
        self.totalBucketsTestedM = totalBucketsTestedM
        self.repaintRate = repaintRate
        self.promotionStatus = promotionStatus
        self.isAutoMuted = isAutoMuted
    }
}

public struct SymbolBreakdownStats: Sendable, Equatable {
    public let bucket: StrategyBucketKey
    public let totalNonTie: Int
    public let wins: Int
    public let trailing20Wins: Int
    public let trailing20Count: Int
    public let repaintRate: Double?
    public let isAutoMuted: Bool

    public init(
        bucket: StrategyBucketKey,
        totalNonTie: Int,
        wins: Int,
        trailing20Wins: Int,
        trailing20Count: Int,
        repaintRate: Double?,
        isAutoMuted: Bool
    ) {
        self.bucket = bucket
        self.totalNonTie = totalNonTie
        self.wins = wins
        self.trailing20Wins = trailing20Wins
        self.trailing20Count = trailing20Count
        self.repaintRate = repaintRate
        self.isAutoMuted = isAutoMuted
    }
}

/// Pool 2: Account-agnostic signal grading, repaint tracking, quarantine, Holm-Bonferroni,
/// and 3-stage promotion store (`shadow_signals.sqlite`).
public protocol ShadowSignalStoring: Actor {
    func recordSignal(_ signal: SignalCandidate) throws
    func updateLag1sPrice(signalID: UUID, priceLag1s: Double) throws
    func recordIntrabarCloseCheck(signalID: UUID, stillHeldAtCandleClose: Bool) throws
    func gradeExpiredSignals(symbol: String, expiryTime: TimeInterval, closePrice: Double) throws
    func pooledCalibrationStats(for key: PooledStrategyKey) throws -> PooledCalibrationStats
    func symbolBreakdownStats(for bucket: StrategyBucketKey) throws -> SymbolBreakdownStats
    func recomputePooledHolmBonferroniAndPromotions() throws
}

/// Pool 2 (`shadow_signals.sqlite`): Strictly account-agnostic (zero `is_demo` column).
/// Persists every shadow and confirmed signal keyed by `StrategyBucketKey` (graded on
/// resolved `effectiveExpiryHorizon`), dual-condition fast quarantine (<=7/20 OR 4 consecutive losses),
/// shadow recovery unmute (>= 15 trades > p_BE + 0.05), pooled Holm-Bonferroni FWER,
/// and 3-stage promotion states. Retained permanently.
public actor ShadowSignalStore: ShadowSignalStoring {
    public static let realPromotionMinimumNonTie = 200
    public static let holmFamilyWiseAlpha = 0.05
    public static let quarantineTrailingWindow = 20
    public static let quarantineTrailingMaxWins = 7
    public static let quarantineConsecutiveLossTrigger = 4
    public static let shadowRecoveryMinimumTrades = 15
    public static let shadowRecoveryBreakevenMargin = 0.05

    private let dbPool: DatabasePool

    public init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    public static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        // Account-agnostic schema: intentionally contains ZERO `is_demo` column.
        migrator.registerMigration("v1_initial_shadow_signals") { db in
            try db.execute(sql: """
                CREATE TABLE shadow_signals (
                    id TEXT PRIMARY KEY NOT NULL,
                    symbol TEXT NOT NULL,
                    market_kind TEXT NOT NULL,
                    signal_timeframe_sec INTEGER NOT NULL,
                    expiry_horizon_sec INTEGER NOT NULL,
                    strategy_id TEXT NOT NULL,
                    entry_mode TEXT NOT NULL,
                    direction TEXT NOT NULL,
                    candle_open_time REAL NOT NULL,
                    target_expiry_time REAL NOT NULL,
                    entry_price REAL NOT NULL,
                    entry_price_lag_1s REAL,
                    close_price REAL,
                    payout_decimal REAL NOT NULL,
                    setup_quality_score REAL NOT NULL,
                    calibrated_win_prob REAL NOT NULL,
                    expected_value REAL NOT NULL,
                    toxic_score REAL NOT NULL,
                    ou_half_life_bars REAL,
                    tick_source TEXT NOT NULL,
                    promotion_status TEXT NOT NULL,
                    is_shadow_only INTEGER NOT NULL,
                    outcome TEXT,
                    outcome_lag_1s TEXT,
                    did_repaint_at_close INTEGER,
                    created_at REAL NOT NULL,
                    graded_at REAL
                );
                CREATE INDEX idx_shadow_signals_pending
                    ON shadow_signals (symbol, target_expiry_time)
                    WHERE outcome IS NULL;
                CREATE INDEX idx_shadow_signals_pooled
                    ON shadow_signals (strategy_id, market_kind, expiry_horizon_sec, entry_mode, graded_at);
                CREATE INDEX idx_shadow_signals_bucket
                    ON shadow_signals (symbol, strategy_id, market_kind, signal_timeframe_sec, expiry_horizon_sec, entry_mode, graded_at);

                CREATE TABLE pooled_bucket_states (
                    strategy_id TEXT NOT NULL,
                    market_kind TEXT NOT NULL,
                    expiry_horizon_sec INTEGER NOT NULL,
                    entry_mode TEXT NOT NULL,
                    promotion_status TEXT NOT NULL DEFAULT 'shadowOnly',
                    lab_oos_win_rate REAL,
                    lab_oos_trades INTEGER NOT NULL DEFAULT 0,
                    is_cooling_down INTEGER NOT NULL DEFAULT 0,
                    quarantine_started_at REAL,
                    shadow_recovery_count INTEGER NOT NULL DEFAULT 0,
                    shadow_recovery_wins INTEGER NOT NULL DEFAULT 0,
                    is_auto_muted INTEGER NOT NULL DEFAULT 0,
                    raw_binomial_p_value REAL NOT NULL DEFAULT 1.0,
                    holm_adjusted_significant INTEGER NOT NULL DEFAULT 0,
                    total_buckets_tested_m INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (strategy_id, market_kind, expiry_horizon_sec, entry_mode)
                );
                """)
        }

        return migrator
    }

    // MARK: - Recording & Intrabar / Tap-Lag Updates

    public func recordSignal(_ signal: SignalCandidate) throws {
        let now = Date().timeIntervalSince1970
        let pooled = signal.bucket.pooledKey

        try dbPool.write { db in
            try Self.ensurePooledBucketRow(db: db, key: pooled, now: now)

            try db.execute(
                sql: """
                INSERT OR REPLACE INTO shadow_signals (
                    id, symbol, market_kind, signal_timeframe_sec, expiry_horizon_sec,
                    strategy_id, entry_mode, direction,
                    candle_open_time, target_expiry_time,
                    entry_price, entry_price_lag_1s, close_price,
                    payout_decimal, setup_quality_score, calibrated_win_prob,
                    expected_value, toxic_score, ou_half_life_bars, tick_source,
                    promotion_status, is_shadow_only,
                    outcome, outcome_lag_1s, did_repaint_at_close,
                    created_at, graded_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, NULL)
                """,
                arguments: [
                    signal.id.uuidString,
                    signal.bucket.symbol,
                    signal.bucket.marketKind.rawValue,
                    signal.bucket.signalTimeframe.rawValue,
                    signal.bucket.expiryHorizon.rawValue,
                    signal.bucket.strategyID.rawValue,
                    signal.bucket.entryMode.rawValue,
                    signal.direction.rawValue,
                    signal.candleOpenTime,
                    signal.targetExpiryTime,
                    signal.entryReferencePrice,
                    signal.payoutDecimal,
                    signal.setupQualityScore,
                    signal.calibratedWinProb,
                    signal.expectedValue,
                    signal.toxicScore,
                    signal.ouHalfLifeBars,
                    signal.tickSource.rawValue,
                    signal.promotionStatus.rawValue,
                    signal.isShadowOnly ? 1 : 0,
                    now,
                ]
            )
        }
    }

    public func updateLag1sPrice(signalID: UUID, priceLag1s: Double) throws {
        guard priceLag1s.isFinite, priceLag1s > 0 else { return }
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE shadow_signals SET entry_price_lag_1s = ? WHERE id = ?",
                arguments: [priceLag1s, signalID.uuidString]
            )
        }
    }

    public func recordIntrabarCloseCheck(signalID: UUID, stillHeldAtCandleClose: Bool) throws {
        let didRepaint = stillHeldAtCandleClose ? 0 : 1
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE shadow_signals SET did_repaint_at_close = ? WHERE id = ?",
                arguments: [didRepaint, signalID.uuidString]
            )
        }
    }

    // MARK: - Grading, Dual-Condition Quarantine & Shadow Recovery

    public func gradeExpiredSignals(symbol: String, expiryTime: TimeInterval, closePrice: Double) throws {
        guard closePrice.isFinite, closePrice > 0 else { return }
        let gradedAt = Date().timeIntervalSince1970

        try dbPool.write { db in
            let pendingRows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, strategy_id, market_kind, expiry_horizon_sec, entry_mode,
                       direction, entry_price, entry_price_lag_1s, payout_decimal
                FROM shadow_signals
                WHERE symbol = ? AND outcome IS NULL AND target_expiry_time <= ?
                ORDER BY target_expiry_time ASC, created_at ASC
                """,
                arguments: [symbol, expiryTime]
            )

            guard !pendingRows.isEmpty else { return }

            for row in pendingRows {
                let id: String = row["id"]
                let directionRaw: String = row["direction"]
                let entryPrice: Double = row["entry_price"]
                let entryPriceLag1s: Double? = row["entry_price_lag_1s"]
                let payoutDecimal: Double = row["payout_decimal"]

                guard
                    let direction = TradeDirection(rawValue: directionRaw),
                    let strategyID = StrategyID(rawValue: row["strategy_id"] as String),
                    let marketKind = MarketKind(rawValue: row["market_kind"] as String),
                    let expiryHorizon = ExpiryHorizon(rawValue: row["expiry_horizon_sec"] as Int),
                    let entryMode = EntryMode(rawValue: row["entry_mode"] as String)
                else {
                    continue
                }

                let outcome = Self.evaluateBinaryOutcome(
                    direction: direction,
                    entryPrice: entryPrice,
                    closePrice: closePrice
                )
                let outcomeLag1s = entryPriceLag1s.map {
                    Self.evaluateBinaryOutcome(direction: direction, entryPrice: $0, closePrice: closePrice)
                }

                try db.execute(
                    sql: """
                    UPDATE shadow_signals
                    SET close_price = ?, outcome = ?, outcome_lag_1s = ?, graded_at = ?
                    WHERE id = ?
                    """,
                    arguments: [closePrice, outcome, outcomeLag1s, gradedAt, id]
                )

                if outcome != "tie" {
                    let pooledKey = PooledStrategyKey(
                        strategyID: strategyID,
                        marketKind: marketKind,
                        expiryHorizon: expiryHorizon,
                        entryMode: entryMode
                    )
                    try Self.updateQuarantineState(
                        db: db,
                        pooledKey: pooledKey,
                        didWin: outcome == "win",
                        payoutDecimal: payoutDecimal,
                        now: gradedAt
                    )
                }
            }
        }
    }

    // MARK: - Strategy Lab Promotion Hook

    /// Unlocks Stage 2 (`demoForwardTesting`) after passing Strategy Lab Purged WF + Bootstrap.
    public func markLabPromotionPassed(
        for key: PooledStrategyKey,
        labOOSWinRate: Double,
        labOOSTrades: Int
    ) throws {
        let now = Date().timeIntervalSince1970
        try dbPool.write { db in
            try Self.ensurePooledBucketRow(db: db, key: key, now: now)
            try db.execute(
                sql: """
                UPDATE pooled_bucket_states
                SET promotion_status = CASE
                        WHEN promotion_status = 'realEligible' THEN 'realEligible'
                        ELSE 'demoForwardTesting'
                    END,
                    lab_oos_win_rate = ?,
                    lab_oos_trades = ?,
                    updated_at = ?
                WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                """,
                arguments: [
                    labOOSWinRate,
                    labOOSTrades,
                    now,
                    key.strategyID.rawValue,
                    key.marketKind.rawValue,
                    key.expiryHorizon.rawValue,
                    key.entryMode.rawValue,
                ]
            )
        }
    }

    // MARK: - Pooled Holm-Bonferroni FWER & Stage 3 Promotion Gate

    /// Recomputes exact one-sided binomial p-values across all `M` evaluated pooled buckets
    /// (excluding never-tested buckets and never dropping failed buckets from `M`), applies
    /// step-down Holm-Bonferroni correction at alpha = 0.05, and updates `realEligible` status.
    public func recomputePooledHolmBonferroniAndPromotions() throws {
        let now = Date().timeIntervalSince1970

        try dbPool.write { db in
            let evaluatedRows = try Row.fetchAll(
                db,
                sql: """
                SELECT strategy_id, market_kind, expiry_horizon_sec, entry_mode,
                       COUNT(*) AS total_non_tie,
                       SUM(CASE WHEN outcome = 'win' THEN 1 ELSE 0 END) AS wins,
                       AVG(1.0 / (1.0 + payout_decimal)) AS mean_p_be
                FROM shadow_signals
                WHERE outcome IN ('win', 'loss')
                GROUP BY strategy_id, market_kind, expiry_horizon_sec, entry_mode
                """
            )

            struct EvaluatedBucket {
                let key: PooledStrategyKey
                let totalNonTie: Int
                let wins: Int
                let pValue: Double
            }

            var buckets: [EvaluatedBucket] = []
            for row in evaluatedRows {
                guard
                    let strategyID = StrategyID(rawValue: row["strategy_id"] as String),
                    let marketKind = MarketKind(rawValue: row["market_kind"] as String),
                    let expiryHorizon = ExpiryHorizon(rawValue: row["expiry_horizon_sec"] as Int),
                    let entryMode = EntryMode(rawValue: row["entry_mode"] as String)
                else {
                    continue
                }

                let totalNonTie: Int = row["total_non_tie"]
                let wins: Int = row["wins"]
                let meanPBE: Double = row["mean_p_be"] ?? (1.0 / 1.85)
                let pVal = Self.exactBinomialUpperTailPValue(
                    wins: wins,
                    trials: totalNonTie,
                    nullProb: meanPBE
                )
                let key = PooledStrategyKey(
                    strategyID: strategyID,
                    marketKind: marketKind,
                    expiryHorizon: expiryHorizon,
                    entryMode: entryMode
                )
                try Self.ensurePooledBucketRow(db: db, key: key, now: now)
                buckets.append(EvaluatedBucket(key: key, totalNonTie: totalNonTie, wins: wins, pValue: pVal))
            }

            let m = buckets.count
            // Reset any rows with zero graded signals to reflect current M.
            try db.execute(
                sql: """
                UPDATE pooled_bucket_states
                SET raw_binomial_p_value = 1.0,
                    holm_adjusted_significant = 0,
                    total_buckets_tested_m = ?,
                    updated_at = ?
                """,
                arguments: [m, now]
            )

            guard m > 0 else { return }

            // Sort ascending by raw one-sided binomial p-value for step-down Holm-Bonferroni.
            let sorted = buckets.sorted { lhs, rhs in
                if lhs.pValue != rhs.pValue { return lhs.pValue < rhs.pValue }
                return lhs.key.strategyID.rawValue < rhs.key.strategyID.rawValue
            }

            var stepDownChainIntact = true
            for (index, bucket) in sorted.enumerated() {
                let rankJ = index + 1 // 1-based rank j in 1...M
                let threshold = Self.holmFamilyWiseAlpha / Double(m - rankJ + 1)
                if stepDownChainIntact && bucket.pValue <= threshold {
                    stepDownChainIntact = true
                } else {
                    stepDownChainIntact = false
                }
                let isSignificant = stepDownChainIntact

                let stateRow = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT promotion_status, is_cooling_down, is_auto_muted
                    FROM pooled_bucket_states
                    WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                    """,
                    arguments: [
                        bucket.key.strategyID.rawValue,
                        bucket.key.marketKind.rawValue,
                        bucket.key.expiryHorizon.rawValue,
                        bucket.key.entryMode.rawValue,
                    ]
                )

                let currentStatus = StrategyPromotionStatus(rawValue: stateRow?["promotion_status"] ?? "") ?? .shadowOnly
                let isCoolingDown = (stateRow?["is_cooling_down"] as Int? ?? 0) != 0
                let isAutoMuted = (stateRow?["is_auto_muted"] as Int? ?? 0) != 0

                var nextStatus = currentStatus
                if currentStatus == .demoForwardTesting || currentStatus == .realEligible {
                    let qualifiesForReal = bucket.totalNonTie >= Self.realPromotionMinimumNonTie
                        && isSignificant
                        && !isAutoMuted
                        && !isCoolingDown
                    nextStatus = qualifiesForReal ? .realEligible : .demoForwardTesting
                }

                try db.execute(
                    sql: """
                    UPDATE pooled_bucket_states
                    SET raw_binomial_p_value = ?,
                        holm_adjusted_significant = ?,
                        total_buckets_tested_m = ?,
                        promotion_status = ?,
                        updated_at = ?
                    WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                    """,
                    arguments: [
                        bucket.pValue,
                        isSignificant ? 1 : 0,
                        m,
                        nextStatus.rawValue,
                        now,
                        bucket.key.strategyID.rawValue,
                        bucket.key.marketKind.rawValue,
                        bucket.key.expiryHorizon.rawValue,
                        bucket.key.entryMode.rawValue,
                    ]
                )
            }
        }
    }

    // MARK: - Queries & Calibration Breakdowns

    public func pooledCalibrationStats(for key: PooledStrategyKey) throws -> PooledCalibrationStats {
        try dbPool.read { db in
            try Self.fetchPooledStats(db: db, key: key)
        }
    }

    public func allPooledStats() throws -> [PooledCalibrationStats] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT strategy_id, market_kind, expiry_horizon_sec, entry_mode
                FROM pooled_bucket_states
                ORDER BY strategy_id ASC, market_kind ASC, expiry_horizon_sec ASC, entry_mode ASC
                """
            )
            return try rows.compactMap { row in
                guard
                    let strategyID = StrategyID(rawValue: row["strategy_id"] as String),
                    let marketKind = MarketKind(rawValue: row["market_kind"] as String),
                    let expiryHorizon = ExpiryHorizon(rawValue: row["expiry_horizon_sec"] as Int),
                    let entryMode = EntryMode(rawValue: row["entry_mode"] as String)
                else {
                    return nil
                }
                let key = PooledStrategyKey(
                    strategyID: strategyID,
                    marketKind: marketKind,
                    expiryHorizon: expiryHorizon,
                    entryMode: entryMode
                )
                return try Self.fetchPooledStats(db: db, key: key)
            }
        }
    }

    public func symbolBreakdownStats(for bucket: StrategyBucketKey) throws -> SymbolBreakdownStats {
        try dbPool.read { db in
            let outcomes = try String.fetchAll(
                db,
                sql: """
                SELECT outcome
                FROM shadow_signals
                WHERE symbol = ? AND strategy_id = ? AND market_kind = ?
                  AND signal_timeframe_sec = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                  AND outcome IN ('win', 'loss')
                ORDER BY graded_at ASC, created_at ASC
                """,
                arguments: [
                    bucket.symbol,
                    bucket.strategyID.rawValue,
                    bucket.marketKind.rawValue,
                    bucket.signalTimeframe.rawValue,
                    bucket.expiryHorizon.rawValue,
                    bucket.entryMode.rawValue,
                ]
            )

            let totalNonTie = outcomes.count
            let wins = outcomes.reduce(0) { $0 + ($1 == "win" ? 1 : 0) }
            let trailing = outcomes.suffix(Self.quarantineTrailingWindow)
            let trailingWins = trailing.reduce(0) { $0 + ($1 == "win" ? 1 : 0) }

            let repaintRate: Double?
            if bucket.entryMode == .currentCandle {
                let repaintRow = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) AS checked,
                           SUM(CASE WHEN did_repaint_at_close = 1 THEN 1 ELSE 0 END) AS repainted
                    FROM shadow_signals
                    WHERE symbol = ? AND strategy_id = ? AND market_kind = ?
                      AND signal_timeframe_sec = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                      AND did_repaint_at_close IS NOT NULL
                    """,
                    arguments: [
                        bucket.symbol,
                        bucket.strategyID.rawValue,
                        bucket.marketKind.rawValue,
                        bucket.signalTimeframe.rawValue,
                        bucket.expiryHorizon.rawValue,
                        bucket.entryMode.rawValue,
                    ]
                )
                let checked: Int = repaintRow?["checked"] ?? 0
                let repainted: Int = repaintRow?["repainted"] ?? 0
                repaintRate = checked > 0 ? Double(repainted) / Double(checked) : nil
            } else {
                repaintRate = nil
            }

            let pooledState = try Row.fetchOne(
                db,
                sql: """
                SELECT is_auto_muted, is_cooling_down
                FROM pooled_bucket_states
                WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                """,
                arguments: [
                    bucket.strategyID.rawValue,
                    bucket.marketKind.rawValue,
                    bucket.expiryHorizon.rawValue,
                    bucket.entryMode.rawValue,
                ]
            )
            let isMuted = ((pooledState?["is_auto_muted"] as Int? ?? 0) != 0)
                || ((pooledState?["is_cooling_down"] as Int? ?? 0) != 0)

            return SymbolBreakdownStats(
                bucket: bucket,
                totalNonTie: totalNonTie,
                wins: wins,
                trailing20Wins: trailingWins,
                trailing20Count: trailing.count,
                repaintRate: repaintRate,
                isAutoMuted: isMuted
            )
        }
    }

    public func totalSignalCount() throws -> Int {
        try dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM shadow_signals") ?? 0
        }
    }

    // MARK: - Internal Quarantine & Statistical Helpers

    private static func ensurePooledBucketRow(db: Database, key: PooledStrategyKey, now: TimeInterval) throws {
        try db.execute(
            sql: """
            INSERT OR IGNORE INTO pooled_bucket_states (
                strategy_id, market_kind, expiry_horizon_sec, entry_mode, updated_at
            ) VALUES (?, ?, ?, ?, ?)
            """,
            arguments: [
                key.strategyID.rawValue,
                key.marketKind.rawValue,
                key.expiryHorizon.rawValue,
                key.entryMode.rawValue,
                now,
            ]
        )
    }

    private static func updateQuarantineState(
        db: Database,
        pooledKey: PooledStrategyKey,
        didWin: Bool,
        payoutDecimal: Double,
        now: TimeInterval
    ) throws {
        try Self.ensurePooledBucketRow(db: db, key: pooledKey, now: now)

        let stateRow = try Row.fetchOne(
            db,
            sql: """
            SELECT is_cooling_down, quarantine_started_at, shadow_recovery_count, shadow_recovery_wins
            FROM pooled_bucket_states
            WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
            """,
            arguments: [
                pooledKey.strategyID.rawValue,
                pooledKey.marketKind.rawValue,
                pooledKey.expiryHorizon.rawValue,
                pooledKey.entryMode.rawValue,
            ]
        )

        let isCoolingDown = (stateRow?["is_cooling_down"] as Int? ?? 0) != 0
        var recoveryCount: Int = stateRow?["shadow_recovery_count"] ?? 0
        var recoveryWins: Int = stateRow?["shadow_recovery_wins"] ?? 0

        if isCoolingDown {
            recoveryCount += 1
            if didWin { recoveryWins += 1 }

            let pBE = 1.0 / (1.0 + max(payoutDecimal, 0.01))
            let recoveryWR = Double(recoveryWins) / Double(recoveryCount)

            if recoveryCount >= Self.shadowRecoveryMinimumTrades
                && recoveryWR > (pBE + Self.shadowRecoveryBreakevenMargin)
            {
                try db.execute(
                    sql: """
                    UPDATE pooled_bucket_states
                    SET is_cooling_down = 0,
                        is_auto_muted = 0,
                        quarantine_started_at = NULL,
                        shadow_recovery_count = ?,
                        shadow_recovery_wins = ?,
                        updated_at = ?
                    WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                    """,
                    arguments: [
                        recoveryCount,
                        recoveryWins,
                        now,
                        pooledKey.strategyID.rawValue,
                        pooledKey.marketKind.rawValue,
                        pooledKey.expiryHorizon.rawValue,
                        pooledKey.entryMode.rawValue,
                    ]
                )
            } else {
                try db.execute(
                    sql: """
                    UPDATE pooled_bucket_states
                    SET shadow_recovery_count = ?,
                        shadow_recovery_wins = ?,
                        updated_at = ?
                    WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                    """,
                    arguments: [
                        recoveryCount,
                        recoveryWins,
                        now,
                        pooledKey.strategyID.rawValue,
                        pooledKey.marketKind.rawValue,
                        pooledKey.expiryHorizon.rawValue,
                        pooledKey.entryMode.rawValue,
                    ]
                )
            }
            return
        }

        // Active (not yet quarantined): evaluate dual-condition fast quarantine
        let recentOutcomes = try String.fetchAll(
            db,
            sql: """
            SELECT outcome
            FROM shadow_signals
            WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
              AND outcome IN ('win', 'loss')
            ORDER BY graded_at DESC, created_at DESC
            LIMIT ?
            """,
            arguments: [
                pooledKey.strategyID.rawValue,
                pooledKey.marketKind.rawValue,
                pooledKey.expiryHorizon.rawValue,
                pooledKey.entryMode.rawValue,
                Self.quarantineTrailingWindow,
            ]
        )

        var consecutiveLosses = 0
        for item in recentOutcomes {
            if item == "loss" {
                consecutiveLosses += 1
            } else {
                break
            }
        }

        let trailingCount = recentOutcomes.count
        let trailingWins = recentOutcomes.reduce(0) { $0 + ($1 == "win" ? 1 : 0) }

        let hitConsecutiveLossTrigger = consecutiveLosses >= Self.quarantineConsecutiveLossTrigger
        let hitTrailingWindowTrigger = trailingCount >= Self.quarantineTrailingWindow
            && trailingWins <= Self.quarantineTrailingMaxWins

        if hitConsecutiveLossTrigger || hitTrailingWindowTrigger {
            try db.execute(
                sql: """
                UPDATE pooled_bucket_states
                SET is_cooling_down = 1,
                    is_auto_muted = 1,
                    quarantine_started_at = ?,
                    shadow_recovery_count = 0,
                    shadow_recovery_wins = 0,
                    updated_at = ?
                WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                """,
                arguments: [
                    now,
                    now,
                    pooledKey.strategyID.rawValue,
                    pooledKey.marketKind.rawValue,
                    pooledKey.expiryHorizon.rawValue,
                    pooledKey.entryMode.rawValue,
                ]
            )
        }
    }

    private static func fetchPooledStats(db: Database, key: PooledStrategyKey) throws -> PooledCalibrationStats {
        let outcomes = try String.fetchAll(
            db,
            sql: """
            SELECT outcome
            FROM shadow_signals
            WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
              AND outcome IN ('win', 'loss')
            ORDER BY graded_at ASC, created_at ASC
            """,
            arguments: [
                key.strategyID.rawValue,
                key.marketKind.rawValue,
                key.expiryHorizon.rawValue,
                key.entryMode.rawValue,
            ]
        )

        let totalNonTie = outcomes.count
        let wins = outcomes.reduce(0) { $0 + ($1 == "win" ? 1 : 0) }
        let trailing = outcomes.suffix(Self.quarantineTrailingWindow)
        let trailingWins = trailing.reduce(0) { $0 + ($1 == "win" ? 1 : 0) }

        var consecutiveLosses = 0
        for item in outcomes.reversed() {
            if item == "loss" {
                consecutiveLosses += 1
            } else {
                break
            }
        }

        let stateRow = try Row.fetchOne(
            db,
            sql: """
            SELECT promotion_status, is_cooling_down, shadow_recovery_count, shadow_recovery_wins,
                   is_auto_muted, raw_binomial_p_value, holm_adjusted_significant, total_buckets_tested_m
            FROM pooled_bucket_states
            WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
            """,
            arguments: [
                key.strategyID.rawValue,
                key.marketKind.rawValue,
                key.expiryHorizon.rawValue,
                key.entryMode.rawValue,
            ]
        )

        let promotionStatus = StrategyPromotionStatus(rawValue: stateRow?["promotion_status"] ?? "") ?? .shadowOnly
        let isCoolingDown = (stateRow?["is_cooling_down"] as Int? ?? 0) != 0
        let recoveryCount: Int = stateRow?["shadow_recovery_count"] ?? 0
        let recoveryWins: Int = stateRow?["shadow_recovery_wins"] ?? 0
        let recoveryWR: Double? = recoveryCount > 0 ? Double(recoveryWins) / Double(recoveryCount) : nil
        let isAutoMuted = (stateRow?["is_auto_muted"] as Int? ?? 0) != 0
        let rawP: Double = stateRow?["raw_binomial_p_value"] ?? 1.0
        let holmSig = (stateRow?["holm_adjusted_significant"] as Int? ?? 0) != 0
        let testedM: Int = stateRow?["total_buckets_tested_m"] ?? 0

        let repaintRate: Double?
        if key.entryMode == .currentCandle {
            let repaintRow = try Row.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) AS checked,
                       SUM(CASE WHEN did_repaint_at_close = 1 THEN 1 ELSE 0 END) AS repainted
                FROM shadow_signals
                WHERE strategy_id = ? AND market_kind = ? AND expiry_horizon_sec = ? AND entry_mode = ?
                  AND did_repaint_at_close IS NOT NULL
                """,
                arguments: [
                    key.strategyID.rawValue,
                    key.marketKind.rawValue,
                    key.expiryHorizon.rawValue,
                    key.entryMode.rawValue,
                ]
            )
            let checked: Int = repaintRow?["checked"] ?? 0
            let repainted: Int = repaintRow?["repainted"] ?? 0
            repaintRate = checked > 0 ? Double(repainted) / Double(checked) : nil
        } else {
            repaintRate = nil
        }

        let wilson = Self.wilson95Interval(wins: wins, trials: totalNonTie)

        return PooledCalibrationStats(
            pooledKey: key,
            totalNonTie: totalNonTie,
            wins: wins,
            trailing20Wins: trailingWins,
            trailing20Count: trailing.count,
            consecutiveLosses: consecutiveLosses,
            isCoolingDownQuarantine: isCoolingDown,
            shadowRecoveryCount: recoveryCount,
            shadowRecoveryWinRate: recoveryWR,
            wilsonLower95: wilson.lower,
            wilsonUpper95: wilson.upper,
            rawBinomialPValue: rawP,
            holmAdjustedSignificant: holmSig,
            totalBucketsTestedM: testedM,
            repaintRate: repaintRate,
            promotionStatus: promotionStatus,
            isAutoMuted: isAutoMuted
        )
    }

    private static func evaluateBinaryOutcome(
        direction: TradeDirection,
        entryPrice: Double,
        closePrice: Double
    ) -> String {
        let delta = closePrice - entryPrice
        if abs(delta) <= 1e-12 { return "tie" }
        switch direction {
        case .call: return delta > 0 ? "win" : "loss"
        case .put: return delta < 0 ? "win" : "loss"
        }
    }

    /// Computes the Wilson 95% score confidence interval for a binomial proportion.
    public static func wilson95Interval(wins: Int, trials: Int) -> (lower: Double, upper: Double) {
        guard trials > 0 else { return (0.0, 1.0) }
        let n = Double(trials)
        let p = Double(max(0, min(wins, trials))) / n
        let z = 1.959963984540054
        let z2 = z * z
        let denom = 1.0 + z2 / n
        let center = (p + z2 / (2.0 * n)) / denom
        let margin = (z * sqrt((p * (1.0 - p) + z2 / (4.0 * n)) / n)) / denom
        return (max(0.0, center - margin), min(1.0, center + margin))
    }

    /// Exact one-sided upper-tail binomial p-value: P(X >= wins | n = trials, p = nullProb),
    /// evaluated in log-space via `lgamma` for full numerical stability at large N.
    public static func exactBinomialUpperTailPValue(wins: Int, trials: Int, nullProb: Double) -> Double {
        guard trials > 0 else { return 1.0 }
        let clampedP = max(1e-9, min(1.0 - 1e-9, nullProb))
        if wins <= 0 { return 1.0 }
        if wins > trials { return 0.0 }

        let logP = log(clampedP)
        let logQ = log(1.0 - clampedP)
        let logNFact = Self.logGamma(Double(trials + 1))

        var logTerms: [Double] = []
        logTerms.reserveCapacity(trials - wins + 1)
        var maxLogTerm = -Double.infinity

        for k in wins...trials {
            let logChoose = logNFact - Self.logGamma(Double(k + 1)) - Self.logGamma(Double(trials - k + 1))
            let term = logChoose + Double(k) * logP + Double(trials - k) * logQ
            logTerms.append(term)
            if term > maxLogTerm { maxLogTerm = term }
        }

        var sumExp = 0.0
        for term in logTerms {
            sumExp += exp(term - maxLogTerm)
        }
        let result = exp(maxLogTerm + log(sumExp))
        if !result.isFinite { return 1.0 }
        return max(0.0, min(1.0, result))
    }

    private static func logGamma(_ x: Double) -> Double {
        let (value, _): (Double, Int) = Darwin.lgamma(x)
        return value
    }
}
