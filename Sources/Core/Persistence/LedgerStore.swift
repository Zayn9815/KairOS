import Foundation
import GRDB

// MARK: - Section 9.5 Phantom-Typed Ledger Contracts

public protocol LedgerMode: Sendable {
    static var isDemoFlag: Int { get }
    static var databaseFilename: String { get }
}

public enum RealMode: LedgerMode {
    public static let isDemoFlag: Int = 0
    public static let databaseFilename: String = "ledger_real.sqlite"
}

public enum DemoMode: LedgerMode {
    public static let isDemoFlag: Int = 1
    public static let databaseFilename: String = "ledger_demo.sqlite"
}

public struct PassiveFillRecord: Sendable, Equatable, Identifiable {
    public var id: String { orderID }
    public let orderID: String
    public let symbol: String
    public let direction: TradeDirection
    public let stake: Double
    public let openTime: TimeInterval
    public let expiryTime: TimeInterval
    public let profit: Double?
    public let isWin: Bool?
    public let isDemo: Bool

    public init(
        orderID: String,
        symbol: String,
        direction: TradeDirection,
        stake: Double,
        openTime: TimeInterval,
        expiryTime: TimeInterval,
        profit: Double?,
        isWin: Bool?,
        isDemo: Bool
    ) {
        self.orderID = orderID
        self.symbol = symbol
        self.direction = direction
        self.stake = stake
        self.openTime = openTime
        self.expiryTime = expiryTime
        self.profit = profit
        self.isWin = isWin
        self.isDemo = isDemo
    }
}

/// Pools 3 & 4: Physically isolated Real (`ledger_real.sqlite`) and Demo (`ledger_demo.sqlite`)
/// passive trade fills, daily equity curve, and SessionRiskGuard lockout state.
public protocol LedgerStoring<Mode>: Actor {
    associatedtype Mode: LedgerMode
    func recordPassiveFill(orderID: String, symbol: String, direction: TradeDirection, stake: Double, openTime: TimeInterval, expiryTime: TimeInterval) throws
    func settlePassiveFill(orderID: String, profit: Double, isWin: Bool) throws
    func loadDailyEquitySummary(for utcDay: String) throws -> (startingEquity: Double, currentEquity: Double, peakEquity: Double, tradesToday: Int, consecutiveLosses: Int, lastLossStake: Double?)
    func saveLockoutAnchor(_ anchor: LockoutAnchor?) throws
    func loadLockoutAnchor() throws -> LockoutAnchor?
}

/// Phantom-typed actor guaranteeing compile-time and SQLite `CHECK` isolation between
/// Real (`is_demo = 0`) and Demo (`is_demo = 1`) brokerage ledgers.
public actor LedgerStore<Mode: LedgerMode>: LedgerStoring {
    private let dbPool: DatabasePool

    public init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    public static func makeMigrator() -> DatabaseMigrator {
        let flag = Mode.isDemoFlag
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_ledger_mode_\(flag)") { db in
            try db.execute(sql: """
                CREATE TABLE passive_fills (
                    order_id TEXT PRIMARY KEY NOT NULL,
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(flag)),
                    symbol TEXT NOT NULL,
                    direction TEXT NOT NULL,
                    stake REAL NOT NULL,
                    open_time REAL NOT NULL,
                    expiry_time REAL NOT NULL,
                    utc_day TEXT NOT NULL,
                    profit REAL,
                    is_win INTEGER,
                    settled_at REAL
                );
                CREATE INDEX idx_passive_fills_day_time
                    ON passive_fills (utc_day, open_time DESC);

                CREATE TABLE daily_equity (
                    utc_day TEXT PRIMARY KEY NOT NULL,
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(flag)),
                    starting_equity REAL NOT NULL,
                    current_equity REAL NOT NULL,
                    peak_equity REAL NOT NULL,
                    trades_today INTEGER NOT NULL DEFAULT 0,
                    consecutive_losses INTEGER NOT NULL DEFAULT 0,
                    last_loss_stake REAL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE risk_lockout_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(flag)),
                    anchor_json TEXT,
                    updated_at REAL NOT NULL
                );
                """)
        }

        migrator.registerMigration("v2_recovery_state_\(flag)") { db in
            try db.execute(sql: """
                ALTER TABLE daily_equity ADD COLUMN recovery_policy TEXT NOT NULL DEFAULT 'singleSniper';
                ALTER TABLE daily_equity ADD COLUMN recovery_step INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE daily_equity ADD COLUMN pending_recovery_symbol TEXT;
                ALTER TABLE daily_equity ADD COLUMN pending_recovery_base_stake REAL;
                ALTER TABLE daily_equity ADD COLUMN pending_recovery_multiplier REAL;
                """)
        }

        return migrator
    }

    // MARK: - Passive Trade Fills

    public func recordPassiveFill(
        orderID: String,
        symbol: String,
        direction: TradeDirection,
        stake: Double,
        openTime: TimeInterval,
        expiryTime: TimeInterval
    ) throws {
        let utcDay = Self.utcDayString(for: openTime)
        let now = Date().timeIntervalSince1970
        let flag = Mode.isDemoFlag

        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO passive_fills (
                    order_id, is_demo, symbol, direction, stake,
                    open_time, expiry_time, utc_day, profit, is_win, settled_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL)
                """,
                arguments: [
                    orderID,
                    flag,
                    symbol,
                    direction.rawValue,
                    stake,
                    openTime,
                    expiryTime,
                    utcDay,
                ]
            )

            if db.changesCount > 0 {
                try db.execute(
                    sql: """
                    INSERT INTO daily_equity (
                        utc_day, is_demo, starting_equity, current_equity, peak_equity,
                        trades_today, consecutive_losses, last_loss_stake, updated_at
                    ) VALUES (?, ?, 0.0, 0.0, 0.0, 1, 0, NULL, ?)
                    ON CONFLICT(utc_day) DO UPDATE SET
                        trades_today = daily_equity.trades_today + 1,
                        updated_at = excluded.updated_at
                    """,
                    arguments: [utcDay, flag, now]
                )
            }
        }
    }

    public func settlePassiveFill(orderID: String, profit: Double, isWin: Bool) throws {
        let now = Date().timeIntervalSince1970
        let isTie = abs(profit) < 1e-9
        try dbPool.write { db in
            let existing = try Row.fetchOne(
                db,
                sql: "SELECT utc_day, stake, settled_at FROM passive_fills WHERE order_id = ?",
                arguments: [orderID]
            )

            let isWinArg: Int? = isTie ? nil : (isWin ? 1 : 0)
            try db.execute(
                sql: """
                UPDATE passive_fills
                SET profit = ?, is_win = ?, settled_at = ?
                WHERE order_id = ?
                """,
                arguments: [profit, isWinArg, now, orderID]
            )

            guard let row = existing, (row["settled_at"] as Double?) == nil else {
                return
            }

            // Tie / draw (|profit| < 1e-9) is strictly neutral
            if isTie {
                return
            }

            let utcDay: String = row["utc_day"]
            let stake: Double = row["stake"]

            if isWin {
                try db.execute(
                    sql: """
                    UPDATE daily_equity
                    SET current_equity = current_equity + ?,
                        peak_equity = MAX(peak_equity, current_equity + ?),
                        consecutive_losses = 0,
                        last_loss_stake = NULL,
                        updated_at = ?
                    WHERE utc_day = ?
                    """,
                    arguments: [profit, profit, now, utcDay]
                )
            } else {
                try db.execute(
                    sql: """
                    UPDATE daily_equity
                    SET current_equity = current_equity + ?,
                        consecutive_losses = consecutive_losses + 1,
                        last_loss_stake = ?,
                        updated_at = ?
                    WHERE utc_day = ?
                    """,
                    arguments: [profit, stake, now, utcDay]
                )
            }
        }
    }

    public func upsertDailyEquitySnapshot(
        utcDay: String,
        startingEquity: Double,
        currentEquity: Double,
        peakEquity: Double,
        tradesToday: Int,
        consecutiveLosses: Int,
        lastLossStake: Double?,
        recoveryPolicy: RecoveryPolicy = .singleSniper,
        recoveryStep: RecoveryStep = .base,
        pendingRecoverySymbol: String? = nil,
        pendingRecoveryBaseStake: Double? = nil,
        pendingRecoveryMultiplier: Double? = nil
    ) throws {
        let now = Date().timeIntervalSince1970
        let flag = Mode.isDemoFlag
        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO daily_equity (
                    utc_day, is_demo, starting_equity, current_equity, peak_equity,
                    trades_today, consecutive_losses, last_loss_stake, updated_at,
                    recovery_policy, recovery_step, pending_recovery_symbol,
                    pending_recovery_base_stake, pending_recovery_multiplier
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(utc_day) DO UPDATE SET
                    starting_equity = excluded.starting_equity,
                    current_equity = excluded.current_equity,
                    peak_equity = MAX(daily_equity.peak_equity, excluded.peak_equity),
                    trades_today = excluded.trades_today,
                    consecutive_losses = excluded.consecutive_losses,
                    last_loss_stake = excluded.last_loss_stake,
                    updated_at = excluded.updated_at,
                    recovery_policy = excluded.recovery_policy,
                    recovery_step = excluded.recovery_step,
                    pending_recovery_symbol = excluded.pending_recovery_symbol,
                    pending_recovery_base_stake = excluded.pending_recovery_base_stake,
                    pending_recovery_multiplier = excluded.pending_recovery_multiplier
                """,
                arguments: [
                    utcDay,
                    flag,
                    startingEquity,
                    currentEquity,
                    peakEquity,
                    tradesToday,
                    consecutiveLosses,
                    lastLossStake,
                    now,
                    recoveryPolicy.rawValue,
                    recoveryStep.rawValue,
                    pendingRecoverySymbol,
                    pendingRecoveryBaseStake,
                    pendingRecoveryMultiplier,
                ]
            )
        }
    }

    public func loadDailyEquitySummary(for utcDay: String) throws -> (
        startingEquity: Double,
        currentEquity: Double,
        peakEquity: Double,
        tradesToday: Int,
        consecutiveLosses: Int,
        lastLossStake: Double?
    ) {
        try dbPool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT starting_equity, current_equity, peak_equity,
                       trades_today, consecutive_losses, last_loss_stake
                FROM daily_equity
                WHERE utc_day = ?
                """,
                arguments: [utcDay]
            ) else {
                return (0.0, 0.0, 0.0, 0, 0, nil)
            }
            return (
                startingEquity: row["starting_equity"],
                currentEquity: row["current_equity"],
                peakEquity: row["peak_equity"],
                tradesToday: row["trades_today"],
                consecutiveLosses: row["consecutive_losses"],
                lastLossStake: row["last_loss_stake"]
            )
        }
    }

    public func loadRecoveryState(for utcDay: String) throws -> (
        recoveryPolicy: RecoveryPolicy,
        recoveryStep: RecoveryStep,
        pendingRecoverySymbol: String?,
        pendingRecoveryBaseStake: Double?,
        pendingRecoveryMultiplier: Double?
    ) {
        try dbPool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT recovery_policy, recovery_step, pending_recovery_symbol,
                       pending_recovery_base_stake, pending_recovery_multiplier
                FROM daily_equity
                WHERE utc_day = ?
                """,
                arguments: [utcDay]
            ) else {
                return (.singleSniper, .base, nil, nil, nil)
            }
            let policyRaw: String = (row["recovery_policy"] as String?) ?? RecoveryPolicy.singleSniper.rawValue
            let stepRaw: Int = (row["recovery_step"] as Int?) ?? 0
            return (
                recoveryPolicy: RecoveryPolicy(rawValue: policyRaw) ?? .singleSniper,
                recoveryStep: RecoveryStep(rawValue: stepRaw) ?? .base,
                pendingRecoverySymbol: row["pending_recovery_symbol"],
                pendingRecoveryBaseStake: row["pending_recovery_base_stake"],
                pendingRecoveryMultiplier: row["pending_recovery_multiplier"]
            )
        }
    }

    public func recentPassiveFills(limit: Int = 50) throws -> [PassiveFillRecord] {
        guard limit > 0 else { return [] }
        return try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT order_id, is_demo, symbol, direction, stake,
                       open_time, expiry_time, profit, is_win
                FROM passive_fills
                ORDER BY open_time DESC
                LIMIT ?
                """,
                arguments: [limit]
            )
            return rows.compactMap { row in
                guard let direction = TradeDirection(rawValue: row["direction"] as String) else {
                    return nil
                }
                let isWinInt: Int? = row["is_win"]
                return PassiveFillRecord(
                    orderID: row["order_id"],
                    symbol: row["symbol"],
                    direction: direction,
                    stake: row["stake"],
                    openTime: row["open_time"],
                    expiryTime: row["expiry_time"],
                    profit: row["profit"],
                    isWin: isWinInt.map { $0 != 0 },
                    isDemo: (row["is_demo"] as Int) != 0
                )
            }
        }
    }

    public func totalFillCount() throws -> Int {
        try dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM passive_fills") ?? 0
        }
    }

    // MARK: - Triple-Anchor Lockout Persistence

    public func saveLockoutAnchor(_ anchor: LockoutAnchor?) throws {
        let now = Date().timeIntervalSince1970
        let flag = Mode.isDemoFlag
        let json: String?
        if let anchor {
            let data = try JSONEncoder().encode(anchor)
            json = String(data: data, encoding: .utf8)
        } else {
            json = nil
        }

        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO risk_lockout_state (id, is_demo, anchor_json, updated_at)
                VALUES (1, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    anchor_json = excluded.anchor_json,
                    updated_at = excluded.updated_at
                """,
                arguments: [flag, json, now]
            )
        }
    }

    public func loadLockoutAnchor() throws -> LockoutAnchor? {
        try dbPool.read { db in
            guard let json = try String.fetchOne(
                db,
                sql: "SELECT anchor_json FROM risk_lockout_state WHERE id = 1"
            ) else {
                return nil
            }
            return try JSONDecoder().decode(LockoutAnchor.self, from: Data(json.utf8))
        }
    }

    // MARK: - UTC Day Formatter

    public static func utcDayString(for epoch: TimeInterval) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

// MARK: - Compile-Time Isolated Demo Sandbox Reset

extension LedgerStore where Mode == DemoMode {
    /// Wipes ONLY `ledger_demo.sqlite`. Compile-time impossible to invoke on `LedgerStore<RealMode>`,
    /// and never touches `shadow_signals.sqlite` or `market_candles.sqlite`.
    public func resetDemoSandbox() throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM passive_fills")
            try db.execute(sql: "DELETE FROM daily_equity")
            try db.execute(sql: "DELETE FROM risk_lockout_state")
        }
    }
}
