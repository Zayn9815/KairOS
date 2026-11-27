import Foundation

/// 5-State Anti-Tilt & Psychology SessionRiskGuard actor backed by an isolated
/// `LedgerStore<Mode>` (`RealMode` or `DemoMode`).
///
/// States:
/// 1. `active`: Quarter-Kelly guidance capped at `<= 2.0%` (`0%` if `p <= p_BE`).
/// 2. `cautionHalfSize`: At `2` consecutive losses, `-2.5%` daily drawdown, OR `riskGuardBlind`
///    -> halves stake badge and raises EV floor to `+4.0%`.
/// 3. `cooldownLocked`: At `3` consecutive losses OR passive stake increase `> 1.35x` after a loss
///    (Anti-Martingale breaker) -> mutes HUD/haptics for 30–60 minutes via Triple-Anchor lockout.
/// 4. `dailyStopLocked`: At `-5.0%` daily PnL OR `10` daily trades -> locked until 00:00 UTC rollover.
/// 5. `dailyProfitLocked`: At `+6.0%` daily PnL OR `40%` giveback from a peak `>= +4.0%` -> locked until rollover.
public actor SessionRiskGuard<Mode: LedgerMode>: SessionRiskGuarding {
    public static var normalMinEV: Double { 0.020 }
    public static var cautionMinEV: Double { 0.040 }
    public static var maxQuarterKellyCap: Double { 0.020 }
    public static var antiMartingaleRatioThreshold: Double { 1.35 }
    public static var cooldownDurationSeconds: TimeInterval { 45.0 * 60.0 }
    public static var maxDailyTrades: Int { 10 }
    public static var cautionDrawdownPct: Double { -0.025 }
    public static var dailyStopLossPct: Double { -0.050 }
    public static var dailyProfitTargetPct: Double { 0.060 }
    public static var profitPeakActivationPct: Double { 0.040 }
    public static var profitGivebackRatio: Double { 0.40 }

    private let ledgerStore: LedgerStore<Mode>
    private var activeAnchor: LockoutAnchor?
    private var startingEquity: Double = 0.0
    private var currentEquity: Double = 0.0
    private var peakEquity: Double = 0.0
    private var tradesToday: Int = 0
    private var consecutiveLosses: Int = 0
    private var lastLossStake: Double?
    private var trackedUTCDay: String = ""

    public init(ledgerStore: LedgerStore<Mode>) {
        self.ledgerStore = ledgerStore
    }

    public func hydrate(nowServerEpoch: TimeInterval? = nil) async throws {
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        trackedUTCDay = utcDay
        let summary = try await ledgerStore.loadDailyEquitySummary(for: utcDay)
        startingEquity = summary.startingEquity
        currentEquity = summary.currentEquity
        peakEquity = summary.peakEquity
        tradesToday = summary.tradesToday
        consecutiveLosses = summary.consecutiveLosses
        lastLossStake = summary.lastLossStake
        activeAnchor = try await ledgerStore.loadLockoutAnchor()
    }

    public func syncAccountBalance(_ balance: Double, nowServerEpoch: TimeInterval? = nil) async throws {
        guard balance.isFinite, balance > 0 else { return }
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        if utcDay != trackedUTCDay {
            trackedUTCDay = utcDay
            startingEquity = balance
            currentEquity = balance
            peakEquity = balance
            tradesToday = 0
            consecutiveLosses = 0
            lastLossStake = nil
        } else {
            if startingEquity <= 0 { startingEquity = balance }
            currentEquity = balance
            peakEquity = max(peakEquity, balance)
        }
        try await ledgerStore.upsertDailyEquitySnapshot(
            utcDay: utcDay,
            startingEquity: startingEquity,
            currentEquity: currentEquity,
            peakEquity: peakEquity,
            tradesToday: tradesToday,
            consecutiveLosses: consecutiveLosses,
            lastLossStake: lastLossStake
        )
    }

    public func currentState(
        nowServerEpoch: TimeInterval?,
        healthState: TelemetryHealthState
    ) -> SessionRiskState {
        evaluateStakeGuidance(
            winProb: 0.58,
            payoutDecimal: 0.85,
            nowServerEpoch: nowServerEpoch,
            healthState: healthState
        )
    }

    public func evaluateStakeGuidance(
        winProb: Double,
        payoutDecimal: Double,
        nowServerEpoch: TimeInterval?,
        healthState: TelemetryHealthState
    ) -> SessionRiskState {
        // 1. Active tamper-resistant lockout check
        if let anchor = activeAnchor {
            if LockoutAnchorValidator.isLocked(anchor: anchor, nowServerEpoch: nowServerEpoch) {
                return lockState(for: anchor)
            } else {
                activeAnchor = nil
                let store = ledgerStore
                Task { try? await store.saveLockoutAnchor(nil) }
            }
        }

        let baseKelly = StatisticalCalibration.quarterKellyFraction(
            winProb: winProb,
            payoutDecimal: payoutDecimal
        )

        // 2. Caution Half-Size triggers: 2 consecutive losses, -2.5% daily drawdown, or riskGuardBlind
        let dailyReturn = dailyPnLFraction()
        let isBlind: Bool
        if case .riskGuardBlind = healthState { isBlind = true } else { isBlind = false }

        if consecutiveLosses >= 2 || dailyReturn <= Self.cautionDrawdownPct || isBlind {
            return .cautionHalfSize(
                recommendedStakeFraction: min(baseKelly * 0.5, Self.maxQuarterKellyCap * 0.5),
                minEVRequired: Self.cautionMinEV
            )
        }

        return .active(recommendedStakeFraction: min(baseKelly, Self.maxQuarterKellyCap))
    }

    public func onPassiveOrderOpened(
        stake: Double,
        equity: Double,
        nowServerEpoch: TimeInterval?
    ) async throws -> SessionRiskState {
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        if utcDay != trackedUTCDay {
            trackedUTCDay = utcDay
            startingEquity = equity > 0 ? equity : startingEquity
            currentEquity = startingEquity
            peakEquity = startingEquity
            tradesToday = 0
            consecutiveLosses = 0
            lastLossStake = nil
        }

        if startingEquity <= 0 && equity > 0 {
            startingEquity = equity
            currentEquity = equity
            peakEquity = equity
        }

        tradesToday += 1

        // Anti-Martingale Tilt Circuit Breaker: stake > 1.35x after a loss -> immediate cooldown lock
        if let prevLossStake = lastLossStake, prevLossStake > 0, stake > (prevLossStake * Self.antiMartingaleRatioThreshold) {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: Self.cooldownDurationSeconds,
                reason: .antiMartingaleTiltBreaker,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .cooldownLocked(anchor: anchor)
        }

        // Daily max trades hard stop (10 trades)
        if tradesToday >= Self.maxDailyTrades {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: LockoutAnchorValidator.secondsUntilNextUTCRollover(from: epoch),
                reason: .dailyMaxTrades,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .dailyStopLocked(anchor: anchor)
        }

        try await persistDailySummary(utcDay: utcDay)
        return currentState(nowServerEpoch: nowServerEpoch, healthState: .healthy)
    }

    public func onPassiveOrderClosed(
        profit: Double,
        isWin: Bool,
        equity: Double,
        nowServerEpoch: TimeInterval?
    ) async throws -> SessionRiskState {
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        if startingEquity <= 0 && equity > 0 {
            startingEquity = max(1.0, equity - profit)
        }
        currentEquity = equity > 0 ? equity : (currentEquity + profit)
        peakEquity = max(peakEquity, currentEquity)

        if isWin {
            consecutiveLosses = 0
            lastLossStake = nil
        } else {
            consecutiveLosses += 1
            if profit < 0 {
                lastLossStake = abs(profit)
            }
        }

        let dailyReturn = dailyPnLFraction()
        let peakReturn = startingEquity > 0 ? (peakEquity - startingEquity) / startingEquity : 0.0

        // Check Daily Stop Loss (-5.0%)
        if dailyReturn <= Self.dailyStopLossPct {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: LockoutAnchorValidator.secondsUntilNextUTCRollover(from: epoch),
                reason: .dailyStopLoss,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .dailyStopLocked(anchor: anchor)
        }

        // Check Daily Profit Target (+6.0%) or 40% Giveback from peak >= +4.0%
        let hitProfitTarget = dailyReturn >= Self.dailyProfitTargetPct
        let hitGiveback = peakReturn >= Self.profitPeakActivationPct
            && ((peakReturn - dailyReturn) / peakReturn) >= Self.profitGivebackRatio

        if hitProfitTarget || hitGiveback {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: LockoutAnchorValidator.secondsUntilNextUTCRollover(from: epoch),
                reason: hitProfitTarget ? .dailyProfitTarget : .profitGivebackGuard,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .dailyProfitLocked(anchor: anchor)
        }

        // Check 3 Consecutive Losses Cooldown Lock (45m)
        if consecutiveLosses >= 3 {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: Self.cooldownDurationSeconds,
                reason: .consecutiveLosses,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .cooldownLocked(anchor: anchor)
        }

        try await persistDailySummary(utcDay: utcDay)
        return currentState(nowServerEpoch: nowServerEpoch, healthState: .healthy)
    }

    public func metricsSnapshot() -> (
        startingEquity: Double,
        currentEquity: Double,
        peakEquity: Double,
        dailyPnLPct: Double,
        tradesToday: Int,
        consecutiveLosses: Int,
        activeAnchor: LockoutAnchor?
    ) {
        (startingEquity, currentEquity, peakEquity, dailyPnLFraction(), tradesToday, consecutiveLosses, activeAnchor)
    }

    private func dailyPnLFraction() -> Double {
        guard startingEquity > 0 else { return 0.0 }
        return (currentEquity - startingEquity) / startingEquity
    }

    private func persistDailySummary(utcDay: String) async throws {
        try await ledgerStore.upsertDailyEquitySnapshot(
            utcDay: utcDay,
            startingEquity: startingEquity,
            currentEquity: currentEquity,
            peakEquity: peakEquity,
            tradesToday: tradesToday,
            consecutiveLosses: consecutiveLosses,
            lastLossStake: lastLossStake
        )
    }

    private func lockState(for anchor: LockoutAnchor) -> SessionRiskState {
        switch anchor.reason {
        case .consecutiveLosses, .antiMartingaleTiltBreaker:
            return .cooldownLocked(anchor: anchor)
        case .dailyStopLoss, .dailyMaxTrades:
            return .dailyStopLocked(anchor: anchor)
        case .dailyProfitTarget, .profitGivebackGuard:
            return .dailyProfitLocked(anchor: anchor)
        }
    }
}
