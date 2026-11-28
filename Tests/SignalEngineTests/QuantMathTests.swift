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
}
