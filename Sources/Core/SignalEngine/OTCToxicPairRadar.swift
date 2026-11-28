import Foundation

/// OTC-only 0–100 Toxicity Index (`OTCToxicPairRadar`).
///
/// Composite score:
/// - `0.40 * L5R` (Last-5-Second Reversal Rate comparing `:55` snapshot vs candle close)
/// - `0.25 * WBR` (Rolling Wick-to-Body Ratio normalized)
/// - `0.20 * CHOP(14)` (Normalized Choppiness Index)
/// - `0.15 * JitterCV` (Normalized inter-tick arrival jitter CV)
///
/// **Payout-Compression Override (v1.3)**:
/// If OTC `turboPayoutPct` drops by `>= 5` percentage points within 10 minutes OR falls
/// below `82%`, floor `ToxicScore` at `75` (`AUTO-SKIP`) immediately.
public enum OTCToxicPairRadar {
    public static let cautionThreshold = 35.0
    public static let toxicAutoSkipThreshold = 65.0
    public static let payoutCompressionFloorScore = 75.0
    public static let payoutCompressionDropPoints = 5.0
    public static let otcMinimumPayoutPct = 80.0

    public static func evaluate(
        symbol: String,
        candles: [ClosedCandle],
        chop14: Double,
        tickJitterCV: Double,
        currentTurboPayoutPct: Double,
        recentPayoutCapturesLast10m: [PayoutCaptureSample],
        minPayoutRatio: Double? = nil
    ) -> ToxicRadarReading {
        let recent = Array(candles.suffix(30))

        // 1. Last-5-Second Reversal Rate (L5R)
        var l5rComparable = 0
        var l5rReversals = 0
        for bar in recent {
            guard let p55 = bar.second55Price else { continue }
            let dir55 = p55 - bar.open
            let dirClose = bar.close - bar.open
            if abs(dir55) > 1e-12 {
                l5rComparable += 1
                if (dir55 > 0 && dirClose <= 0) || (dir55 < 0 && dirClose >= 0) {
                    l5rReversals += 1
                }
            }
        }
        let l5rRate: Double = l5rComparable >= 3
            ? Double(l5rReversals) / Double(l5rComparable)
            : 0.0

        // 2. Rolling Wick-to-Body Ratio (WBR)
        var wbrSum = 0.0
        var wbrCount = 0
        for bar in recent {
            let range = max(bar.high - bar.low, 1e-12)
            let body = max(abs(bar.close - bar.open), range * 0.05)
            let wicks = max(0.0, range - abs(bar.close - bar.open))
            wbrSum += min(4.0, wicks / body)
            wbrCount += 1
        }
        let avgWBR = wbrCount > 0 ? wbrSum / Double(wbrCount) : 1.0
        let normalizedWBR = max(0.0, min(1.0, avgWBR / 3.0))

        // 3. Normalized CHOP(14) (38.2..75 mapped to 0..1)
        let normChop = max(0.0, min(1.0, (chop14 - 38.2) / 36.8))

        // 4. Normalized Tick Jitter CV (0..1.5 mapped to 0..1)
        let normJitter = max(0.0, min(1.0, tickJitterCV / 1.5))

        var composite = 100.0 * (
            0.40 * min(1.0, l5rRate / 0.50)
            + 0.25 * normalizedWBR
            + 0.20 * normChop
            + 0.15 * normJitter
        )

        // Payout-Compression Override: >= 5 pt drop in 10 minutes OR turboPayoutPct < floor (default 80%)
        let minFloorPct: Double
        if let ratio = minPayoutRatio, ratio.isFinite {
            minFloorPct = max(70.0, min(95.0, ratio * 100.0))
        } else {
            minFloorPct = otcMinimumPayoutPct
        }
        let maxRecent10mPayout = recentPayoutCapturesLast10m.map(\.turboPayoutPct).max() ?? currentTurboPayoutPct
        let dropPoints = maxRecent10mPayout - currentTurboPayoutPct
        let payoutCompressionTriggered = (dropPoints >= payoutCompressionDropPoints)
            || (currentTurboPayoutPct < minFloorPct)

        if payoutCompressionTriggered {
            composite = max(composite, payoutCompressionFloorScore)
        }

        let clamped = composite.isFinite ? max(0.0, min(100.0, composite)) : 50.0
        return ToxicRadarReading(
            symbol: symbol,
            score: clamped,
            l5rRate: l5rRate,
            wickBodyRatio: avgWBR,
            chop14: chop14,
            tickJitterCV: tickJitterCV,
            payoutCompressionOverrideActive: payoutCompressionTriggered
        )
    }
}
