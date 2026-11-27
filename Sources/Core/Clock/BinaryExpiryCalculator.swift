import Foundation

/// Deterministic TIME/TIMER expiry calculator enforcing Quotex 1m 30-second purchase lockouts,
/// runtime `verifiedExpirySlots` fallback, OU half-life expiry matching, UI expiry drift checks,
/// and Live FX 1h daily rollover blackout (21:55–22:10 GMT).
public struct BinaryExpiryCalculator: Sendable {
    public static let oneMinuteLockoutRemainderSeconds: TimeInterval = 30.0
    public static let uiDriftWarningThresholdSeconds: TimeInterval = 5.0

    public init() {}

    /// Maps an Ornstein-Uhlenbeck half-life (in signal timeframe bars) to a desired `ExpiryHorizon`
    /// prior to resolving against runtime `verifiedExpirySlots`:
    /// - `1.0...2.0` bars -> prefer 1–2 bars expiry
    /// - `2.0...4.5` bars -> prefer 3–5 bars expiry
    /// - `4.5...6.0` bars -> prefer 5 bars expiry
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

        return ExpiryHorizon.allCases.min { lhs, rhs in
            let dL = abs(Double(lhs.rawValue) - targetSeconds)
            let dR = abs(Double(rhs.rawValue) - targetSeconds)
            if dL == dR { return lhs.rawValue > rhs.rawValue }
            return dL < dR
        } ?? defaultHorizon
    }

    /// Resolves `requestedHorizon` against `verifiedSlots`, computes target expiry epoch,
    /// checks the 30-second 1m purchase cutoff lockout, and compares against passive UI expiry.
    public func evaluate(
        requestedHorizon: ExpiryHorizon,
        verifiedSlots: Set<ExpiryHorizon>,
        serverNow: TimeInterval,
        expiryMode: ExpiryMode = .time,
        passiveUIExpiryEpoch: TimeInterval? = nil,
        marketKind: MarketKind = .live
    ) -> ExpiryValidationResult {
        let effective = requestedHorizon.resolved(against: verifiedSlots)
        let didFallback = (effective != requestedHorizon)
        let duration = TimeInterval(effective.rawValue)

        let targetEpoch: TimeInterval
        let isCutoffLocked: Bool

        switch expiryMode {
        case .timer:
            targetEpoch = serverNow + duration
            isCutoffLocked = false
        case .time:
            let remainder = serverNow.truncatingRemainder(dividingBy: duration)
            let normalizedRemainder = remainder < 0 ? remainder + duration : remainder
            let currentBoundaryEnd = serverNow - normalizedRemainder + duration

            if effective == .s60 && normalizedRemainder > Self.oneMinuteLockoutRemainderSeconds {
                // Quotex locks current 1m candle after :30, rolling purchase to step = 2
                targetEpoch = currentBoundaryEnd + duration
                isCutoffLocked = true
            } else {
                targetEpoch = currentBoundaryEnd
                isCutoffLocked = false
            }
        }

        // Suppress Live FX 1h signals crossing daily rollover (21:55–22:10 GMT)
        let rolloverBlocked = (marketKind == .live && effective == .s3600)
            && crossesDailyRolloverGMT(from: serverNow, to: targetEpoch)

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
            isCutoffLocked: isCutoffLocked || rolloverBlocked,
            uiDriftSeconds: uiDrift,
            isUIAligned: isAligned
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
