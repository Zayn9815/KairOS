import Accelerate
import Foundation

public struct BollingerReading: Sendable, Equatable {
    public let middle: Double
    public let upper: Double
    public let lower: Double
    public let stdDev: Double
}

public struct StochasticReading: Sendable, Equatable {
    public let k: Double
    public let d: Double
}

public struct EWMAVolatilitySnapshot: Sendable, Equatable {
    public let sigmaEWMA: Double
    public let percentile120: Double
    public let dojiCountLast4: Int
    public let isDojiClusterBlocked: Bool
    public let isLowVolBlocked: Bool
    public let isPinRiskBlocked: Bool
}

/// Strictly causal, Accelerate (`vDSP`)-backed quantitative indicators with full
/// NaN / Inf / non-positive log / zero-division guards.
///
/// Prefix-Invariance Guarantee: Every function computes bar `t` exclusively from
/// `candles[0...t]` so running on `candles[0...t]` yields bit-identical output to
/// index `t` of running on `candles[0...T]`.
public enum VectorIndicators {
    // MARK: - Causal EMA

    public static func ema(values: [Double], period: Int) -> [Double] {
        guard !values.isEmpty, period > 0 else { return [] }
        let alpha = 2.0 / Double(period + 1)
        let oneMinusAlpha = 1.0 - alpha
        var out = [Double](repeating: 0.0, count: values.count)
        var current = sanitize(values[0], fallback: 0.0)
        out[0] = current
        for i in 1..<values.count {
            let v = sanitize(values[i], fallback: current)
            current = (alpha * v) + (oneMinusAlpha * current)
            out[i] = current
        }
        return out
    }

    // MARK: - Causal Wilder ATR(14)

    public static func wilderATR(candles: [ClosedCandle], period: Int = 14) -> [Double] {
        guard !candles.isEmpty, period > 0 else { return [] }
        let count = candles.count
        var tr = [Double](repeating: 0.0, count: count)
        tr[0] = max(0.0, candles[0].high - candles[0].low)
        for i in 1..<count {
            let prevClose = candles[i - 1].close
            let hl = candles[i].high - candles[i].low
            let hc = abs(candles[i].high - prevClose)
            let lc = abs(candles[i].low - prevClose)
            tr[i] = sanitize(max(hl, max(hc, lc)), fallback: 0.0)
        }

        var atr = [Double](repeating: 0.0, count: count)
        let seedLen = min(period, count)
        var runningSum = 0.0
        for i in 0..<seedLen {
            runningSum += tr[i]
            atr[i] = runningSum / Double(i + 1)
        }
        if count > period {
            var prev = atr[period - 1]
            let pDouble = Double(period)
            for i in period..<count {
                prev = ((prev * (pDouble - 1.0)) + tr[i]) / pDouble
                atr[i] = max(0.0, sanitize(prev, fallback: 0.0))
            }
        }
        return atr
    }

    // MARK: - Causal Wilder RSI

    public static func rsi(closes: [Double], period: Int = 14) -> [Double] {
        guard !closes.isEmpty, period > 0 else { return [] }
        let n = closes.count
        var out = [Double](repeating: 50.0, count: n)
        guard n > 1 else { return out }

        var avgGain = 0.0
        var avgLoss = 0.0
        let pDouble = Double(period)

        for i in 1..<n {
            let delta = sanitize(closes[i] - closes[i - 1], fallback: 0.0)
            let gain = max(delta, 0.0)
            let loss = max(-delta, 0.0)

            if i <= period {
                avgGain += gain
                avgLoss += loss
                if i == period {
                    avgGain /= pDouble
                    avgLoss /= pDouble
                    out[i] = rsiFromAverages(avgGain: avgGain, avgLoss: avgLoss)
                } else {
                    let denom = Double(i)
                    out[i] = rsiFromAverages(avgGain: avgGain / denom, avgLoss: avgLoss / denom)
                }
            } else {
                avgGain = ((avgGain * (pDouble - 1.0)) + gain) / pDouble
                avgLoss = ((avgLoss * (pDouble - 1.0)) + loss) / pDouble
                out[i] = rsiFromAverages(avgGain: avgGain, avgLoss: avgLoss)
            }
        }
        return out
    }

    private static func rsiFromAverages(avgGain: Double, avgLoss: Double) -> Double {
        if avgLoss <= 1e-15 {
            return avgGain <= 1e-15 ? 50.0 : 100.0
        }
        let rs = avgGain / avgLoss
        return max(0.0, min(100.0, 100.0 - (100.0 / (1.0 + rs))))
    }

    // MARK: - Causal Bollinger Bands (vDSP Mean & StdDev)

    public static func bollingerBands(
        closes: [Double],
        period: Int = 20,
        multiplier: Double = 2.0
    ) -> [BollingerReading] {
        guard !closes.isEmpty, period > 0 else { return [] }
        var result: [BollingerReading] = []
        result.reserveCapacity(closes.count)

        for i in 0..<closes.count {
            let start = max(0, i - period + 1)
            let slice = Array(closes[start...i])
            var mean = 0.0
            var stdDev = 0.0
            vDSP_normalizeD(slice, 1, nil, 1, &mean, &stdDev, vDSP_Length(slice.count))
            // vDSP_normalizeD returns population standard deviation when n >= 1; guard non-finite
            mean = sanitize(mean, fallback: closes[i])
            stdDev = max(0.0, sanitize(stdDev, fallback: 0.0))
            result.append(
                BollingerReading(
                    middle: mean,
                    upper: mean + multiplier * stdDev,
                    lower: mean - multiplier * stdDev,
                    stdDev: stdDev
                )
            )
        }
        return result
    }

    // MARK: - Causal Stochastic (5, 3, 3)

    public static func stochastic(
        candles: [ClosedCandle],
        kPeriod: Int = 5,
        smoothK: Int = 3,
        dPeriod: Int = 3
    ) -> [StochasticReading] {
        guard !candles.isEmpty else { return [] }
        var rawK = [Double](repeating: 50.0, count: candles.count)
        for i in 0..<candles.count {
            let start = max(0, i - kPeriod + 1)
            var highest = -Double.infinity
            var lowest = Double.infinity
            for j in start...i {
                if candles[j].high > highest { highest = candles[j].high }
                if candles[j].low < lowest { lowest = candles[j].low }
            }
            let span = highest - lowest
            if span > 1e-12 {
                rawK[i] = max(0.0, min(100.0, ((candles[i].close - lowest) / span) * 100.0))
            } else {
                rawK[i] = 50.0
            }
        }

        let smoothedK = simpleMovingAverage(values: rawK, period: smoothK)
        let smoothedD = simpleMovingAverage(values: smoothedK, period: dPeriod)
        return zip(smoothedK, smoothedD).map { StochasticReading(k: $0, d: $1) }
    }

    public static func simpleMovingAverage(values: [Double], period: Int) -> [Double] {
        guard !values.isEmpty, period > 0 else { return [] }
        var out = [Double](repeating: 0.0, count: values.count)
        var running = 0.0
        for i in 0..<values.count {
            running += sanitize(values[i], fallback: 0.0)
            if i >= period {
                running -= sanitize(values[i - period], fallback: 0.0)
                out[i] = running / Double(period)
            } else {
                out[i] = running / Double(i + 1)
            }
        }
        return out
    }

    // MARK: - Linear Regression R^2 (Optional 30m/1h OTC Macro-Drift Bias)

    public static func linearRegressionRSquared(closes: [Double], window: Int = 20) -> (slope: Double, rSquared: Double) {
        guard closes.count >= 3 else { return (0.0, 0.0) }
        let n = min(window, closes.count)
        let y = Array(closes.suffix(n))
        let meanX = Double(n - 1) * 0.5
        var meanY = 0.0
        vDSP_meanvD(y, 1, &meanY, vDSP_Length(n))

        var sxx = 0.0
        var sxy = 0.0
        var syy = 0.0
        for i in 0..<n {
            let dx = Double(i) - meanX
            let dy = y[i] - meanY
            sxx += dx * dx
            sxy += dx * dy
            syy += dy * dy
        }
        guard sxx > 1e-15, syy > 1e-15 else { return (0.0, 0.0) }
        let slope = sxy / sxx
        let r = sxy / sqrt(sxx * syy)
        let r2 = max(0.0, min(1.0, r * r))
        return (sanitize(slope, fallback: 0.0), sanitize(r2, fallback: 0.0))
    }

    // MARK: - Incremental EWMA Volatility & Pin-Risk Kill-Switch (v1.3)

    /// Computes strictly causal incremental EWMA volatility (`sigma_ewma`), rolling 120-bar
    /// percentile (`ewmaVolPercentile120`), and Doji cluster kill-switch (`>= 3` of last 4 bars
    /// with body <= 20% of range).
    public static func ewmaVolatilityAndPinRisk(
        candles: [ClosedCandle],
        timeframe: Timeframe
    ) -> EWMAVolatilitySnapshot {
        let count = candles.count
        guard count >= 2 else {
            return EWMAVolatilitySnapshot(
                sigmaEWMA: 0.0,
                percentile120: 0.5,
                dojiCountLast4: 0,
                isDojiClusterBlocked: false,
                isLowVolBlocked: false,
                isPinRiskBlocked: false
            )
        }

        // Compute causal log returns r[t] = log(close[t] / close[t-1]) for t = 1..<count
        var logReturns = [Double](repeating: 0.0, count: count)
        for i in 1..<count {
            let prev = candles[i - 1].close
            let curr = candles[i].close
            if prev > 0 && curr > 0 {
                let r = log(curr / prev)
                logReturns[i] = r.isFinite ? r : 0.0
            }
        }

        let lambda = timeframe.ewmaLambda
        let oneMinusLambda = 1.0 - lambda
        let seedEnd = min(20, count - 1)

        // Seed variance from sample variance of initial up-to-20 returns
        var seedMean = 0.0
        if seedEnd >= 1 {
            for i in 1...seedEnd { seedMean += logReturns[i] }
            seedMean /= Double(seedEnd)
        }
        var seedVar = 0.0
        if seedEnd >= 2 {
            for i in 1...seedEnd {
                let d = logReturns[i] - seedMean
                seedVar += d * d
            }
            seedVar /= Double(seedEnd - 1)
        } else if seedEnd == 1 {
            seedVar = logReturns[1] * logReturns[1]
        }

        // Strictly causal EWMA variance recurrence: sigma2_t = lambda * sigma2_{t-1} + (1 - lambda) * r_{t-1}^2
        var sigmas = [Double](repeating: 0.0, count: count)
        var sigma2 = max(0.0, sanitize(seedVar, fallback: 0.0))
        for i in 0..<count {
            if i <= seedEnd {
                // During initial seed bars, use strictly prefix variance up to bar i so prefix invariance holds!
                if i >= 2 {
                    var m = 0.0
                    for j in 1...i { m += logReturns[j] }
                    m /= Double(i)
                    var v = 0.0
                    for j in 1...i {
                        let d = logReturns[j] - m
                        v += d * d
                    }
                    sigma2 = v / Double(i - 1)
                } else if i == 1 {
                    sigma2 = logReturns[1] * logReturns[1]
                }
            } else {
                let rPrev = logReturns[i - 1]
                sigma2 = (lambda * sigma2) + (oneMinusLambda * rPrev * rPrev)
            }
            sigmas[i] = sqrt(max(0.0, sanitize(sigma2, fallback: 0.0)))
        }

        let currentSigma = sigmas[count - 1]

        // Rolling 120-bar percentile rank (causal window ending at count - 1)
        let windowStart = max(1, count - 120)
        let windowSlice = sigmas[windowStart..<count]
        let percentile120: Double
        if windowSlice.count >= 20 {
            var lessOrEqual = 0
            for val in windowSlice {
                if val <= currentSigma + 1e-15 {
                    lessOrEqual += 1
                }
            }
            // Use strict-less + 0.5*equal mid-rank so constant flat zero-vol series scores 0.0 (blocked)
            var strictlyLess = 0
            for val in windowSlice {
                if val < currentSigma - 1e-15 {
                    strictlyLess += 1
                }
            }
            if currentSigma <= 1e-12 {
                percentile120 = 0.0
            } else {
                percentile120 = Double(strictlyLess) / Double(windowSlice.count)
                _ = lessOrEqual
            }
        } else {
            percentile120 = currentSigma <= 1e-12 ? 0.0 : 0.5
        }

        // Doji cluster detector: >= 3 of last 4 closed bars with body <= 20% of range
        let recent4 = candles.suffix(4)
        var dojiCount = 0
        for c in recent4 {
            let body = abs(c.close - c.open)
            let range = max(c.high - c.low, 1e-12)
            if body <= 0.20 * range {
                dojiCount += 1
            }
        }

        let isDojiClusterBlocked = recent4.count >= 4 && dojiCount >= 3
        let isLowVolBlocked = (windowSlice.count >= 20 && percentile120 < 0.25) || currentSigma <= 1e-12
        return EWMAVolatilitySnapshot(
            sigmaEWMA: currentSigma,
            percentile120: max(0.0, min(1.0, percentile120)),
            dojiCountLast4: dojiCount,
            isDojiClusterBlocked: isDojiClusterBlocked,
            isLowVolBlocked: isLowVolBlocked,
            isPinRiskBlocked: isLowVolBlocked || isDojiClusterBlocked
        )
    }

    // MARK: - vDSP Pearson Correlation (60-Bar Exposure Guard)

    public static func pearsonCorrelation(
        _ lhs: ContiguousArray<Double>,
        _ rhs: ContiguousArray<Double>
    ) -> Double {
        let n = min(lhs.count, rhs.count)
        guard n >= 5 else { return 0.0 }

        let x = Array(lhs.suffix(n))
        let y = Array(rhs.suffix(n))

        var meanX = 0.0
        var meanY = 0.0
        vDSP_meanvD(x, 1, &meanX, vDSP_Length(n))
        vDSP_meanvD(y, 1, &meanY, vDSP_Length(n))

        var negMeanX = -meanX
        var negMeanY = -meanY
        var dx = [Double](repeating: 0.0, count: n)
        var dy = [Double](repeating: 0.0, count: n)
        vDSP_vsaddD(x, 1, &negMeanX, &dx, 1, vDSP_Length(n))
        vDSP_vsaddD(y, 1, &negMeanY, &dy, 1, vDSP_Length(n))

        var dotXY = 0.0
        var dotXX = 0.0
        var dotYY = 0.0
        vDSP_dotprD(dx, 1, dy, 1, &dotXY, vDSP_Length(n))
        vDSP_dotprD(dx, 1, dx, 1, &dotXX, vDSP_Length(n))
        vDSP_dotprD(dy, 1, dy, 1, &dotYY, vDSP_Length(n))

        let denom = sqrt(max(0.0, dotXX * dotYY))
        guard denom > 1e-15 else { return 0.0 }
        return max(-1.0, min(1.0, sanitize(dotXY / denom, fallback: 0.0)))
    }

    private static func sanitize(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? value : fallback
    }
}
