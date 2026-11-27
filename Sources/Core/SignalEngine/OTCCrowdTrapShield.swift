import Foundation

/// OTC-only B-Book Crowd-Exposure Anti-Trap Shield (v1.3).
///
/// Models exact B-book house skew (`safeSkew = (1 - b) / (1 + b)`):
/// 1. **Sentiment Crowding Veto**: Hard-blocks any OTC trade aligned with a `> 70%` retail herd
///    (`crowdCallRatio > 0.70` for CALL; `(1 - crowdCallRatio) > 0.70` for PUT). Never trades
///    with a >70% crowd and never blindly fades sentiment without Walk-Forward proof.
/// 2. **Round-Number Pinning Guard**: When `L5R > 0.25` and price is within `0.15 * ATR(14)` of
///    a psychological `.000` or `.500` level, requires a confirmed sweep-and-reclaim wick
///    (`>= 35%` of candle range) before allowing any OTC reversal.
public enum OTCCrowdTrapShield {
    public static let maxAllowedCrowdAlignment = 0.70
    public static let roundNumberL5RTrigger = 0.25
    public static let roundNumberProximityATR = 0.15
    public static let minimumSweepReclaimWickRatio = 0.35

    public static func evaluate(
        symbol: String,
        payoutDecimal: Double,
        crowdCallRatio: Double?,
        currentPrice: Double,
        atr14: Double,
        l5rRate: Double
    ) -> CrowdTrapReading {
        let b = max(0.01, payoutDecimal.isFinite ? payoutDecimal : 0.85)
        let safeSkew = max(0.0, (1.0 - b) / (1.0 + b))

        let clampedCallRatio = crowdCallRatio.map { max(0.0, min(1.0, $0)) }
        let vetoCall = (clampedCallRatio ?? 0.5) > maxAllowedCrowdAlignment
        let vetoPut = (1.0 - (clampedCallRatio ?? 0.5)) > maxAllowedCrowdAlignment

        let isRoundPinRisk = l5rRate > roundNumberL5RTrigger
            && isNearPsychologicalRoundLevel(price: currentPrice, atr14: atr14)

        return CrowdTrapReading(
            symbol: symbol,
            safeSkewThreshold: safeSkew,
            crowdCallRatio: clampedCallRatio,
            isSentimentVetoedForCall: vetoCall,
            isSentimentVetoedForPut: vetoPut,
            isRoundNumberPinRisk: isRoundPinRisk
        )
    }

    /// Checks whether `price` lies within `0.15 * ATR(14)` of a `.000` or `.500` psychological
    /// level scaled appropriately for FX (`0.0050` / `0.0100`), JPY (`0.50` / `1.00`), or Gold/Crypto (`5.0` / `50.0`).
    public static func isNearPsychologicalRoundLevel(price: Double, atr14: Double) -> Bool {
        guard price.isFinite, price > 0, atr14.isFinite, atr14 > 0 else { return false }

        let halfStep: Double
        if price < 20.0 {
            // Standard FX pairs (e.g. 1.08000 / 1.08500 -> step 0.0050)
            halfStep = 0.0050
        } else if price < 500.0 {
            // JPY pairs & mid-price indices (e.g. 150.000 / 150.500 -> step 0.50)
            halfStep = 0.50
        } else if price < 10_000.0 {
            // Spot Gold / indices (e.g. 2650.0 / 2655.0 -> step 5.0)
            halfStep = 5.0
        } else {
            // High-priced crypto (e.g. 90000 / 90500 -> step 500.0)
            halfStep = 500.0
        }

        let nearest = (price / halfStep).rounded() * halfStep
        let distance = abs(price - nearest)
        return distance <= (roundNumberProximityATR * atr14)
    }

    public static func hasConfirmedSweepReclaimWick(candle: ClosedCandle, direction: TradeDirection) -> Bool {
        let range = max(candle.high - candle.low, 1e-12)
        switch direction {
        case .call:
            let lowerWick = max(0.0, min(candle.open, candle.close) - candle.low)
            return (lowerWick / range) >= minimumSweepReclaimWickRatio
        case .put:
            let upperWick = max(0.0, candle.high - max(candle.open, candle.close))
            return (upperWick / range) >= minimumSweepReclaimWickRatio
        }
    }
}
