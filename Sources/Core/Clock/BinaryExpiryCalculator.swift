import Foundation

/// Deterministic TIME/TIMER expiry calculator enforcing unified 32-second Quotex purchase
/// rollover (30s cutoff + 2s human tap buffer) across all `.time` horizons (`1m–1h`),
/// manual-only `5s`/`30s` `.timer` mode, runtime `verifiedExpirySlots` fallback,
/// OU half-life expiry matching, configurable payout floor, UI expiry drift checks,
/// and Live FX 1h daily rollover blackout (21:55–22:10 GMT).
public struct BinaryExpiryCalculator: Sendable {
    public static let oneMinuteLockoutRemainderSeconds: TimeInterval = 30.0
    public static let unifiedCutoffRolloverSeconds: TimeInterval = 32.0
    public static let uiDriftWarningThresholdSeconds: TimeInterval = 5.0
    public static let defaultMinPayoutRatio: Double = 0.80
    public static let minPayoutRatioRange: ClosedRange<Double> = 0.70...0.95

    public var minPayoutRatio: Double

    public init(minPayoutRatio: Double = BinaryExpiryCalculator.defaultMinPayoutRatio) {
        self.minPayoutRatio = min(
            Self.minPayoutRatioRange.upperBound,
            max(Self.minPayoutRatioRange.lowerBound, minPayoutRatio)
        )
    }

    /// Maps an Ornstein-Uhlenbeck half-life in seconds via `T* = 1.25 * tau_half_sec`
    /// into half-open buckets: `[36, 75) -> 1m`, `[75, 120) -> 2m`, `[120, 195) -> 3m`,
    /// `[195, 360] -> 5m`; returns `nil` outside `[36, 360]` (never auto-selects `5s`/`30s`).
    public func desiredExpiry(fromOUHalfLifeSeconds halfLifeSeconds: Double?) -> ExpiryHorizon? {
        guard let tau = halfLifeSeconds, tau.isFinite, tau > 0 else { return nil }
        let tStar = 1.25 * tau
        if tStar >= 36.0 && tStar < 75.0 { return .s60 }
        if tStar >= 75.0 && tStar < 120.0 { return .s120 }
        if tStar >= 120.0 && tStar < 195.0 { return .s180 }
        if tStar >= 195.0 && tStar <= 360.0 { return .s300 }
        return nil
    }

    /// Maps an Ornstein-Uhlenbeck half-life (in signal timeframe bars) to a desired `ExpiryHorizon`
    /// prior to resolving against runtime `verifiedExpirySlots` (strictly excluding `5s`/`30s`).
    public func desiredExpiry(
        fromOUHalfLifeBars halfLifeBars: Double?,
        signalTimeframe: Timeframe,
        defaultHorizon: ExpiryHorizon
    ) -> ExpiryHorizon {
        guard let hl = halfLifeBars, hl.isFinite, hl > 0, hl <= 6.0 else {
            return defaultHorizon
        }
        let targetSeconds: Double
        if hl <= 2.0 {
            targetSeconds = Double(signalTimeframe.rawValue) * 2.0
        } else if hl <= 4.5 {
            targetSeconds = Double(signalTimeframe.rawValue) * 3.0
        } else {
            targetSeconds = Double(signalTimeframe.rawValue) * 5.0
        }

        return ExpiryHorizon.autoSignalCases.min { lhs, rhs in
            let dL = abs(Double(lhs.rawValue) - targetSeconds)
            let dR = abs(Double(rhs.rawValue) - targetSeconds)
            if dL == dR { return lhs.rawValue > rhs.rawValue }
            return dL < dR
        } ?? defaultHorizon
    }

    /// Resolves `requestedHorizon` against `verifiedSlots`, computes target expiry epoch,
    /// applies the unified `remainingSec <= 32.0` rollover across all `.time` horizons,
    /// enforces payout floor and Live 1h rollover blackout, and compares against passive UI expiry.
    public func evaluate(
        requestedHorizon: ExpiryHorizon,
        verifiedSlots: Set<ExpiryHorizon>,
        serverNow: TimeInterval,
        expiryMode: ExpiryMode = .time,
        passiveUIExpiryEpoch: TimeInterval? = nil,
        marketKind: MarketKind = .live,
        entryMode: EntryMode = .nextCandle,
        payoutRatio: Double? = nil,
        minPayoutRatio overrideMinPayout: Double? = nil
    ) -> ExpiryValidationResult {
        let floorRatio = min(
            Self.minPayoutRatioRange.upperBound,
            max(Self.minPayoutRatioRange.lowerBound, overrideMinPayout ?? self.minPayoutRatio)
        )
        let passesPayoutFloor: Bool
        if let payoutRatio, payoutRatio.isFinite {
            passesPayoutFloor = payoutRatio + 1e-9 >= floorRatio
        } else {
            passesPayoutFloor = true
        }

        // Manual-only 5s / 30s spot trades bypass verifiedSlots and force TIMER mode
        if requestedHorizon.isManualSpotOnly {
            let duration = TimeInterval(requestedHorizon.rawValue)
            let targetEpoch = serverNow + duration
            let uiDrift: Double?
            let isAligned: Bool
            if let uiEpoch = passiveUIExpiryEpoch, uiEpoch > 0 {
                let drift = abs(uiEpoch - targetEpoch)
                uiDrift = drift
                isAligned = drift <= Self.uiDriftWarningThresholdSeconds
            } else {
                uiDrift = nil
                isAligned = true
            }
            return ExpiryValidationResult(
                requestedHorizon: requestedHorizon,
                effectiveHorizon: requestedHorizon,
                didFallbackToVerifiedSlot: false,
                targetExpiryEpoch: targetEpoch,
                isCutoffLocked: !passesPayoutFloor,
                uiDriftSeconds: uiDrift,
                isUIAligned: isAligned,
                rolledToNextCandle: false,
                isCutoffBlocked: !passesPayoutFloor,
                passesPayoutFloor: passesPayoutFloor,
                effectiveExpiryMode: .timer,
                remainingSecondsToBoundary: duration
            )
        }

        let effective = requestedHorizon.resolved(against: verifiedSlots)
        let didFallback = (effective != requestedHorizon)
        let duration = TimeInterval(effective.rawValue)

        let targetEpoch: TimeInterval
        let rolledToNextCandle: Bool
        let remainingSec: TimeInterval

        switch expiryMode {
        case .timer:
            targetEpoch = serverNow + duration
            rolledToNextCandle = false
            remainingSec = duration
        case .time:
            let remainder = serverNow.truncatingRemainder(dividingBy: duration)
            let normalizedRemainder = remainder < 0 ? remainder + duration : remainder
            let currentBoundaryEnd = serverNow - normalizedRemainder + duration
            remainingSec = currentBoundaryEnd - serverNow

            if remainingSec <= Self.unifiedCutoffRolloverSeconds {
                // Unified 32s rollover (30s Quotex purchase cutoff + 2s human tap buffer)
                targetEpoch = currentBoundaryEnd + duration
                rolledToNextCandle = true
            } else {
                targetEpoch = currentBoundaryEnd
                rolledToNextCandle = false
            }
        }

        // Suppress Live FX 1h signals crossing daily rollover (21:55–22:10 GMT)
        let rolloverBlocked = (marketKind == .live && effective == .s3600)
            && crossesDailyRolloverGMT(from: serverNow, to: targetEpoch)

        let isCutoffBlocked = (entryMode == .currentCandle && rolledToNextCandle)
            || rolloverBlocked
            || !passesPayoutFloor

        let uiDrift: Double?
        let isAligned: Bool
        if let uiEpoch = passiveUIExpiryEpoch, uiEpoch > 0 {
            let drift = abs(uiEpoch - targetEpoch)
            uiDrift = drift
            isAligned = drift <= Self.uiDriftWarningThresholdSeconds
        } else {
            uiDrift = nil
            isAligned = true
        }

        return ExpiryValidationResult(
            requestedHorizon: requestedHorizon,
            effectiveHorizon: effective,
            didFallbackToVerifiedSlot: didFallback,
            targetExpiryEpoch: targetEpoch,
            isCutoffLocked: rolledToNextCandle || isCutoffBlocked,
            uiDriftSeconds: uiDrift,
            isUIAligned: isAligned,
            rolledToNextCandle: rolledToNextCandle,
            isCutoffBlocked: isCutoffBlocked,
            passesPayoutFloor: passesPayoutFloor,
            effectiveExpiryMode: expiryMode,
            remainingSecondsToBoundary: remainingSec
        )
    }

    /// Returns true if a Live 1h trade window overlaps the 21:55–22:10 GMT daily rollover window.
    public func crossesDailyRolloverGMT(from startEpoch: TimeInterval, to endEpoch: TimeInterval) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

        let samples = [startEpoch, (startEpoch + endEpoch) * 0.5, endEpoch]
        for epoch in samples {
            let comps = cal.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: epoch))
            let totalMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            // 21:55 = 1315 min, 22:10 = 1330 min
            if totalMinutes >= 1315 && totalMinutes <= 1330 {
                return true
            }
        }
        return false
    }
}
