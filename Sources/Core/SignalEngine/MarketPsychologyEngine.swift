import Foundation

public enum CandlestickPattern: String, Sendable, Codable, Hashable {
    case pinBar
    case engulfing
    case morningStar
    case eveningStar
    case absorption
}

public struct DetectedPattern: Sendable, Equatable, Hashable {
    public let pattern: CandlestickPattern
    public let direction: TradeDirection

    public init(pattern: CandlestickPattern, direction: TradeDirection) {
        self.pattern = pattern
        self.direction = direction
    }
}

public struct PsychologyAssessment: Sendable, Equatable {
    public let clv: Double
    public let brr: Double
    public let uwr: Double
    public let lwr: Double
    public let md3Call: Double
    public let md3Put: Double
    public let locationWeight: Double
    public let detectedPatterns: [DetectedPattern]
    /// Signed psychology modifier in `[-1.0, +1.0]` used strictly to modulate an active S2 zone in Family F3.
    public let f3Score: Double
    /// Veto that blocks both CALL and PUT (e.g., Late-Second Spike, Live News-Shock Cooldown).
    public let generalHardVeto: String?
    /// Directional veto for CALL (e.g., FOMO Climax CALL, Brick-Wall resistance clearance < 0.35 * ATR14).
    public let callHardVeto: String?
    /// Directional veto for PUT (e.g., FOMO Climax PUT, Brick-Wall support clearance < 0.35 * ATR14).
    public let putHardVeto: String?

    public init(
        clv: Double,
        brr: Double,
        uwr: Double,
        lwr: Double,
        md3Call: Double,
        md3Put: Double,
        locationWeight: Double,
        detectedPatterns: [DetectedPattern],
        f3Score: Double,
        generalHardVeto: String?,
        callHardVeto: String?,
        putHardVeto: String?
    ) {
        self.clv = clv
        self.brr = brr
        self.uwr = uwr
        self.lwr = lwr
        self.md3Call = md3Call
        self.md3Put = md3Put
        self.locationWeight = locationWeight
        self.detectedPatterns = detectedPatterns
        self.f3Score = f3Score
        self.generalHardVeto = generalHardVeto
        self.callHardVeto = callHardVeto
        self.putHardVeto = putHardVeto
    }

    public func hardVetoReason(for direction: TradeDirection) -> String? {
        if let generalHardVeto { return generalHardVeto }
        return direction == .call ? callHardVeto : putHardVeto
    }
}

/// Per-symbol Live FX News-Shock Cooldown tracker (Live markets only; cleared on session reset / pair prune).
public actor LiveNewsShockTracker {
    private var unlockEpochBySymbol: [String: TimeInterval] = [:]
    private var m1UnlockEpochBySymbol: [String: TimeInterval] = [:]

    public init() {}

    /// Evaluates whether `bar` triggers a Live news-shock cooldown and returns an active block reason if locked.
    public func evaluateBar(
        symbol: String,
        marketKind: MarketKind,
        timeframe: Timeframe,
        bar: ClosedCandle,
        atr14: Double,
        atr1m: Double? = nil,
        serverNow: TimeInterval
    ) -> String? {
        guard marketKind == .live else { return nil }

        let range = max(0.0, bar.high - bar.low)
        let barCloseTime = bar.openTime + TimeInterval(timeframe.rawValue)
        let nowRef = max(serverNow, barCloseTime)

        if atr14.isFinite && atr14 > 1e-12 {
            let triggered: Bool
            let lockBars: Int
            switch timeframe {
            case .s5:
                let atr1mPass = (atr1m ?? 0.0) <= 1e-12 || range > 0.35 * (atr1m ?? 0.0)
                triggered = (range > 3.5 * atr14 && atr1mPass)
                lockBars = 12
            case .s30:
                triggered = range > 3.0 * atr14
                lockBars = 6
            case .m1:
                triggered = range > 2.8 * atr14
                lockBars = 5
            case .m2:
                triggered = range > 2.8 * atr14
                lockBars = 4
            case .m3, .m5, .m10, .m30, .h1:
                triggered = range > 2.8 * atr14
                lockBars = 3
            }

            if triggered {
                let unlockAt = barCloseTime + TimeInterval(lockBars * timeframe.rawValue)
                let existing = unlockEpochBySymbol[symbol] ?? 0.0
                if unlockAt > existing {
                    unlockEpochBySymbol[symbol] = unlockAt
                }
                if timeframe == .m1 {
                    let existingM1 = m1UnlockEpochBySymbol[symbol] ?? 0.0
                    if unlockAt > existingM1 {
                        m1UnlockEpochBySymbol[symbol] = unlockAt
                    }
                }
            }
        }

        // 5s inherits active 1m news-shock lock
        if timeframe == .s5, let m1Unlock = m1UnlockEpochBySymbol[symbol], nowRef < m1Unlock {
            let rem = Int(ceil(m1Unlock - nowRef))
            return "Live News-Shock 1m Cooldown (\(rem)s left)"
        }

        if let unlock = unlockEpochBySymbol[symbol], nowRef < unlock {
            let rem = Int(ceil(unlock - nowRef))
            return "Live News-Shock Cooldown (\(rem)s left)"
        }

        return nil
    }

    public func isLocked(symbol: String, nowServerEpoch: TimeInterval) -> Bool {
        if let unlock = unlockEpochBySymbol[symbol], nowServerEpoch < unlock {
            return true
        }
        return false
    }

    public func pruneSymbol(_ symbol: String) {
        unlockEpochBySymbol.removeValue(forKey: symbol)
        m1UnlockEpochBySymbol.removeValue(forKey: symbol)
    }

    public func resetAll() {
        unlockEpochBySymbol.removeAll(keepingCapacity: true)
        m1UnlockEpochBySymbol.removeAll(keepingCapacity: true)
    }
}

/// KairOS v2 Market Psychology & 4-Hard-Veto Engine.
///
/// Strictly modifier-only for Family F3 (never mints a standalone vote without an active S2 level),
/// while its 4 hard vetoes apply unconditionally to ALL setups.
public enum MarketPsychologyEngine {
    public static func evaluate(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        marketKind: MarketKind,
        atr14: Double,
        bandZ: Double,
        distStructATR: Double,
        callClearanceATR: Double = .infinity,
        putClearanceATR: Double = .infinity,
        liveNewsShockVeto: String? = nil
    ) -> PsychologyAssessment {
        guard let barT = candles.last else {
            return PsychologyAssessment(
                clv: 0.5, brr: 0.0, uwr: 0.0, lwr: 0.0,
                md3Call: 0.0, md3Put: 0.0, locationWeight: 0.0,
                detectedPatterns: [], f3Score: 0.0,
                generalHardVeto: liveNewsShockVeto,
                callHardVeto: nil, putHardVeto: nil
            )
        }

        let safeATR = (atr14.isFinite && atr14 > 1e-12) ? atr14 : max(barT.high - barT.low, 1e-6)
        let rangeT = max(0.0, barT.high - barT.low)
        let clv = VectorIndicators.closeLocationValue(of: barT)
        let brr = VectorIndicators.bodyToRangeRatio(of: barT)
        let uwr = VectorIndicators.upperWickRatio(of: barT)
        let lwr = VectorIndicators.lowerWickRatio(of: barT)

        // 1. Location Filter W_loc
        let locationWeight: Double
        if distStructATR > 0.50 && abs(bandZ) < 0.80 {
            locationWeight = 0.0
        } else {
            let wStruct = clamp01((0.50 - distStructATR) / 0.30)
            let wBand = clamp01((abs(bandZ) - 0.80) / 1.20)
            locationWeight = max(wStruct, wBand)
        }

        // 2. Directional 3-Bar Momentum Deceleration (MD_3 >= 0.65, body(b_{t-2}) >= 0.25 * ATR14)
        var md3Call = 0.0
        var md3Put = 0.0
        if candles.count >= 3 {
            let b0 = candles[candles.count - 3] // t-2
            let b1 = candles[candles.count - 2] // t-1
            let b2 = barT                       // t
            let body0 = abs(b0.close - b0.open)
            if body0 >= 0.25 * safeATR {
                let body1 = abs(b1.close - b1.open)
                let body2 = abs(b2.close - b2.open)

                // Bearish-to-Bullish deceleration (supports CALL)
                if b0.close < b0.open {
                    let decel1 = clamp01((body0 - body1) / max(body0, 1e-12))
                    let decel2 = b2.close >= b2.open ? 1.0 : clamp01((body0 - body2) / max(body0, 1e-12))
                    let dBody = 0.5 * (decel1 + decel2)
                    let dCLV = clamp01((clv - 0.35) / 0.55)
                    let dWick = clamp01(lwr / 0.45)
                    md3Call = (0.45 * dBody) + (0.35 * dCLV) + (0.20 * dWick)
                }

                // Bullish-to-Bearish deceleration (supports PUT)
                if b0.close > b0.open {
                    let decel1 = clamp01((body0 - body1) / max(body0, 1e-12))
                    let decel2 = b2.close <= b2.open ? 1.0 : clamp01((body0 - body2) / max(body0, 1e-12))
                    let dBody = 0.5 * (decel1 + decel2)
                    let dCLV = clamp01(((1.0 - clv) - 0.35) / 0.55)
                    let dWick = clamp01(uwr / 0.45)
                    md3Put = (0.45 * dBody) + (0.35 * dCLV) + (0.20 * dWick)
                }
            }
        }

        // 3. Four Candlestick Psychology Patterns (Pin Bar, Engulfing, Morning/Evening Star, Absorption)
        var patterns: [DetectedPattern] = []

        // (a) Pin Bar
        if lwr >= 0.55 && brr <= 0.35 && clv >= 0.60 {
            patterns.append(DetectedPattern(pattern: .pinBar, direction: .call))
        } else if uwr >= 0.55 && brr <= 0.35 && clv <= 0.40 {
            patterns.append(DetectedPattern(pattern: .pinBar, direction: .put))
        }

        // (b) Engulfing
        if candles.count >= 2 {
            let prev = candles[candles.count - 2]
            let prevBody = abs(prev.close - prev.open)
            let currBody = abs(barT.close - barT.open)
            if prev.close < prev.open && barT.close > barT.open
                && barT.close >= prev.open && barT.open <= prev.close
                && currBody > prevBody * 1.05 && brr >= 0.50
            {
                patterns.append(DetectedPattern(pattern: .engulfing, direction: .call))
            } else if prev.close > prev.open && barT.close < barT.open
                && barT.close <= prev.open && barT.open >= prev.close
                && currBody > prevBody * 1.05 && brr >= 0.50
            {
                patterns.append(DetectedPattern(pattern: .engulfing, direction: .put))
            }
        }

        // (c) Morning / Evening Star
        if candles.count >= 3 {
            let b0 = candles[candles.count - 3]
            let b1 = candles[candles.count - 2]
            let b0Body = abs(b0.close - b0.open)
            let b1BRR = VectorIndicators.bodyToRangeRatio(of: b1)
            let b0Mid = 0.5 * (b0.open + b0.close)

            if b0.close < b0.open && b0Body >= 0.45 * safeATR
                && b1BRR <= 0.35
                && barT.close > barT.open && barT.close >= b0Mid && brr >= 0.45
            {
                patterns.append(DetectedPattern(pattern: .morningStar, direction: .call))
            } else if b0.close > b0.open && b0Body >= 0.45 * safeATR
                && b1BRR <= 0.35
                && barT.close < barT.open && barT.close <= b0Mid && brr >= 0.45
            {
                patterns.append(DetectedPattern(pattern: .eveningStar, direction: .put))
            }
        }

        // (d) Absorption (tickCount >= 1.5 * avg20 OR range >= 1.3 * ATR14 fallback)
        let isHighActivity: Bool
        if let tc = barT.tickCount, tc > 0 {
            let priorTicks = candles.dropLast().suffix(20).compactMap(\.tickCount)
            if priorTicks.count >= 5 {
                let avg20 = Double(priorTicks.reduce(0, +)) / Double(priorTicks.count)
                isHighActivity = Double(tc) >= 1.5 * max(1.0, avg20)
            } else {
                isHighActivity = rangeT >= 1.3 * safeATR
            }
        } else {
            isHighActivity = rangeT >= 1.3 * safeATR
        }

        if isHighActivity {
            if lwr >= 0.45 && clv >= 0.65 {
                patterns.append(DetectedPattern(pattern: .absorption, direction: .call))
            } else if uwr >= 0.45 && clv <= 0.35 {
                patterns.append(DetectedPattern(pattern: .absorption, direction: .put))
            }
        }

        // 4. Signed f3Score in [-1.0, +1.0] modulated strictly by locationWeight
        var rawBull = 0.0
        var rawBear = 0.0
        if md3Call >= 0.65 { rawBull += 0.45 }
        if md3Put >= 0.65 { rawBear += 0.45 }
        for item in patterns {
            let weight: Double
            switch item.pattern {
            case .pinBar: weight = 0.45
            case .engulfing: weight = 0.50
            case .morningStar, .eveningStar: weight = 0.55
            case .absorption: weight = 0.40
            }
            if item.direction == .call { rawBull += weight }
            else { rawBear += weight }
        }
        let rawNet = max(-1.0, min(1.0, rawBull - rawBear))
        let f3Score = max(-1.0, min(1.0, rawNet * locationWeight))

        // 5. Four Hard Vetoes
        var generalVeto: String? = liveNewsShockVeto
        var callVeto: String? = nil
        var putVeto: String? = nil

        // Veto 1: Late-Second Spike (skip gracefully when live-only fields absent or range too small)
        if generalVeto == nil,
           let pLate = barT.lateWindowStartPrice, pLate.isFinite,
           let wSec = barT.lateWindowDurationSec, wSec > 0,
           rangeT > max(1e-12, 0.10 * safeATR)
        {
            let lateMove = abs(barT.close - pLate)
            let atrMult = (marketKind == .otc) ? 0.45 : 0.55
            let totalBarSec = max(1.0, Double(timeframe.rawValue))
            let lateVel = lateMove / wSec
            let avgVel = rangeT / totalBarSec
            if lateMove > atrMult * safeATR
                || lateMove > 0.60 * rangeT
                || (avgVel > 1e-12 && lateVel > 3.5 * avgVel)
            {
                generalVeto = "Late-Second Spike Veto"
            }
        }

        // Veto 2: FOMO Climax
        if rangeT > 2.20 * safeATR {
            if clv >= 0.80 {
                callVeto = "FOMO Climax CALL Veto (Range > 2.2x ATR, CLV >= 0.80)"
            } else if clv <= 0.20 {
                putVeto = "FOMO Climax PUT Veto (Range > 2.2x ATR, CLV <= 0.20)"
            }
        }

        // Veto 4: S/R Brick-Wall Clearance (< 0.35 * ATR14 to opposing S2 or round-number)
        if callVeto == nil && callClearanceATR.isFinite && callClearanceATR < 0.35 {
            callVeto = String(format: "Brick-Wall Resistance Clearance (%.2f ATR < 0.35)", callClearanceATR)
        }
        if putVeto == nil && putClearanceATR.isFinite && putClearanceATR < 0.35 {
            putVeto = String(format: "Brick-Wall Support Clearance (%.2f ATR < 0.35)", putClearanceATR)
        }

        return PsychologyAssessment(
            clv: clv,
            brr: brr,
            uwr: uwr,
            lwr: lwr,
            md3Call: md3Call,
            md3Put: md3Put,
            locationWeight: locationWeight,
            detectedPatterns: patterns,
            f3Score: f3Score,
            generalHardVeto: generalVeto,
            callHardVeto: callVeto,
            putHardVeto: putVeto
        )
    }

    private static func clamp01(_ x: Double) -> Double {
        guard x.isFinite else { return 0.0 }
        return max(0.0, min(1.0, x))
    }
}
