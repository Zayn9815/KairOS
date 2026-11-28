import Foundation

public struct TechnicalSetupProposal: Sendable, Equatable {
    public let strategyID: StrategyID
    public let direction: TradeDirection
    public let desiredExpiry: ExpiryHorizon
    public let setupQualityScore: Double
    public let hasConfirmedSweepReclaimWick: Bool
    public let rationale: String
}

/// Live-Market-Only quantitative strategy engine (`MarketKind.live`).
///
/// Implements:
/// 1. **Live 1m/5m Mean-Reversion** (Asian / Late-NY, `meanReverting`, `ouHalfLifeBars <= 6.0`,
///    BB(20, 2.0) breach on `t-1` + RSI(3) < 10 / > 90 + RSI(14) < 30 / > 70, bar `t` reclaims
///    inside band, RSI(3) re-crosses 10/90, rejection wick >= 30% of range).
/// 2. **Live 1m/5m Trend-Pullback** (London/NY Overlap, `trending`, `CHOP(14) < 38.2`, Kalman
///    velocity aligned, 30m EMA(8/21) trend + 3-bar slope, pullback into EMA(9/20) ribbon,
///    Stoch(5,3,3) turn, closed bar `t` body >= 50% of range in trend direction).
/// 3. **Live 30m/1h Lookahead-Safe Structural Engine** (strictly 3-bar delayed swing pivots
///    `High[3] == Highest(High, 7)`, ATR-normalized FVG `> 0.35 * ATR(14)`, ATR-normalized
///    Liquidity Sweep `> 0.25 * ATR(14)` + reclaim, Discount/Premium zone, quality >= 75/100).
public enum LiveStrategyEngine {
    public static func evaluateConfluence(
        symbol: String,
        candles: [ClosedCandle],
        timeframe: Timeframe,
        htfCandlesByTimeframe: [Timeframe: [ClosedCandle]] = [:],
        recentTicks: [RawTick] = [],
        requestedExpiry: ExpiryHorizon = .s60,
        serverNow: TimeInterval? = nil,
        liveNewsShockVeto: String? = nil,
        fastStartMinBars: Int = 15
    ) -> ConfluenceEvaluation {
        OrthogonalConfluenceEngine.evaluate(
            symbol: symbol,
            candles: candles,
            timeframe: timeframe,
            marketKind: .live,
            htfCandlesByTimeframe: htfCandlesByTimeframe,
            recentTicks: recentTicks,
            requestedExpiry: requestedExpiry,
            serverNow: serverNow,
            liveNewsShockVeto: liveNewsShockVeto,
            fastStartMinBars: fastStartMinBars
        )
    }

    public static func evaluate(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        higherTimeframeCandles30m: [ClosedCandle] = [],
        expiryCalculator: BinaryExpiryCalculator = BinaryExpiryCalculator(),
        htfCandlesByTimeframe: [Timeframe: [ClosedCandle]] = [:],
        recentTicks: [RawTick] = [],
        liveNewsShockVeto: String? = nil,
        fastStartMinBars: Int = 15
    ) -> TechnicalSetupProposal? {
        let minBars = max(10, min(35, fastStartMinBars))
        guard candles.count >= minBars else { return nil }
        guard regime.session != .rolloverBlackout else { return nil }

        var mergedHTF = htfCandlesByTimeframe
        if !higherTimeframeCandles30m.isEmpty && mergedHTF[.m30] == nil {
            mergedHTF[.m30] = higherTimeframeCandles30m
        }
        let symbol = candles.last?.symbol ?? ""
        let conf = OrthogonalConfluenceEngine.evaluate(
            symbol: symbol,
            candles: candles,
            timeframe: timeframe,
            marketKind: .live,
            htfCandlesByTimeframe: mergedHTF,
            recentTicks: recentTicks,
            requestedExpiry: timeframe.isUltraShortManualOnly ? (timeframe == .s5 ? .s5 : .s30) : .s300,
            liveNewsShockVeto: liveNewsShockVeto,
            fastStartMinBars: minBars
        )
        if let dir = conf.direction, let strat = conf.primaryStrategyID {
            let labels = conf.alignedItems.map(\.label).joined(separator: " • ")
            return TechnicalSetupProposal(
                strategyID: strat,
                direction: dir,
                desiredExpiry: conf.desiredExpiry,
                setupQualityScore: Double(conf.confluencePct),
                hasConfirmedSweepReclaimWick: conf.hasConfirmedSweepReclaimWick,
                rationale: "\(conf.tier?.displayLabel ?? "HIGH") (\(conf.confluencePct)%) • \(labels)"
            )
        }

        // Never fall through to legacy v1 strategies if OrthogonalConfluenceEngine issued a hard safety veto
        if case .hardVeto = conf.noSignalReason {
            return nil
        }

        guard candles.count >= 30, !regime.isPinRiskBlocked else { return nil }

        switch timeframe {
        case .s5, .s30:
            return nil

        case .m1, .m2, .m3, .m5, .m10:
            // Counter-trend reversals are hard-blocked in trending regimes!
            if regime.regime == .meanReverting {
                return evaluateMeanReversion1m5m(
                    candles: candles,
                    timeframe: timeframe,
                    regime: regime,
                    expiryCalculator: expiryCalculator
                )
            } else if regime.regime == .trending {
                return evaluateTrendPullback1m5m(
                    candles: candles,
                    regime: regime,
                    htfCandles30m: higherTimeframeCandles30m
                )
            }
            return nil

        case .m30, .h1:
            return evaluateLookaheadSafeStructural30m1h(
                candles: candles,
                timeframe: timeframe,
                regime: regime
            )
        }
    }

    // MARK: - Live Mean-Reversion (1m / 5m)

    private static func evaluateMeanReversion1m5m(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        expiryCalculator: BinaryExpiryCalculator
    ) -> TechnicalSetupProposal? {
        guard regime.session == .asian || regime.session == .lateNY else { return nil }
        guard let gamma = regime.ouGamma, gamma > -1.0, gamma < -0.10,
              let halfLife = regime.ouHalfLifeBars, halfLife.isFinite, halfLife <= 6.0
        else {
            return nil
        }

        let closes = candles.map(\.close)
        let bb = VectorIndicators.bollingerBands(closes: closes, period: 20, multiplier: 2.0)
        let rsi3 = VectorIndicators.rsi(closes: closes, period: 3)
        let rsi14 = VectorIndicators.rsi(closes: closes, period: 14)

        let idx = candles.count - 1
        let prev = idx - 1
        let barT = candles[idx]
        let barPrev = candles[prev]
        let rangeT = max(barT.high - barT.low, 1e-12)

        let desired = expiryCalculator.desiredExpiry(
            fromOUHalfLifeBars: halfLife,
            signalTimeframe: timeframe,
            defaultHorizon: .s300
        )

        // Bullish Mean-Reversion (CALL)
        let prevLowerBreach = barPrev.low < bb[prev].lower || barPrev.close < bb[prev].lower
        let lowerWick = max(0.0, min(barT.open, barT.close) - barT.low)
        let bullishWickRatio = lowerWick / rangeT

        if prevLowerBreach
            && rsi3[prev] < 10.0
            && rsi14[prev] < 30.0
            && barT.close > bb[idx].lower
            && rsi3[idx] >= 10.0
            && bullishWickRatio >= 0.30
        {
            let score = min(100.0, 74.0 + (bullishWickRatio * 25.0) + max(0.0, (6.0 - halfLife) * 3.0))
            guard score >= 75.0 else { return nil }
            return TechnicalSetupProposal(
                strategyID: .liveMeanReversion1m5m,
                direction: .call,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: bullishWickRatio >= 0.35,
                rationale: "BB(20,2) reclaim + RSI(3/14) oversold + OU HL \(String(format: "%.1f", halfLife))b"
            )
        }

        // Bearish Mean-Reversion (PUT)
        let prevUpperBreach = barPrev.high > bb[prev].upper || barPrev.close > bb[prev].upper
        let upperWick = max(0.0, barT.high - max(barT.open, barT.close))
        let bearishWickRatio = upperWick / rangeT

        if prevUpperBreach
            && rsi3[prev] > 90.0
            && rsi14[prev] > 70.0
            && barT.close < bb[idx].upper
            && rsi3[idx] <= 90.0
            && bearishWickRatio >= 0.30
        {
            let score = min(100.0, 74.0 + (bearishWickRatio * 25.0) + max(0.0, (6.0 - halfLife) * 3.0))
            guard score >= 75.0 else { return nil }
            return TechnicalSetupProposal(
                strategyID: .liveMeanReversion1m5m,
                direction: .put,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: bearishWickRatio >= 0.35,
                rationale: "BB(20,2) rejection + RSI(3/14) overbought + OU HL \(String(format: "%.1f", halfLife))b"
            )
        }

        return nil
    }

    // MARK: - Live Trend-Pullback (1m / 5m)

    private static func evaluateTrendPullback1m5m(
        candles: [ClosedCandle],
        regime: RegimeSnapshot,
        htfCandles30m: [ClosedCandle]
    ) -> TechnicalSetupProposal? {
        guard regime.session == .londonNYOverlap || regime.session == .london else { return nil }
        guard regime.chop14 < 38.2 else { return nil }

        let closes = candles.map(\.close)
        let ema9 = VectorIndicators.ema(values: closes, period: 9)
        let ema20 = VectorIndicators.ema(values: closes, period: 20)
        let stoch = VectorIndicators.stochastic(candles: candles, kPeriod: 5, smoothK: 3, dPeriod: 3)

        let idx = candles.count - 1
        let prev = idx - 1
        let barT = candles[idx]
        let rangeT = max(barT.high - barT.low, 1e-12)
        let bodyRatio = abs(barT.close - barT.open) / rangeT
        guard bodyRatio >= 0.50 else { return nil }

        // Optional 30m EMA(8/21) alignment + 3-bar slope when 30m history is present
        let htfBias: Int
        if htfCandles30m.count >= 25 {
            let htfCloses = htfCandles30m.map(\.close)
            let ema8 = VectorIndicators.ema(values: htfCloses, period: 8)
            let ema21 = VectorIndicators.ema(values: htfCloses, period: 21)
            let last = htfCloses.count - 1
            let slopeUp = ema8[last] > ema8[last - 3]
            let slopeDown = ema8[last] < ema8[last - 3]
            if ema8[last] > ema21[last] && slopeUp {
                htfBias = 1
            } else if ema8[last] < ema21[last] && slopeDown {
                htfBias = -1
            } else {
                htfBias = 0
            }
        } else {
            htfBias = regime.kalmanVelocity >= 0 ? 1 : -1
        }

        let ribbonTop = max(ema9[idx], ema20[idx])
        let ribbonBottom = min(ema9[idx], ema20[idx])

        // Bullish Pullback (CALL): requires positive Kalman velocity alignment
        if htfBias > 0
            && regime.kalmanVelocity > 0
            && ema9[idx] > ema20[idx]
            && barT.low <= ribbonTop
            && barT.close > barT.open
            && barT.close >= ribbonBottom
            && stoch[idx].k > stoch[prev].k
            && stoch[prev].k <= 45.0
        {
            let score = min(100.0, 76.0 + (bodyRatio * 18.0) + max(0.0, (38.2 - regime.chop14) * 0.5))
            return TechnicalSetupProposal(
                strategyID: .liveTrendPullback1m5m,
                direction: .call,
                desiredExpiry: .s300,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: false,
                rationale: "London/NY trend pullback + Kalman velocity + EMA(9/20) ribbon"
            )
        }

        // Bearish Pullback (PUT): requires negative Kalman velocity alignment
        if htfBias < 0
            && regime.kalmanVelocity < 0
            && ema9[idx] < ema20[idx]
            && barT.high >= ribbonBottom
            && barT.close < barT.open
            && barT.close <= ribbonTop
            && stoch[idx].k < stoch[prev].k
            && stoch[prev].k >= 55.0
        {
            let score = min(100.0, 76.0 + (bodyRatio * 18.0) + max(0.0, (38.2 - regime.chop14) * 0.5))
            return TechnicalSetupProposal(
                strategyID: .liveTrendPullback1m5m,
                direction: .put,
                desiredExpiry: .s300,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: false,
                rationale: "London/NY downtrend pullback + Kalman velocity + EMA(9/20) ribbon"
            )
        }

        return nil
    }

    // MARK: - Live Lookahead-Safe 30m / 1h Structural Engine (3-Bar Delayed Pivots)

    /// Strictly zero-lookahead SMC structural engine:
    /// - Swing pivots confirmed ONLY after 3 subsequent closed bars (`High[t-3] == Highest(High, 7)`).
    /// - Unmitigated ATR-normalized FVG (`gap > 0.35 * ATR(14)`).
    /// - ATR-normalized Liquidity Sweep (`wick > 0.25 * ATR(14)` + same-bar reclaim).
    /// - Discount / Premium zone alignment & composite score >= 75/100.
    public static func evaluateLookaheadSafeStructural30m1h(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot
    ) -> TechnicalSetupProposal? {
        guard candles.count >= 25 else { return nil }
        let atr = VectorIndicators.wilderATR(candles: candles, period: 14)
        let idx = candles.count - 1
        let currentATR = atr[idx]
        guard currentATR > 1e-12 else { return nil }

        // 1. Identify strictly confirmed 3-bar delayed swing highs & lows up to index (idx - 3)
        var lastConfirmedSwingHigh: Double?
        var lastConfirmedSwingLow: Double?
        if idx >= 6 {
            for pivot in 3...(idx - 3) {
                let window = candles[(pivot - 3)...(pivot + 3)]
                let maxH = window.map(\.high).max() ?? -Double.infinity
                let minL = window.map(\.low).min() ?? Double.infinity
                if candles[pivot].high >= maxH { lastConfirmedSwingHigh = candles[pivot].high }
                if candles[pivot].low <= minL { lastConfirmedSwingLow = candles[pivot].low }
            }
        }

        guard let swingHigh = lastConfirmedSwingHigh,
              let swingLow = lastConfirmedSwingLow,
              swingHigh > swingLow
        else {
            return nil
        }

        // 2. Scan recent unmitigated ATR-normalized Fair Value Gaps (gap > 0.35 * ATR)
        var hasUnmitigatedBullFVG = false
        var hasUnmitigatedBearFVG = false
        let scanStart = max(2, idx - 15)
        for i in scanStart...idx {
            let bullGap = candles[i].low - candles[i - 2].high
            if bullGap > 0.35 * currentATR {
                let mitigated = (i < idx) && candles[(i + 1)...idx].contains { $0.low <= candles[i - 2].high }
                if !mitigated { hasUnmitigatedBullFVG = true }
            }
            let bearGap = candles[i - 2].low - candles[i].high
            if bearGap > 0.35 * currentATR {
                let mitigated = (i < idx) && candles[(i + 1)...idx].contains { $0.high >= candles[i - 2].low }
                if !mitigated { hasUnmitigatedBearFVG = true }
            }
        }

        // 3. Liquidity Sweep + Reclaim + Discount/Premium zone alignment on current bar `idx`
        let bar = candles[idx]
        let midpoint = 0.5 * (swingHigh + swingLow)
        let inDiscount = bar.close < midpoint
        let inPremium = bar.close > midpoint
        let lowerWick = max(0.0, min(bar.open, bar.close) - bar.low)
        let upperWick = max(0.0, bar.high - max(bar.open, bar.close))
        let desired: ExpiryHorizon = (timeframe == .h1) ? .s3600 : .s1800

        let bullSweep = (bar.low < swingLow) && (bar.close > swingLow) && (lowerWick > 0.25 * currentATR)
        if bullSweep && inDiscount && (hasUnmitigatedBullFVG || regime.kalmanVelocity >= 0) {
            let score = min(100.0, 62.0 + (hasUnmitigatedBullFVG ? 16.0 : 0.0) + (inDiscount ? 10.0 : 0.0) + min(12.0, (lowerWick / currentATR) * 15.0))
            guard score >= 75.0 else { return nil }
            return TechnicalSetupProposal(
                strategyID: .liveStructural30m1h,
                direction: .call,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: true,
                rationale: "3-bar delayed sweep + reclaim in Discount + ATR FVG"
            )
        }

        let bearSweep = (bar.high > swingHigh) && (bar.close < swingHigh) && (upperWick > 0.25 * currentATR)
        if bearSweep && inPremium && (hasUnmitigatedBearFVG || regime.kalmanVelocity <= 0) {
            let score = min(100.0, 62.0 + (hasUnmitigatedBearFVG ? 16.0 : 0.0) + (inPremium ? 10.0 : 0.0) + min(12.0, (upperWick / currentATR) * 15.0))
            guard score >= 75.0 else { return nil }
            return TechnicalSetupProposal(
                strategyID: .liveStructural30m1h,
                direction: .put,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: true,
                rationale: "3-bar delayed sweep + reclaim in Premium + ATR FVG"
            )
        }

        return nil
    }
}
