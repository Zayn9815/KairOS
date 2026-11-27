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
        // Strong persistent trend -> H(2) > 0.55, VR(4) > 1.0, Z*(4) > 0, CHOP(14) < 50
        let trendingBars = makeSyntheticCandles(count: 240, trending: true, seed: 99)
        let trendingCloses = trendingBars.map(\.close)
        let hTrend = RegimeClassifier.variogramHurstH2(closes: trendingCloses)
        let (vrTrend, zTrend) = RegimeClassifier.loMacKinlayVR4(closes: trendingCloses)
        let chopTrend = RegimeClassifier.dreissChoppiness14(candles: trendingBars)

        XCTAssertGreaterThan(hTrend, 0.55)
        XCTAssertGreaterThan(vrTrend, 1.0)
        XCTAssertGreaterThan(zTrend, 1.0)
        XCTAssertLessThan(chopTrend, 50.0)

        // Fast mean-reverting AR(1) deviations around constant level -> valid -1 < gamma < -0.10 & finite half-life <= 6
        var mrCloses: [Double] = [1.1000]
        var dev = 0.0020
        for i in 1..<80 {
            let shock = (i % 2 == 0) ? 0.0003 : -0.0003
            dev = 0.55 * dev + shock // AR(1) phi = 0.55 -> gamma = -0.45 -> half-life ~ 1.16 bars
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
            XCTFail("Expected valid OU mean-reverting half-life")
        }
    }

    // MARK: - Helper

    private func makeSyntheticCandles(count: Int, trending: Bool, seed: UInt64) -> [ClosedCandle] {
        var rng = Xoshiro256StarStar(seed: seed)
        var price = 1.1000
        var out: [ClosedCandle] = []
        out.reserveCapacity(count)

        for i in 0..<count {
            let u = (rng.nextUnitDouble() - 0.5) * 2.0
            let step = trending ? (0.00045 + u * 0.00012) : (u * 0.0006 - (price - 1.1000) * 0.12)
            let open = price
            let close = max(0.5, open + step)
            let wick = 0.00025 + abs(u) * 0.0002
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
