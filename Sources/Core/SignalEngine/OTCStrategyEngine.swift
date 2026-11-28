import Foundation

/// OTC-Only statistical price-action strategy engine (`MarketKind.otc`).
///
/// Hard-disables macro news blackouts, institutional SMC/ICT order-block/FVG rules,
/// and volume-weighted microstructure features. Runs strictly on:
/// 1. **OTC Exhaustion Fade** (`meanReverting`, `ouHalfLifeBars <= 6.0`, `ToxicScore < 65`,
///    `OTCCrowdTrapShield` clear, >= 4 consecutive same-color bars > 0.25 ATR or 3-bar climax
///    > 2.2 ATR, BB(20, 2.2) pierce, RSI(7) > 78 / < 22, rejection wick >= 35% of range).
/// 2. **OTC Persistent Drift Continuation** (`trending`, `CHOP(14) < 38.2`, Kalman velocity aligned,
///    `ToxicScore < 35`, `OTCCrowdTrapShield` clear, expanding EMA(9/20) pullback + bounce + RSI(14)
///    turning inside `42...58`, optional 30m/1h EMA + Linear Regression `R^2 > 0.65` bias).
public enum OTCStrategyEngine {
    public static func evaluateConfluence(
        symbol: String,
        candles: [ClosedCandle],
        timeframe: Timeframe,
        htfCandlesByTimeframe: [Timeframe: [ClosedCandle]] = [:],
        recentTicks: [RawTick] = [],
        requestedExpiry: ExpiryHorizon = .s60,
        serverNow: TimeInterval? = nil,
        crowdTrapReading: CrowdTrapReading? = nil,
        fastStartMinBars: Int = 15
    ) -> ConfluenceEvaluation {
        OrthogonalConfluenceEngine.evaluate(
            symbol: symbol,
            candles: candles,
            timeframe: timeframe,
            marketKind: .otc,
            htfCandlesByTimeframe: htfCandlesByTimeframe,
            recentTicks: recentTicks,
            requestedExpiry: requestedExpiry,
            serverNow: serverNow,
            crowdTrapReading: crowdTrapReading,
            fastStartMinBars: fastStartMinBars
        )
    }

    public static func evaluate(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        toxicReading: ToxicRadarReading,
        crowdTrapReading: CrowdTrapReading,
        higherTimeframeCandles: [ClosedCandle] = [],
        expiryCalculator: BinaryExpiryCalculator = BinaryExpiryCalculator(),
        htfCandlesByTimeframe: [Timeframe: [ClosedCandle]] = [:],
        recentTicks: [RawTick] = [],
        fastStartMinBars: Int = 15
    ) -> TechnicalSetupProposal? {
        let minBars = max(10, min(35, fastStartMinBars))
        guard candles.count >= minBars else { return nil }
        guard toxicReading.score < OTCToxicPairRadar.toxicAutoSkipThreshold else { return nil }

        // Caution band (35...64) raises minimum setupQualityScore from 75 to 85 (or N_eff >= 4)
        let minQualityScore: Double = (toxicReading.band == .caution) ? 85.0 : 75.0

        var mergedHTF = htfCandlesByTimeframe
        if !higherTimeframeCandles.isEmpty && mergedHTF[.m30] == nil {
            mergedHTF[.m30] = higherTimeframeCandles
        }
        let symbol = candles.last?.symbol ?? ""
        let conf = OrthogonalConfluenceEngine.evaluate(
            symbol: symbol,
            candles: candles,
            timeframe: timeframe,
            marketKind: .otc,
            htfCandlesByTimeframe: mergedHTF,
            recentTicks: recentTicks,
            requestedExpiry: timeframe.isUltraShortManualOnly ? (timeframe == .s5 ? .s5 : .s30) : .s300,
            crowdTrapReading: crowdTrapReading,
            fastStartMinBars: minBars
        )
        if let dir = conf.direction, let strat = conf.primaryStrategyID {
            let passesCautionBand = (toxicReading.band != .caution) || (conf.effectiveConfirmations >= 4)
            if passesCautionBand {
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
        }

        // Never fall through to legacy v1 strategies if OrthogonalConfluenceEngine issued a hard safety veto
        if case .hardVeto = conf.noSignalReason {
            return nil
        }

        guard candles.count >= 30, !regime.isPinRiskBlocked else { return nil }
        guard timeframe.rawValue >= Timeframe.m1.rawValue && timeframe.rawValue <= Timeframe.m10.rawValue else {
            return nil
        }

        if regime.regime == .meanReverting {
            return evaluateExhaustionFade(
                candles: candles,
                timeframe: timeframe,
                regime: regime,
                crowdTrap: crowdTrapReading,
                minQualityScore: minQualityScore,
                expiryCalculator: expiryCalculator
            )
        } else if regime.regime == .trending {
            // Streak fading hard-disabled in trending regimes; continuation requires Clean ToxicScore < 35
            guard toxicReading.score < OTCToxicPairRadar.cautionThreshold else { return nil }
            return evaluateDriftContinuation(
                candles: candles,
                timeframe: timeframe,
                regime: regime,
                crowdTrap: crowdTrapReading,
                htfCandles: higherTimeframeCandles,
                minQualityScore: minQualityScore
            )
        }

        return nil
    }

    // MARK: - OTC Exhaustion Fade

    private static func evaluateExhaustionFade(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        crowdTrap: CrowdTrapReading,
        minQualityScore: Double,
        expiryCalculator: BinaryExpiryCalculator
    ) -> TechnicalSetupProposal? {
        guard let gamma = regime.ouGamma, gamma > -1.0, gamma < -0.10,
              let halfLife = regime.ouHalfLifeBars, halfLife.isFinite, halfLife <= 6.0
        else {
            return nil
        }

        let closes = candles.map(\.close)
        let atr = VectorIndicators.wilderATR(candles: candles, period: 14)
        let bb = VectorIndicators.bollingerBands(closes: closes, period: 20, multiplier: 2.2)
        let rsi7 = VectorIndicators.rsi(closes: closes, period: 7)

        let idx = candles.count - 1
        let bar = candles[idx]
        let curATR = max(atr[idx], 1e-12)
        let range = max(bar.high - bar.low, 1e-12)

        // Count consecutive same-color impulse bars (body > 0.25 * ATR) ending at idx
        let bullStreak = consecutiveStreak(candles: candles, endingAt: idx, bullish: true, atr: curATR)
        let bearStreak = consecutiveStreak(candles: candles, endingAt: idx, bullish: false, atr: curATR)

        // 3-bar climax displacement > 2.2 * ATR
        let disp3 = candles[idx].close - candles[idx - 3].open
        let bullClimax = disp3 > (2.2 * curATR)
        let bearClimax = (-disp3) > (2.2 * curATR)

        let desired = expiryCalculator.desiredExpiry(
            fromOUHalfLifeBars: halfLife,
            signalTimeframe: timeframe,
            defaultHorizon: timeframe == .m1 ? .s180 : .s300
        )

        // Bearish Fade (PUT) after bullish exhaustion streak/climax
        let upperWickRatio = max(0.0, bar.high - max(bar.open, bar.close)) / range
        if (bullStreak >= 4 || bullClimax)
            && bar.high > bb[idx].upper
            && rsi7[idx] > 78.0
            && upperWickRatio >= 0.35
        {
            let hasSweepWick = OTCCrowdTrapShield.hasConfirmedSweepReclaimWick(candle: bar, direction: .put)
            guard !crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: hasSweepWick) else {
                return nil
            }
            let score = min(100.0, 74.0 + (upperWickRatio * 24.0) + max(0.0, (rsi7[idx] - 78.0) * 0.8))
            guard score >= minQualityScore else { return nil }
            return TechnicalSetupProposal(
                strategyID: .otcExhaustion1m5m,
                direction: .put,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: hasSweepWick,
                rationale: "OTC exhaustion fade (PUT) + BB(20,2.2) + RSI(7) \(Int(rsi7[idx])) + OU HL \(String(format: "%.1f", halfLife))b"
            )
        }

        // Bullish Fade (CALL) after bearish exhaustion streak/climax
        let lowerWickRatio = max(0.0, min(bar.open, bar.close) - bar.low) / range
        if (bearStreak >= 4 || bearClimax)
            && bar.low < bb[idx].lower
            && rsi7[idx] < 22.0
            && lowerWickRatio >= 0.35
        {
            let hasSweepWick = OTCCrowdTrapShield.hasConfirmedSweepReclaimWick(candle: bar, direction: .call)
            guard !crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: hasSweepWick) else {
                return nil
            }
            let score = min(100.0, 74.0 + (lowerWickRatio * 24.0) + max(0.0, (22.0 - rsi7[idx]) * 0.8))
            guard score >= minQualityScore else { return nil }
            return TechnicalSetupProposal(
                strategyID: .otcExhaustion1m5m,
                direction: .call,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: hasSweepWick,
                rationale: "OTC exhaustion fade (CALL) + BB(20,2.2) + RSI(7) \(Int(rsi7[idx])) + OU HL \(String(format: "%.1f", halfLife))b"
            )
        }

        return nil
    }

    // MARK: - OTC Persistent Drift Continuation

    private static func evaluateDriftContinuation(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        crowdTrap: CrowdTrapReading,
        htfCandles: [ClosedCandle],
        minQualityScore: Double
    ) -> TechnicalSetupProposal? {
        guard regime.chop14 < 38.2 else { return nil }

        let closes = candles.map(\.close)
        let ema9 = VectorIndicators.ema(values: closes, period: 9)
        let ema20 = VectorIndicators.ema(values: closes, period: 20)
        let rsi14 = VectorIndicators.rsi(closes: closes, period: 14)

        let idx = candles.count - 1
        let prev = idx - 1
        let bar = candles[idx]

        // Optional 30m/1h EMA + Linear Regression R^2 > 0.65 macro-drift bias
        var macroBias: Int = 0
        if htfCandles.count >= 25 {
            let htfCloses = htfCandles.map(\.close)
            let (slope, r2) = VectorIndicators.linearRegressionRSquared(closes: htfCloses, window: 20)
            if r2 > 0.65 {
                macroBias = slope > 0 ? 1 : -1
            }
        }

        let spreadNow = abs(ema9[idx] - ema20[idx])
        let spreadPrev = abs(ema9[prev] - ema20[prev])
        let ribbonExpanding = spreadNow >= spreadPrev
        let desired: ExpiryHorizon = (timeframe == .m1) ? .s180 : .s600

        // Bullish Drift Continuation (CALL)
        if regime.kalmanVelocity > 0
            && macroBias >= 0
            && ema9[idx] > ema20[idx]
            && ribbonExpanding
            && bar.low <= ema9[idx]
            && bar.close > bar.open
            && (42.0...58.0).contains(rsi14[idx])
            && rsi14[idx] >= rsi14[prev]
        {
            let hasSweepWick = OTCCrowdTrapShield.hasConfirmedSweepReclaimWick(candle: bar, direction: .call)
            guard !crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: hasSweepWick) else {
                return nil
            }
            let score = min(100.0, 78.0 + max(0.0, (38.2 - regime.chop14) * 0.6) + (macroBias > 0 ? 6.0 : 0.0))
            guard score >= minQualityScore else { return nil }
            return TechnicalSetupProposal(
                strategyID: .otcDriftContinuation1m5m,
                direction: .call,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: hasSweepWick,
                rationale: "OTC persistent drift continuation (CALL) + Kalman velocity + expanding EMA(9/20)"
            )
        }

        // Bearish Drift Continuation (PUT)
        if regime.kalmanVelocity < 0
            && macroBias <= 0
            && ema9[idx] < ema20[idx]
            && ribbonExpanding
            && bar.high >= ema9[idx]
            && bar.close < bar.open
            && (42.0...58.0).contains(rsi14[idx])
            && rsi14[idx] <= rsi14[prev]
        {
            let hasSweepWick = OTCCrowdTrapShield.hasConfirmedSweepReclaimWick(candle: bar, direction: .put)
            guard !crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: hasSweepWick) else {
                return nil
            }
            let score = min(100.0, 78.0 + max(0.0, (38.2 - regime.chop14) * 0.6) + (macroBias < 0 ? 6.0 : 0.0))
            guard score >= minQualityScore else { return nil }
            return TechnicalSetupProposal(
                strategyID: .otcDriftContinuation1m5m,
                direction: .put,
                desiredExpiry: desired,
                setupQualityScore: score,
                hasConfirmedSweepReclaimWick: hasSweepWick,
                rationale: "OTC persistent drift continuation (PUT) + Kalman velocity + expanding EMA(9/20)"
            )
        }

        return nil
    }

    private static func consecutiveStreak(
        candles: [ClosedCandle],
        endingAt idx: Int,
        bullish: Bool,
        atr: Double
    ) -> Int {
        var count = 0
        var i = idx
        while i >= 0 {
            let c = candles[i]
            let body = c.close - c.open
            let matchesColor = bullish ? (body > 0) : (body < 0)
            if matchesColor && abs(body) > (0.25 * atr) {
                count += 1
                i -= 1
            } else {
                break
            }
        }
        return count
    }
}
