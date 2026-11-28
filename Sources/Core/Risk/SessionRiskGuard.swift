import Foundation

public struct PendingRecoveryContext: Sendable, Codable, Equatable {
    public let symbol: String
    public let baseStake: Double
    public let recommendedMultiplier: Double

    public init(symbol: String, baseStake: Double, recommendedMultiplier: Double) {
        self.symbol = symbol
        self.baseStake = baseStake
        self.recommendedMultiplier = recommendedMultiplier
    }
}

public struct RecoveryStep1Decision: Sendable, Equatable {
    public let isEligible: Bool
    public let multiplier: Double?
    public let cycleEV: Double?
    public let reason: String?

    public init(isEligible: Bool, multiplier: Double?, cycleEV: Double?, reason: String?) {
        self.isEligible = isEligible
        self.multiplier = multiplier
        self.cycleEV = cycleEV
        self.reason = reason
    }
}

/// KairOS v2 Dual-Policy Anti-Tilt & 1-Step Recovery `SessionRiskGuard<Mode>` actor backed by
/// physically isolated `LedgerStore<RealMode>` or `LedgerStore<DemoMode>`.
///
/// Policies:
/// - **Mode A (`singleSniper`)**: Flat stake (`<= 2.0%`), soft banner `> 1.25x`, hard Anti-Martingale
///   tilt breaker `> 1.35x`, 2 consecutive losses -> `10m` cooldown, `-5.0%` daily DD stop.
/// - **Mode B (`oneStepRecovery`)**: Causal `P_2bar >= 0.82` + unified cycle `EV >= 0.025`, `N_eff >= 4`,
///   `r >= 0.50`, multiplier `min(2.30, (1+r)/r)` or `min(2.30, 1/r)`, `bankroll = min(startingEquity, currentEquity)`
///   with `(1 + m) * baseStake <= 0.05 * bankroll`, same-symbol `PendingRecoveryContext`, Step-2 tilt lockout,
///   failed Step-1 -> `15m` cooldown, `-6.0%` daily DD stop.
/// - Ties (`abs(profit) < 1e-9`) are strictly neutral.
public actor SessionRiskGuard<Mode: LedgerMode>: SessionRiskGuarding {
    // Computed static vars only (Swift 6 generic actor constraint: zero stored static let properties).
    public static var normalMinEV: Double { 0.025 }
    public static var cautionMinEV: Double { 0.040 }
    public static var maxQuarterKellyCap: Double { 0.020 }
    public static var softStakeBannerRatioThreshold: Double { 1.25 }
    public static var antiMartingaleRatioThreshold: Double { 1.35 }
    public static var modeACooldownSeconds: TimeInterval { 10.0 * 60.0 }
    public static var modeBStep1FailedCooldownSeconds: TimeInterval { 15.0 * 60.0 }
    public static var tiltBreakerCooldownSeconds: TimeInterval { 45.0 * 60.0 }
    public static var cooldownDurationSeconds: TimeInterval { 45.0 * 60.0 }
    public static var maxDailyTrades: Int { 10 }
    public static var cautionDrawdownPct: Double { -0.025 }
    public static var dailyStopLossPct: Double { -0.050 }
    public static var modeBDailyStopLossPct: Double { -0.060 }
    public static var dailyProfitTargetPct: Double { 0.060 }
    public static var profitPeakActivationPct: Double { 0.040 }
    public static var profitGivebackRatio: Double { 0.40 }
    public static var maxRecoveryMultiplier: Double { 2.30 }
    public static var maxRecoveryCycleRiskFraction: Double { 0.05 }
    public static var minRecoveryP2Bar: Double { 0.82 }
    public static var minRecoveryPayoutRatio: Double { 0.50 }

    private let ledgerStore: LedgerStore<Mode>
    private var activeAnchor: LockoutAnchor?
    private var startingEquity: Double = 0.0
    private var currentEquity: Double = 0.0
    private var peakEquity: Double = 0.0
    private var tradesToday: Int = 0
    private var consecutiveLosses: Int = 0
    private var lastLossStake: Double?
    private var trackedUTCDay: String = ""

    // KairOS v2 Recovery State
    private var recoveryPolicy: RecoveryPolicy = .singleSniper
    private var recoveryStep: RecoveryStep = .base
    private var pendingRecoveryContext: PendingRecoveryContext?
    private var softStakeWarningTriggered: Bool = false
    private var step1OrderInFlight: Bool = false
    private var lastFailedStep1Stake: Double?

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

        let rec = try await ledgerStore.loadRecoveryState(for: utcDay)
        recoveryPolicy = rec.recoveryPolicy
        recoveryStep = rec.recoveryStep
        if let sym = rec.pendingRecoverySymbol,
           let base = rec.pendingRecoveryBaseStake,
           let mult = rec.pendingRecoveryMultiplier,
           recoveryPolicy == .oneStepRecovery,
           recoveryStep == .step1
        {
            pendingRecoveryContext = PendingRecoveryContext(
                symbol: sym,
                baseStake: base,
                recommendedMultiplier: mult
            )
        } else {
            pendingRecoveryContext = nil
            recoveryStep = .base
        }

        activeAnchor = try await ledgerStore.loadLockoutAnchor()
    }

    /// Switches recovery policy; leaving Mode B resets `recoveryStep = .base` & clears `pendingRecoveryContext`.
    public func setRecoveryPolicy(_ newPolicy: RecoveryPolicy, nowServerEpoch: TimeInterval? = nil) async throws {
        recoveryPolicy = newPolicy
        if newPolicy != .oneStepRecovery {
            recoveryStep = .base
            pendingRecoveryContext = nil
            step1OrderInFlight = false
            lastFailedStep1Stake = nil
        }
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = trackedUTCDay.isEmpty ? LedgerStore<Mode>.utcDayString(for: epoch) : trackedUTCDay
        try await persistDailySummary(utcDay: utcDay)
    }

    public func currentRecoveryPolicy() -> RecoveryPolicy {
        recoveryPolicy
    }

    public func currentRecoveryStep() -> RecoveryStep {
        recoveryStep
    }

    public func pendingRecovery() -> PendingRecoveryContext? {
        pendingRecoveryContext
    }

    public func isSoftStakeWarningActive() -> Bool {
        softStakeWarningTriggered
    }

    /// Evaluates whether a Mode B 1-Step Recovery entry is mathematically permitted for `symbol`.
    public func evaluateRecoveryStep1Eligibility(
        symbol: String,
        payoutDecimal r: Double,
        pCal: Double,
        p2Bar: Double?,
        effectiveConfirmations: Int,
        baseStake: Double,
        preferProfitTargetMultiplier: Bool = true
    ) -> RecoveryStep1Decision {
        guard recoveryPolicy == .oneStepRecovery else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "Single Sniper policy active")
        }
        guard recoveryStep == .step1, let pending = pendingRecoveryContext, pending.symbol == symbol else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "No pending same-symbol Step-1 recovery")
        }
        guard effectiveConfirmations >= 4 else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "Step-1 requires N_eff >= 4")
        }
        guard r.isFinite && r >= Self.minRecoveryPayoutRatio else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "Payout < 50% recovery floor")
        }
        guard let p2 = p2Bar, p2.isFinite, p2 >= Self.minRecoveryP2Bar else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "Causal P_2bar < 0.82")
        }

        let bankroll = min(startingEquity, currentEquity)
        guard bankroll > 0 else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "Bankroll <= 0 (fallback Mode A)")
        }

        let effBaseStake = baseStake > 0 ? baseStake : pending.baseStake
        guard effBaseStake > 0 else {
            return RecoveryStep1Decision(isEligible: false, multiplier: nil, cycleEV: nil, reason: "Invalid base stake")
        }

        let rawMult = preferProfitTargetMultiplier ? ((1.0 + r) / r) : (1.0 / r)
        var m = min(Self.maxRecoveryMultiplier, rawMult)

        // Max cycle risk: (1 + m) * baseStake <= 0.05 * bankroll
        let maxCycleBudget = Self.maxRecoveryCycleRiskFraction * bankroll
        if (1.0 + m) * effBaseStake > maxCycleBudget {
            let clampedM = (maxCycleBudget / effBaseStake) - 1.0
            let minBreakevenM = 1.0 / r
            if clampedM >= minBreakevenM {
                m = clampedM
            } else {
                return RecoveryStep1Decision(
                    isEligible: false,
                    multiplier: nil,
                    cycleEV: nil,
                    reason: "Step-1 violates 5% max cycle risk budget"
                )
            }
        }

        let cycleEV = StatisticalCalibration.unifiedRecoveryCycleEV(
            pCal: pCal,
            p2Bar: p2,
            payoutDecimal: r,
            multiplier: m
        )
        guard cycleEV >= Self.normalMinEV else {
            return RecoveryStep1Decision(
                isEligible: false,
                multiplier: m,
                cycleEV: cycleEV,
                reason: String(format: "Cycle EV %.2f%% < 2.5%%", cycleEV * 100.0)
            )
        }

        return RecoveryStep1Decision(isEligible: true, multiplier: m, cycleEV: cycleEV, reason: nil)
    }

    public func syncAccountBalance(_ balance: Double, nowServerEpoch: TimeInterval? = nil) async throws {
        guard balance.isFinite, balance > 0 else { return }
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        if utcDay != trackedUTCDay {
            resetForNewUTCDay(utcDay: utcDay, equity: balance)
        } else {
            if startingEquity <= 0 { startingEquity = balance }
            currentEquity = balance
            peakEquity = max(peakEquity, balance)
        }
        try await persistDailySummary(utcDay: utcDay)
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
                lastFailedStep1Stake = nil
                let store = ledgerStore
                Task { try? await store.saveLockoutAnchor(nil) }
            }
        }

        let baseKelly = StatisticalCalibration.quarterKellyFraction(
            winProb: winProb,
            payoutDecimal: payoutDecimal
        )

        let dailyReturn = dailyPnLFraction()
        let isBlind: Bool
        if case .riskGuardBlind = healthState { isBlind = true } else { isBlind = false }

        // 2. Mode B pending Step-1 state
        if recoveryPolicy == .oneStepRecovery,
           recoveryStep == .step1,
           let pending = pendingRecoveryContext,
           !isBlind,
           dailyReturn > Self.cautionDrawdownPct
        {
            return .recoveryStep1Active(
                recommendedStakeFraction: min(baseKelly * pending.recommendedMultiplier, Self.maxRecoveryCycleRiskFraction),
                multiplier: pending.recommendedMultiplier,
                minEVRequired: Self.normalMinEV,
                symbol: pending.symbol
            )
        }

        // 3. Caution Half-Size triggers: 2 consecutive losses, -2.5% daily drawdown, or riskGuardBlind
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
        try await onPassiveOrderOpened(symbol: "", stake: stake, equity: equity, nowServerEpoch: nowServerEpoch)
    }

    public func onPassiveOrderOpened(
        symbol: String,
        stake: Double,
        equity: Double,
        nowServerEpoch: TimeInterval?
    ) async throws -> SessionRiskState {
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        if utcDay != trackedUTCDay {
            resetForNewUTCDay(utcDay: utcDay, equity: equity > 0 ? equity : startingEquity)
        }

        if startingEquity <= 0 && equity > 0 {
            startingEquity = equity
            currentEquity = equity
            peakEquity = equity
        }

        tradesToday += 1
        softStakeWarningTriggered = false

        // Mode B Step-2 tilt lockout: user escalates stake after a failed Step-1 recovery
        if recoveryPolicy == .oneStepRecovery,
           let failedStep1 = lastFailedStep1Stake,
           failedStep1 > 0
        {
            if stake > failedStep1 * 1.05 {
                let anchor = LockoutAnchorValidator.makeAnchor(
                    durationSec: Self.tiltBreakerCooldownSeconds,
                    reason: .recoveryStep2TiltLockout,
                    nowServerEpoch: nowServerEpoch
                )
                activeAnchor = anchor
                recoveryStep = .base
                pendingRecoveryContext = nil
                lastFailedStep1Stake = nil
                try await ledgerStore.saveLockoutAnchor(anchor)
                try await persistDailySummary(utcDay: utcDay)
                return .cooldownLocked(anchor: anchor)
            } else {
                // Normal non-escalated base trade after failed Step-1 clears the Step-2 watch
                lastFailedStep1Stake = nil
            }
        }

        // Mode B same-symbol Step-1 tracking vs Anti-Martingale Tilt Breaker
        if recoveryPolicy == .oneStepRecovery,
           recoveryStep == .step1,
           let pending = pendingRecoveryContext
        {
            let sameSymbol = symbol.isEmpty || pending.symbol.isEmpty || pending.symbol == symbol
            let maxAllowedStep1Stake = pending.baseStake * Self.maxRecoveryMultiplier * 1.05
            let isNormalBaseStake = stake <= (pending.baseStake * 1.15)

            if sameSymbol && stake <= maxAllowedStep1Stake {
                step1OrderInFlight = !isNormalBaseStake || stake >= pending.baseStake * 1.05
            } else if !sameSymbol && isNormalBaseStake {
                // Normal 1x base-stake trade on symbol B while Step-1 is pending on symbol A:
                // permitted without triggering 45m tilt lockout.
                step1OrderInFlight = false
            } else {
                // Exceeded 2.30x Step-1 cap or unauthorized escalated martingale -> 45m Step-2 tilt lockout
                let anchor = LockoutAnchorValidator.makeAnchor(
                    durationSec: Self.tiltBreakerCooldownSeconds,
                    reason: .recoveryStep2TiltLockout,
                    nowServerEpoch: nowServerEpoch
                )
                activeAnchor = anchor
                recoveryStep = .base
                pendingRecoveryContext = nil
                step1OrderInFlight = false
                try await ledgerStore.saveLockoutAnchor(anchor)
                try await persistDailySummary(utcDay: utcDay)
                return .cooldownLocked(anchor: anchor)
            }
        } else if let prevLossStake = lastLossStake, prevLossStake > 0 {
            // Mode A (Single Sniper) soft banner > 1.25x & hard Anti-Martingale tilt breaker > 1.35x
            if stake > (prevLossStake * Self.antiMartingaleRatioThreshold) {
                let anchor = LockoutAnchorValidator.makeAnchor(
                    durationSec: Self.tiltBreakerCooldownSeconds,
                    reason: .antiMartingaleTiltBreaker,
                    nowServerEpoch: nowServerEpoch
                )
                activeAnchor = anchor
                try await ledgerStore.saveLockoutAnchor(anchor)
                try await persistDailySummary(utcDay: utcDay)
                return .cooldownLocked(anchor: anchor)
            } else if stake > (prevLossStake * Self.softStakeBannerRatioThreshold) {
                softStakeWarningTriggered = true
            }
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
        try await onPassiveOrderClosed(symbol: "", profit: profit, isWin: isWin, equity: equity, nowServerEpoch: nowServerEpoch)
    }

    public func onPassiveOrderClosed(
        symbol: String,
        profit: Double,
        isWin: Bool,
        equity: Double,
        nowServerEpoch: TimeInterval?,
        payoutDecimal: Double = 0.85,
        pCal: Double = 0.60,
        p2Bar: Double? = 0.84,
        effectiveConfirmations: Int = 4
    ) async throws -> SessionRiskState {
        let epoch = nowServerEpoch ?? Date().timeIntervalSince1970
        let utcDay = LedgerStore<Mode>.utcDayString(for: epoch)
        if !trackedUTCDay.isEmpty && utcDay != trackedUTCDay {
            let preTradeEquity = equity > 0 ? max(1.0, equity - profit) : currentEquity
            resetForNewUTCDay(utcDay: utcDay, equity: preTradeEquity)
        } else if trackedUTCDay.isEmpty {
            trackedUTCDay = utcDay
        }

        if startingEquity <= 0 && equity > 0 {
            startingEquity = max(1.0, equity - profit)
        }
        currentEquity = equity > 0 ? equity : (currentEquity + profit)
        peakEquity = max(peakEquity, currentEquity)

        // Neutral tie / draw guard (|profit| < 1e-9): never alters streaks or recovery step
        if abs(profit) < 1e-9 {
            step1OrderInFlight = false
            try await persistDailySummary(utcDay: utcDay)
            return currentState(nowServerEpoch: nowServerEpoch, healthState: .healthy)
        }

        var failedStep1JustNow = false

        if isWin {
            consecutiveLosses = 0
            lastLossStake = nil
            recoveryStep = .base
            pendingRecoveryContext = nil
            step1OrderInFlight = false
            lastFailedStep1Stake = nil
        } else {
            consecutiveLosses += 1
            let lossMagnitude = abs(profit)
            if profit < 0 {
                lastLossStake = lossMagnitude
            }

            if recoveryPolicy == .oneStepRecovery {
                if step1OrderInFlight || (recoveryStep == .step1 && (symbol.isEmpty || pendingRecoveryContext?.symbol == symbol)) {
                    // Failed Step-1 recovery -> 15m cooldown, reset to base, arm Step-2 tilt watch
                    failedStep1JustNow = true
                    step1OrderInFlight = false
                    recoveryStep = .base
                    pendingRecoveryContext = nil
                    lastFailedStep1Stake = lossMagnitude
                } else {
                    // Base loss in Mode B -> validate via evaluateRecoveryStep1Eligibility before arming .step1
                    lastFailedStep1Stake = nil
                    let tentativeMult = min(Self.maxRecoveryMultiplier, (1.0 + max(0.50, payoutDecimal)) / max(0.50, payoutDecimal))
                    recoveryStep = .step1
                    pendingRecoveryContext = PendingRecoveryContext(
                        symbol: symbol,
                        baseStake: lossMagnitude,
                        recommendedMultiplier: tentativeMult
                    )
                    let decision = evaluateRecoveryStep1Eligibility(
                        symbol: symbol,
                        payoutDecimal: payoutDecimal,
                        pCal: pCal,
                        p2Bar: p2Bar,
                        effectiveConfirmations: effectiveConfirmations,
                        baseStake: lossMagnitude
                    )
                    if decision.isEligible, let approvedMult = decision.multiplier {
                        pendingRecoveryContext = PendingRecoveryContext(
                            symbol: symbol,
                            baseStake: lossMagnitude,
                            recommendedMultiplier: approvedMult
                        )
                    } else {
                        recoveryStep = .base
                        pendingRecoveryContext = nil
                    }
                }
            } else {
                lastFailedStep1Stake = nil
            }
        }

        let dailyReturn = dailyPnLFraction()
        let peakReturn = startingEquity > 0 ? (peakEquity - startingEquity) / startingEquity : 0.0
        let ddStopThreshold = (recoveryPolicy == .oneStepRecovery) ? Self.modeBDailyStopLossPct : Self.dailyStopLossPct

        // Check Daily Stop Loss (-5.0% Mode A / -6.0% Mode B)
        if dailyReturn <= ddStopThreshold {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: LockoutAnchorValidator.secondsUntilNextUTCRollover(from: epoch),
                reason: .dailyStopLoss,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            recoveryStep = .base
            pendingRecoveryContext = nil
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
            recoveryStep = .base
            pendingRecoveryContext = nil
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .dailyProfitLocked(anchor: anchor)
        }

        // Mode B failed Step-1 -> 15m cooldown
        if failedStep1JustNow {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: Self.modeBStep1FailedCooldownSeconds,
                reason: .recoveryStep1Failed,
                nowServerEpoch: nowServerEpoch
            )
            activeAnchor = anchor
            try await ledgerStore.saveLockoutAnchor(anchor)
            try await persistDailySummary(utcDay: utcDay)
            return .cooldownLocked(anchor: anchor)
        }

        // Mode A: 2 consecutive losses -> 10m cooldown
        if recoveryPolicy == .singleSniper && consecutiveLosses >= 2 {
            let anchor = LockoutAnchorValidator.makeAnchor(
                durationSec: Self.modeACooldownSeconds,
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

    private func resetForNewUTCDay(utcDay: String, equity: Double) {
        trackedUTCDay = utcDay
        startingEquity = equity
        currentEquity = equity
        peakEquity = equity
        tradesToday = 0
        consecutiveLosses = 0
        lastLossStake = nil
        recoveryStep = .base
        pendingRecoveryContext = nil
        step1OrderInFlight = false
        lastFailedStep1Stake = nil
        softStakeWarningTriggered = false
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
            lastLossStake: lastLossStake,
            recoveryPolicy: recoveryPolicy,
            recoveryStep: recoveryStep,
            pendingRecoverySymbol: pendingRecoveryContext?.symbol,
            pendingRecoveryBaseStake: pendingRecoveryContext?.baseStake,
            pendingRecoveryMultiplier: pendingRecoveryContext?.recommendedMultiplier
        )
    }

    private func lockState(for anchor: LockoutAnchor) -> SessionRiskState {
        switch anchor.reason {
        case .consecutiveLosses, .antiMartingaleTiltBreaker, .recoveryStep1Failed, .recoveryStep2TiltLockout:
            return .cooldownLocked(anchor: anchor)
        case .dailyStopLoss, .dailyMaxTrades:
            return .dailyStopLocked(anchor: anchor)
        case .dailyProfitTarget, .profitGivebackGuard:
            return .dailyProfitLocked(anchor: anchor)
        }
    }
}
