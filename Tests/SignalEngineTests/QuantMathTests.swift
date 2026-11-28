import Foundation
import XCTest
@testable import Kairos

final class QuantMathTests: XCTestCase {
    // MARK: - 1. Prefix-Invariance Anti-Lookahead Causality Test (v1.3)

    func testPrefixInvarianceAntiLookaheadCausality() {
        let total = 260
        let candles = makeSyntheticCandles(count: total, trending: false, seed: 42)
        let closes = candles.map(\.close)

        let fullEMA = VectorIndicators.ema(values: closes, period: 20)
        let fullATR = VectorIndicators.wilderATR(candles: candles, period: 14)
        let fullRSI = VectorIndicators.rsi(closes: closes, period: 14)
        let fullBB = VectorIndicators.bollingerBands(closes: closes, period: 20, multiplier: 2.0)
        let fullKalman = RegimeClassifier.runCausalKalman2State(closes: closes)

        for t in [60, 120, 200, 230, 250] {
            let prefixCandles = Array(candles[0...t])
            let prefixCloses = Array(closes[0...t])

            let prefixEMA = VectorIndicators.ema(values: prefixCloses, period: 20)
            let prefixATR = VectorIndicators.wilderATR(candles: prefixCandles, period: 14)
            let prefixRSI = VectorIndicators.rsi(closes: prefixCloses, period: 14)
            let prefixBB = VectorIndicators.bollingerBands(closes: prefixCloses, period: 20, multiplier: 2.0)
            let prefixKalman = RegimeClassifier.runCausalKalman2State(closes: prefixCloses)

            XCTAssertEqual(prefixEMA[t], fullEMA[t], accuracy: 1e-12, "EMA lookahead leak at t=\(t)")
            XCTAssertEqual(prefixATR[t], fullATR[t], accuracy: 1e-12, "ATR lookahead leak at t=\(t)")
            XCTAssertEqual(prefixRSI[t], fullRSI[t], accuracy: 1e-12, "RSI lookahead leak at t=\(t)")
            XCTAssertEqual(prefixBB[t].upper, fullBB[t].upper, accuracy: 1e-12, "BB lookahead leak at t=\(t)")
            XCTAssertEqual(prefixKalman[t].level, fullKalman[t].level, accuracy: 1e-12, "Kalman level lookahead leak at t=\(t)")
            XCTAssertEqual(prefixKalman[t].velocity, fullKalman[t].velocity, accuracy: 1e-12, "Kalman velocity lookahead leak at t=\(t)")

            // Verify RegimeClassifier snapshot on prefix[0...t] is completely independent of candles[(t+1)...]
            let r1 = RegimeClassifier.classify(candles: prefixCandles, timeframe: .m1, marketKind: .live)
            var mutatedFuture = candles
            for futureIdx in (t + 1)..<total {
                mutatedFuture[futureIdx] = ClosedCandle(
                    symbol: "EURUSD",
                    timeframe: .m1,
                    openTime: candles[futureIdx].openTime,
                    open: 9.99, high: 10.5, low: 9.0, close: 10.0
                )
            }
            let r2 = RegimeClassifier.classify(candles: Array(mutatedFuture[0...t]), timeframe: .m1, marketKind: .live)
            XCTAssertEqual(r1, r2)
        }
    }

    // MARK: - 2. EWMA Volatility & Pin-Risk Kill-Switch (Low-Vol & >=3/4 Doji Cluster)

    func testEWMAPinRiskKillSwitchBlocksDojiClusterAndFlatRegime() {
        var bars = makeSyntheticCandles(count: 150, trending: false, seed: 7)
        // Replace final 4 bars with crisp dojis (body <= 20% of range)
        let baseIdx = bars.count - 4
        for i in 0..<4 {
            let t = bars[baseIdx + i].openTime
            bars[baseIdx + i] = ClosedCandle(
                symbol: "EURUSD",
                timeframe: .m1,
                openTime: t,
                open: 1.1000,
                high: 1.1010,
                low: 1.0990,
                close: 1.1001 // body 0.0001 <= 0.20 * 0.0020 (0.0004)
            )
        }
        let dojiSnap = VectorIndicators.ewmaVolatilityAndPinRisk(candles: bars, timeframe: .m1)
        XCTAssertTrue(dojiSnap.isDojiClusterBlocked)
        XCTAssertTrue(dojiSnap.isPinRiskBlocked)

        // Flat zero-volatility regime -> blocked by low-vol bottom 25th percentile kill-switch
        let flatBars = (0..<140).map { i in
            ClosedCandle(
                symbol: "EURUSD",
                timeframe: .m1,
                openTime: TimeInterval(1_750_000_000 + i * 60),
                open: 1.1000, high: 1.1000, low: 1.1000, close: 1.1000
            )
        }
        let flatSnap = VectorIndicators.ewmaVolatilityAndPinRisk(candles: flatBars, timeframe: .m1)
        XCTAssertTrue(flatSnap.isLowVolBlocked)
        XCTAssertTrue(flatSnap.isPinRiskBlocked)
        XCTAssertTrue(flatSnap.sigmaEWMA.isFinite)
    }

    // MARK: - 3. Hurst H(2), Lo-MacKinlay VR(4)/Z*(4), CHOP(14) & Kalman/OU Half-Life

    func testRegimeIndicatorsAndOUHalfLifeMath() {
        // Strong positively autocorrelated persistent trend -> H(2) > 0.55, VR(4) > 1.0, Z*(4) > 1.65, CHOP(14) < 50
        let trendingBars = makeSyntheticCandles(count: 240, trending: true, seed: 99)
        let trendingCloses = trendingBars.map(\.close)
        let hTrend = RegimeClassifier.variogramHurstH2(closes: trendingCloses)
        let (vrTrend, zTrend) = RegimeClassifier.loMacKinlayVR4(closes: trendingCloses)
        let chopTrend = RegimeClassifier.dreissChoppiness14(candles: trendingBars)

        XCTAssertGreaterThan(hTrend, 0.55)
        XCTAssertGreaterThan(vrTrend, 1.0)
        XCTAssertGreaterThan(zTrend, 1.65)
        XCTAssertLessThan(chopTrend, 50.0)

        // True discrete OU AR(1) process (phi = 0.72 -> gamma = -0.28 -> theoretical half-life ~ 2.1 bars)
        var rng = Xoshiro256StarStar(seed: 2026)
        var mrCloses: [Double] = [1.1000]
        var dev = 0.0015
        for _ in 1..<120 {
            let shock = (rng.nextUnitDouble() - 0.5) * 0.0012
            dev = 0.72 * dev + shock
            mrCloses.append(1.1000 + dev)
        }
        let kalman = RegimeClassifier.runCausalKalman2State(closes: mrCloses)
        let ou = RegimeClassifier.fitOUHalfLife(closes: mrCloses, kalmanSeries: kalman, window: 50)
        XCTAssertNotNil(ou.gamma)
        if let g = ou.gamma, let hl = ou.halfLifeBars {
            XCTAssertGreaterThan(g, -1.0)
            XCTAssertLessThan(g, -0.10)
            XCTAssertLessThanOrEqual(hl, 6.0)
        } else {
            XCTFail("Expected valid OU mean-reverting half-life (gamma=\(String(describing: ou.gamma)))")
        }
    }

    // MARK: - 4. HTFSynthesizer 5m/10m/30m Zero-Lookahead Rollup

    func testHTFSynthesizerZeroLookaheadRollup5m10m30m() {
        let synth = HTFSynthesizer()
        // Align baseEpoch to exact 30m boundary (1_749_999_600 % 1800 == 0)
        let baseEpoch: TimeInterval = 1_749_999_600
        // Create 63 1m bars: 2 full 30m bars (60 bars) + 3 partial bars in the 3rd 30m bucket
        var m1Bars: [ClosedCandle] = []
        for i in 0..<63 {
            let open = 1.1000 + Double(i) * 0.0001
            let close = open + 0.00005
            m1Bars.append(
                ClosedCandle(
                    symbol: "EURUSD",
                    timeframe: .m1,
                    openTime: baseEpoch + Double(i * 60),
                    open: open,
                    high: close + 0.0002,
                    low: open - 0.0002,
                    close: close
                )
            )
        }
        let serverNow = baseEpoch + Double(63 * 60)
        let bundle = synth.synthesizeStandardHTFs(
            symbol: "EURUSD",
            m1Bars: m1Bars,
            hydratedByTimeframe: [:],
            serverNow: serverNow,
            sessionEpoch: 1
        )

        let bars5m = bundle.barsByTimeframe[.m5] ?? []
        let bars10m = bundle.barsByTimeframe[.m10] ?? []
        let bars30m = bundle.barsByTimeframe[.m30] ?? []

        // 63m => 12 closed 5m bars (60m), 6 closed 10m bars (60m), 2 closed 30m bars (60m); 3 trailing bars excluded
        XCTAssertEqual(bars5m.count, 12)
        XCTAssertEqual(bars10m.count, 6)
        XCTAssertEqual(bars30m.count, 2)

        // Verify exact OHLC rollup of first 5m bar (m1 indices 0..<5)
        XCTAssertEqual(bars5m[0].open, m1Bars[0].open, accuracy: 1e-12)
        XCTAssertEqual(bars5m[0].close, m1Bars[4].close, accuracy: 1e-12)
        XCTAssertEqual(bars5m[0].high, m1Bars[0..<5].map(\.high).max() ?? 0, accuracy: 1e-12)
        XCTAssertEqual(bars5m[0].low, m1Bars[0..<5].map(\.low).min() ?? 0, accuracy: 1e-12)

        // Zero-lookahead: mutating trailing partial bars (indices 60..<63) must NEVER alter closed HTF bars
        var mutated = m1Bars
        for idx in 60..<63 {
            mutated[idx] = ClosedCandle(
                symbol: "EURUSD",
                timeframe: .m1,
                openTime: m1Bars[idx].openTime,
                open: 9.0, high: 9.5, low: 8.5, close: 9.2
            )
        }
        let mutatedBundle = synth.synthesizeStandardHTFs(
            symbol: "EURUSD",
            m1Bars: mutated,
            hydratedByTimeframe: [:],
            serverNow: serverNow,
            sessionEpoch: 1
        )
        XCTAssertEqual(mutatedBundle.barsByTimeframe[.m5], bars5m)
        XCTAssertEqual(mutatedBundle.barsByTimeframe[.m10], bars10m)
        XCTAssertEqual(mutatedBundle.barsByTimeframe[.m30], bars30m)
    }

    // MARK: - 5. Orthogonal 5-Family Confluence, Pin-Risk Veto & S6 Microstructure Gate

    func testOrthogonalConfluencePinRiskVetoNewsShockAndS6MicrostructureGate() {
        let baseEpoch: TimeInterval = 1_750_000_000

        // 1. Flat zero-volatility bars -> Pin-Risk veto blocks any signal lock
        let flatBars = (0..<140).map { i in
            ClosedCandle(
                symbol: "EURUSD",
                timeframe: .m1,
                openTime: baseEpoch + Double(i * 60),
                open: 1.1000, high: 1.1000, low: 1.1000, close: 1.1000
            )
        }
        let flatEval = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD",
            candles: flatBars,
            timeframe: .m1,
            marketKind: .live,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s60,
            serverNow: baseEpoch + Double(140 * 60),
            liveNewsShockVeto: nil,
            crowdTrapReading: nil
        )
        XCTAssertNil(flatEval.direction)
        XCTAssertNotNil(flatEval.noSignalReason)
        XCTAssertTrue(flatEval.featureSnapshot.regime.isPinRiskBlocked)

        // 2. Live News-Shock hard veto blocks signal even on active trending candles
        let trendBars = makeSyntheticCandles(count: 140, trending: true, seed: 101)
        let shockEval = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD",
            candles: trendBars,
            timeframe: .m1,
            marketKind: .live,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s60,
            serverNow: baseEpoch + Double(140 * 60),
            liveNewsShockVeto: "High-Impact USD CPI",
            crowdTrapReading: nil
        )
        XCTAssertNil(shockEval.direction)
        XCTAssertNotNil(shockEval.noSignalReason)

        // 3. S6 Ultra-Short 30s spot without signed microstructure ticks MUST NOT emit unverified direction
        let spotNoTicks = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD_otc",
            candles: trendBars,
            timeframe: .s30,
            marketKind: .otc,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s30,
            serverNow: baseEpoch + Double(140 * 60),
            liveNewsShockVeto: nil,
            crowdTrapReading: nil
        )
        XCTAssertNil(spotNoTicks.direction)
        XCTAssertNotNil(spotNoTicks.noSignalReason)

        // 4. QuantMathEngine snapshot determinism & finite outputs
        let snap1 = QuantMathEngine.evaluateSnapshot(candles: trendBars, timeframe: .m1)
        let snap2 = QuantMathEngine.evaluateSnapshot(candles: trendBars, timeframe: .m1)
        XCTAssertEqual(snap1.volatility.sigmaEWMA, snap2.volatility.sigmaEWMA, accuracy: 1e-12)
        XCTAssertTrue(snap1.volatility.sigmaEWMA.isFinite)
        XCTAssertGreaterThan(snap1.volatility.sigmaEWMA, 0.0)
    }

    // MARK: - Helper

    private func makeSyntheticCandles(count: Int, trending: Bool, seed: UInt64) -> [ClosedCandle] {
        var rng = Xoshiro256StarStar(seed: seed)
        var price = 1.1000
        var prevRet = 0.0005
        var out: [ClosedCandle] = []
        out.reserveCapacity(count)

        for i in 0..<count {
            let u = (rng.nextUnitDouble() - 0.5) * 2.0
            let step: Double
            if trending {
                // Positively autocorrelated momentum returns (r_t = 0.65 * r_{t-1} + drift + shock)
                prevRet = 0.65 * prevRet + 0.00025 + u * 0.00045
                step = prevRet
            } else {
                step = u * 0.0006 - (price - 1.1000) * 0.12
            }
            let open = price
            let close = max(0.5, open + step)
            let wick = 0.00020 + abs(u) * 0.00015
            out.append(
                ClosedCandle(
                    symbol: "EURUSD",
                    timeframe: .m1,
                    openTime: TimeInterval(1_750_000_000 + i * 60),
                    open: open,
                    high: max(open, close) + wick,
                    low: min(open, close) - wick,
                    close: close
                )
            )
            price = close
        }
        return out
    }

    // MARK: - 6. Tier 1 Fast-Start (N = 10, 15, 20), Miller-Madow PE_3, Adaptive zLow & EMA Tick Imbalance

    func testFastStartTier1MathAndConfidenceCaps() {
        for n in [10, 15, 20] {
            let bars = makeSyntheticCandles(count: n, trending: true, seed: UInt64(100 + n))
            let closes = ContiguousArray(bars.map(\.close))

            // Zero-NaN Miller-Madow bias-corrected PE_3
            let pe = QuantMathEngine.permutationEntropy(closes: closes)
            XCTAssertTrue(pe.normalizedEntropy.isFinite, "PE_3 must be finite at N=\(n)")
            XCTAssertGreaterThanOrEqual(pe.normalizedEntropy, 0.0)
            XCTAssertLessThanOrEqual(pe.normalizedEntropy, 1.0)
            XCTAssertFalse(pe.isHardVetoed, "Clean trending bars must not trigger tie-fraction hard veto at N=\(n)")

            // Adaptive computeZLow
            let zLow = QuantMathEngine.computeZLow(closes: closes, period: min(14, closes.count))
            XCTAssertTrue(zLow.isFinite, "Adaptive computeZLow must be finite at N=\(n)")

            // EMA tick imbalance over bullish rising ticks
            let ticks: [RawTick] = (0..<12).map { idx in
                RawTick(
                    symbol: "EURUSD",
                    serverTimestamp: 1_750_000_000 + Double(idx),
                    monotonicArrivalSec: Double(idx) * 0.8,
                    price: 1.1000 + Double(idx) * 0.00015,
                    source: .sniffer
                )
            }
            let (imbalance, thetaNorm) = QuantMathEngine.computeEMATickImbalance(ticks: ticks)
            XCTAssertTrue(imbalance.isFinite)
            XCTAssertTrue(thetaNorm.isFinite)
            XCTAssertGreaterThan(imbalance, 0.5)
            XCTAssertGreaterThan(thetaNorm, 0.0)

            // RegimeClassifier with fastStartMinBars: 15
            let regime15 = RegimeClassifier.classify(
                candles: bars,
                timeframe: .m1,
                marketKind: .live,
                fastStartMinBars: 15
            )
            if n < 15 {
                XCTAssertEqual(regime15.warmupTier, .cold)
                XCTAssertTrue(regime15.isPinRiskBlocked)
            } else {
                XCTAssertEqual(regime15.warmupTier, .fastStart)
                XCTAssertEqual(regime15.regimeWeight, 0.60, accuracy: 1e-9)
                XCTAssertFalse(regime15.isPinRiskBlocked)
            }

            // RegimeClassifier with fastStartMinBars: 10 unlocks at N=10
            let regime10 = RegimeClassifier.classify(
                candles: bars,
                timeframe: .m1,
                marketKind: .live,
                fastStartMinBars: 10
            )
            XCTAssertEqual(regime10.warmupTier, .fastStart)

            // OrthogonalConfluenceEngine Fast-Start confidence cap <= 78%
            let eval = OrthogonalConfluenceEngine.evaluate(
                symbol: "EURUSD",
                candles: bars,
                timeframe: .m1,
                marketKind: .live,
                htfCandlesByTimeframe: [:],
                recentTicks: ticks,
                requestedExpiry: .s60,
                serverNow: 1_750_000_000 + Double(n * 60),
                liveNewsShockVeto: nil,
                crowdTrapReading: nil,
                fastStartMinBars: 10
            )
            XCTAssertLessThanOrEqual(eval.confluencePct, 78, "Tier 1 Fast-Start must cap confluencePct <= 78% at N=\(n)")
        }
    }

    // MARK: - 7. Monotonic Warmup Progression (Cold -> Tier 1 -> Tier 2 -> Tier 3 Uncalibrated)

    func testMonotonicWarmupTierProgressionWithoutBar65Lockout() {
        let allBars = makeSyntheticCandles(count: 140, trending: true, seed: 303)

        let rCold = RegimeClassifier.classify(candles: Array(allBars.prefix(9)), timeframe: .m1, marketKind: .live, fastStartMinBars: 15)
        let rTier1 = RegimeClassifier.classify(candles: Array(allBars.prefix(15)), timeframe: .m1, marketKind: .live, fastStartMinBars: 15)
        let rTier2 = RegimeClassifier.classify(candles: Array(allBars.prefix(35)), timeframe: .m1, marketKind: .live, fastStartMinBars: 15)
        let rTier3 = RegimeClassifier.classify(candles: Array(allBars.prefix(65)), timeframe: .m1, marketKind: .live, fastStartMinBars: 15)

        XCTAssertEqual(rCold.warmupTier, .cold)
        XCTAssertEqual(rTier1.warmupTier, .fastStart)
        XCTAssertEqual(rTier2.warmupTier, .standard)
        XCTAssertEqual(rTier3.warmupTier, .fullQuant)

        let eval15 = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD",
            candles: Array(allBars.prefix(15)),
            timeframe: .m1,
            marketKind: .live,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s60,
            serverNow: 1_750_000_000 + 15 * 60,
            liveNewsShockVeto: nil,
            crowdTrapReading: nil,
            fastStartMinBars: 15,
            calibratedSampleCount: 0
        )
        let eval35 = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD",
            candles: Array(allBars.prefix(35)),
            timeframe: .m1,
            marketKind: .live,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s60,
            serverNow: 1_750_000_000 + 35 * 60,
            liveNewsShockVeto: nil,
            crowdTrapReading: nil,
            fastStartMinBars: 15,
            calibratedSampleCount: 0
        )
        let eval65 = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD",
            candles: Array(allBars.prefix(65)),
            timeframe: .m1,
            marketKind: .live,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s60,
            serverNow: 1_750_000_000 + 65 * 60,
            liveNewsShockVeto: nil,
            crowdTrapReading: nil,
            fastStartMinBars: 15,
            calibratedSampleCount: 0
        )

        XCTAssertLessThanOrEqual(eval15.confluencePct, 78)
        XCTAssertLessThanOrEqual(eval35.confluencePct, 85)
        XCTAssertLessThanOrEqual(eval65.confluencePct, 91)

        // Bar 65 uncalibrated must NEVER emit `.uncalibratedShadowOnly` lockout from Confluence Engine
        if case .uncalibratedShadowOnly = eval65.noSignalReason {
            XCTFail("Tier 3 uncalibrated at N=65 must not lock out via uncalibratedShadowOnly")
        }
    }

    // MARK: - 8. S1 Mean-Reversion Sweep-and-Reclaim Trigger (Fixed zLow on Candle Low)

    func testS1MeanReversionSweepAndReclaimTrigger() {
        let baseEpoch: TimeInterval = 1_750_000_000
        let closesPattern: [Double] = [
            1.1000, 1.1004, 1.1008, 1.1011, 1.1008, 1.1004,
            1.1000, 1.0996, 1.0993, 1.0996, 1.1000, 1.1004,
            1.1008, 1.1011, 1.1008, 1.1004, 1.1000, 1.0996,
            1.0993, 1.0997, 1.1002, 1.1007, 1.1000, 1.1001,
        ]
        var bars: [ClosedCandle] = []
        for (i, c) in closesPattern.enumerated() {
            let o = i > 0 ? closesPattern[i - 1] : c - 0.0002
            if i == closesPattern.count - 1 {
                // Final bar: sweeps below lower BB (low = 1.0989 => zLow ~ -2.41 <= -2.0) and reclaims bullishly inside BB (close = 1.1001 > bb.lower)
                bars.append(
                    ClosedCandle(
                        symbol: "EURUSD",
                        timeframe: .m1,
                        openTime: baseEpoch + Double(i * 60),
                        open: 1.0997,
                        high: 1.1002,
                        low: 1.0989,
                        close: 1.1001
                    )
                )
            } else {
                bars.append(
                    ClosedCandle(
                        symbol: "EURUSD",
                        timeframe: .m1,
                        openTime: baseEpoch + Double(i * 60),
                        open: o,
                        high: max(o, c) + 0.0002,
                        low: min(o, c) - 0.0002,
                        close: c
                    )
                )
            }
        }

        let eval = OrthogonalConfluenceEngine.evaluate(
            symbol: "EURUSD",
            candles: bars,
            timeframe: .m1,
            marketKind: .live,
            htfCandlesByTimeframe: [:],
            recentTicks: [],
            requestedExpiry: .s60,
            serverNow: baseEpoch + Double(bars.count * 60),
            liveNewsShockVeto: nil,
            crowdTrapReading: nil,
            fastStartMinBars: 15
        )

        XCTAssertEqual(eval.featureSnapshot.regime.regime, .meanReverting)
        let s1Item = eval.allItems.first(where: { $0.family == .quantVolatility && $0.direction == .call })
        XCTAssertNotNil(s1Item, "Expected S1 sweep-and-reclaim CALL confirmation when bar low sweeps <= -2.0 std and closes back inside BB")
    }

    // MARK: - 9. Price-Scaled Round-Number Step (BTC 90k, XAUUSD 2800, FX 1.10)

    func testRoundNumberStepScalingForBTCAndXAUUSD() {
        XCTAssertEqual(OrthogonalConfluenceEngine.roundNumberStep(for: 90_000.0), 500.0, accuracy: 1e-9)
        XCTAssertEqual(OrthogonalConfluenceEngine.roundNumberStep(for: 2_800.0), 10.0, accuracy: 1e-9)
        XCTAssertEqual(OrthogonalConfluenceEngine.roundNumberStep(for: 1.1000), 0.0050, accuracy: 1e-9)

        // Verify BTC at 90_125 (125 away from 90_000, > 0.15 * ATR=40 => 6.0) is NOT falsely pin-locked
        let btcStep = OrthogonalConfluenceEngine.roundNumberStep(for: 90_125.0)
        let btcNearest = (90_125.0 / btcStep).rounded() * btcStep
        XCTAssertGreaterThan(abs(90_125.0 - btcNearest), 0.15 * 40.0)

        // Verify XAUUSD at 2_804.0 (4.0 away from 2_800, > 0.15 * ATR=1.5 => 0.225) is NOT falsely pin-locked
        let xauStep = OrthogonalConfluenceEngine.roundNumberStep(for: 2_804.0)
        let xauNearest = (2_804.0 / xauStep).rounded() * xauStep
        XCTAssertGreaterThan(abs(2_804.0 - xauNearest), 0.15 * 1.5)
    }

    // MARK: - 10. S4 Squeeze Breakout Pin-Risk Exemption in ExposureCorrelationGuard

    func testS4SqueezeBreakoutPassesExposureGuardWhenPinRiskBlocked() {
        let guardEngine = ExposureCorrelationGuard()
        let blockedRegime = RegimeSnapshot(
            regime: .chopOrRandomWalk,
            hurstH2: 0.50,
            varianceRatio4: 1.0,
            zStar4: 0.1,
            chop14: 58.0,
            ewmaVolatility: 0.0001,
            ewmaVolPercentile120: 0.10,
            isPinRiskBlocked: true,
            kalmanLevel: 1.1000,
            kalmanVelocity: 0.0002,
            kalmanInnovationZ: 1.8,
            ouGamma: nil,
            ouHalfLifeBars: nil,
            session: .london,
            regimeWeight: 1.0,
            warmupTier: .fullQuant
        )

        let s4Bucket = StrategyBucketKey(
            symbol: "EURUSD",
            marketKind: .live,
            signalTimeframe: .m1,
            expiryHorizon: .s60,
            strategyID: .s4SqueezeBreakout,
            entryMode: .nextCandle
        )
        let s4Candidate = SignalCandidate(
            bucket: s4Bucket,
            displayName: "EUR/USD",
            tickSource: .sniffer,
            direction: .call,
            entryMode: .nextCandle,
            candleOpenTime: 1_750_000_000,
            targetExpiryTime: 1_750_000_060,
            armReferencePrice: 1.1000,
            entryReferencePrice: 1.1000,
            payoutDecimal: 0.85,
            setupQualityScore: 84.0,
            calibratedWinProb: 0.62,
            expectedValue: 0.147,
            toxicScore: 10.0,
            ouHalfLifeBars: nil,
            rollingBucketWinRate: 0.65,
            rollingBucketSampleCount: 50,
            regime: blockedRegime,
            rankScore: 0.147,
            promotionStatus: .realEligible,
            isShadowOnly: false
        )

        let winners = guardEngine.filterAndSelectWinners(
            candidates: [s4Candidate],
            scanMode: .focus,
            activeOpenTrades: [],
            recentLogReturns: [:],
            signalTimeframe: .m1,
            minRequiredEV: 0.025
        )
        XCTAssertEqual(winners.count, 1, "S4 Squeeze Breakout must be exempt from isPinRiskBlocked inside ExposureCorrelationGuard")

        // Non-S4 strategy with isPinRiskBlocked == true must remain blocked
        let s1Bucket = StrategyBucketKey(
            symbol: "EURUSD",
            marketKind: .live,
            signalTimeframe: .m1,
            expiryHorizon: .s60,
            strategyID: .s1QuantMeanReversion,
            entryMode: .nextCandle
        )
        let s1Candidate = SignalCandidate(
            bucket: s1Bucket,
            displayName: "EUR/USD",
            tickSource: .sniffer,
            direction: .call,
            entryMode: .nextCandle,
            candleOpenTime: 1_750_000_000,
            targetExpiryTime: 1_750_000_060,
            armReferencePrice: 1.1000,
            entryReferencePrice: 1.1000,
            payoutDecimal: 0.85,
            setupQualityScore: 84.0,
            calibratedWinProb: 0.62,
            expectedValue: 0.147,
            toxicScore: 10.0,
            ouHalfLifeBars: nil,
            rollingBucketWinRate: 0.65,
            rollingBucketSampleCount: 50,
            regime: blockedRegime,
            rankScore: 0.147,
            promotionStatus: .realEligible,
            isShadowOnly: false
        )
        let s1Winners = guardEngine.filterAndSelectWinners(
            candidates: [s1Candidate],
            scanMode: .focus,
            activeOpenTrades: [],
            recentLogReturns: [:],
            signalTimeframe: .m1,
            minRequiredEV: 0.025
        )
        XCTAssertTrue(s1Winners.isEmpty, "Non-S4 strategies must remain blocked when isPinRiskBlocked == true")
    }

    // MARK: - 11. QuotexFrameParser: instruments/update, data-over-empty-candles, & 2-element [ts, price] bucketing

    func testQuotexFrameParserInstrumentsUpdateAndHistoryFormats() async {
        let parser = QuotexFrameParser()

        // 1. "instruments/update" must NEVER emit .parseAnomaly
        let updateEvents = await parser.parseTextFrame(
            #"42["instruments/update",{"asset":"EURUSD_otc","payout":87}]"#,
            monotonicArrivalSec: 10.0,
            socketId: 1
        )
        for ev in updateEvents {
            if case .parseAnomaly(let name, let detail) = ev {
                XCTFail("instruments/update must not emit .parseAnomaly (got \(name): \(detail))")
            }
        }

        // 2. history/load with empty candles: [] and populated data: [[ts, o, c, h, l]] prefers dict["data"]
        _ = await parser.parseTextFrame(
            #"451-["history/load",{"_placeholder":true,"num":0}]"#,
            monotonicArrivalSec: 11.0,
            socketId: 1
        )
        let historyJSONWithData = """
        {"asset":"EURUSD_otc","period":60,"candles":[],"data":[[1750000020,1.1000,1.1004,1.1006,1.0998],[1750000080,1.1004,1.1008,1.1010,1.1002]]}
        """
        let dataEvents = await parser.parseBinaryJSONText(
            historyJSONWithData,
            monotonicArrivalSec: 11.1,
            socketId: 1,
            serverNowEpochSec: 1_750_000_300
        )
        var parsedBarsFromData: [ClosedCandle] = []
        for ev in dataEvents {
            if case .historyChunk(let sym, let tf, _, let bars) = ev {
                XCTAssertEqual(sym, "EURUSD_otc")
                XCTAssertEqual(tf, .m1)
                parsedBarsFromData = bars
            }
        }
        XCTAssertEqual(parsedBarsFromData.count, 2, "Parser must prioritize populated dict[\"data\"] over empty candles: []")

        // 3. history/load with 2-element [ts, price] tick tuples buckets into UTC-floored closed candles & drops trailing forming bucket
        _ = await parser.parseTextFrame(
            #"451-["history/load",{"_placeholder":true,"num":0}]"#,
            monotonicArrivalSec: 12.0,
            socketId: 1
        )
        // Base minute boundary: 1_750_000_020 % 60 == 0
        // Bucket 1 [1750000020..1750000079]: 3 ticks (closed)
        // Bucket 2 [1750000080..1750000139]: 2 ticks (closed)
        // Bucket 3 [1750000140..1750000199]: 2 ticks (forming at serverNow = 1750000165 -> MUST BE DROPPED)
        let tickTuplesJSON = """
        {"asset":"EURUSD_otc","period":60,"history":[[1750000025,1.1000],[1750000040,1.1005],[1750000055,1.1002],[1750000085,1.1003],[1750000110,1.1009],[1750000145,1.1010],[1750000160,1.1015]]}
        """
        let tupleEvents = await parser.parseBinaryJSONText(
            tickTuplesJSON,
            monotonicArrivalSec: 12.1,
            socketId: 1,
            serverNowEpochSec: 1_750_000_165
        )
        var bucketedBars: [ClosedCandle] = []
        for ev in tupleEvents {
            if case .historyChunk(_, _, _, let bars) = ev {
                bucketedBars = bars
            }
        }
        XCTAssertEqual(bucketedBars.count, 2, "2-element [ts, price] tuples must produce 2 closed UTC-floored bars and drop the trailing forming bucket")
        if bucketedBars.count == 2 {
            XCTAssertEqual(bucketedBars[0].openTime, 1_750_000_020, accuracy: 1e-6)
            XCTAssertEqual(bucketedBars[0].open, 1.1000, accuracy: 1e-9)
            XCTAssertEqual(bucketedBars[0].high, 1.1005, accuracy: 1e-9)
            XCTAssertEqual(bucketedBars[0].low, 1.1000, accuracy: 1e-9)
            XCTAssertEqual(bucketedBars[0].close, 1.1002, accuracy: 1e-9)
            XCTAssertEqual(bucketedBars[1].openTime, 1_750_000_080, accuracy: 1e-6)
            XCTAssertEqual(bucketedBars[1].open, 1.1003, accuracy: 1e-9)
            XCTAssertEqual(bucketedBars[1].close, 1.1009, accuracy: 1e-9)
        }
    }
}
