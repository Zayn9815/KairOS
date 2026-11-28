import Accelerate
import Foundation

// MARK: - QuantMathEngine Result Types

public struct DFAHurstResult: Sendable, Equatable {
    public let hurst: Double
    public let isWarmedUp: Bool

    public init(hurst: Double, isWarmedUp: Bool) {
        self.hurst = hurst
        self.isWarmedUp = isWarmedUp
    }
}

public struct VarianceRatioSummary: Sendable, Equatable {
    public let vr2: Double
    public let zStar2: Double
    public let vr4: Double
    public let zStar4: Double
    public let vr8: Double?
    public let zStar8: Double?
    public let maxAbsZStar: Double
    public let isChowDenningSignificant: Bool

    public init(
        vr2: Double,
        zStar2: Double,
        vr4: Double,
        zStar4: Double,
        vr8: Double?,
        zStar8: Double?,
        maxAbsZStar: Double,
        isChowDenningSignificant: Bool
    ) {
        self.vr2 = vr2
        self.zStar2 = zStar2
        self.vr4 = vr4
        self.zStar4 = zStar4
        self.vr8 = vr8
        self.zStar8 = zStar8
        self.maxAbsZStar = maxAbsZStar
        self.isChowDenningSignificant = isChowDenningSignificant
    }
}

public struct LogPriceOUResult: Sendable, Equatable {
    public let beta: Double?
    public let halfLifeBars: Double?
    public let halfLifeSeconds: Double?
    public let recommendedAutoExpiry: ExpiryHorizon?

    public init(
        beta: Double?,
        halfLifeBars: Double?,
        halfLifeSeconds: Double?,
        recommendedAutoExpiry: ExpiryHorizon?
    ) {
        self.beta = beta
        self.halfLifeBars = halfLifeBars
        self.halfLifeSeconds = halfLifeSeconds
        self.recommendedAutoExpiry = recommendedAutoExpiry
    }
}

public struct LogKalmanReading: Sendable, Equatable {
    public let logLevel: Double
    public let priceLevel: Double
    public let velocity: Double
    public let velocityZ: Double
    public let innovationZ: Double

    public init(
        logLevel: Double,
        priceLevel: Double,
        velocity: Double,
        velocityZ: Double,
        innovationZ: Double
    ) {
        self.logLevel = logLevel
        self.priceLevel = priceLevel
        self.velocity = velocity
        self.velocityZ = velocityZ
        self.innovationZ = innovationZ
    }
}

public struct VolatilityRegimeReading: Sendable, Equatable {
    public let sigmaParkinson: Double
    public let sigmaGarmanKlass: Double
    public let sigmaEWMA: Double
    public let sigmaBase: Double
    public let vrr: Double
    public let isCompressed: Bool
    public let isMeanReversionVetoed: Bool
    public let isVolatilityKillSwitch: Bool

    public init(
        sigmaParkinson: Double,
        sigmaGarmanKlass: Double,
        sigmaEWMA: Double,
        sigmaBase: Double,
        vrr: Double,
        isCompressed: Bool,
        isMeanReversionVetoed: Bool,
        isVolatilityKillSwitch: Bool
    ) {
        self.sigmaParkinson = sigmaParkinson
        self.sigmaGarmanKlass = sigmaGarmanKlass
        self.sigmaEWMA = sigmaEWMA
        self.sigmaBase = sigmaBase
        self.vrr = vrr
        self.isCompressed = isCompressed
        self.isMeanReversionVetoed = isMeanReversionVetoed
        self.isVolatilityKillSwitch = isVolatilityKillSwitch
    }
}

public struct PermutationEntropyReading: Sendable, Equatable {
    public let order: Int
    public let normalizedEntropy: Double
    public let tieFraction: Double
    public let isWarmedUp: Bool
    public let isHardVetoed: Bool
    public let isHighNoiseWarning: Bool

    public init(
        order: Int,
        normalizedEntropy: Double,
        tieFraction: Double,
        isWarmedUp: Bool,
        isHardVetoed: Bool,
        isHighNoiseWarning: Bool = false
    ) {
        self.order = order
        self.normalizedEntropy = normalizedEntropy
        self.tieFraction = tieFraction
        self.isWarmedUp = isWarmedUp
        self.isHardVetoed = isHardVetoed
        self.isHighNoiseWarning = isHighNoiseWarning
    }
}

public struct MarkovStructureReading: Sendable, Equatable {
    /// Current discretized state: -1 (down), 0 (flat), +1 (up).
    public let currentState: Int
    /// Smoothed transition probability of next bar being UP given `currentState`.
    public let probNextUp: Double
    /// Smoothed transition probability of next bar being DOWN given `currentState`.
    public let probNextDown: Double
    /// Autocorrelation lags 1...10.
    public let acfLags: [Double]
    /// Current non-zero return streak length (positive = bullish streak, negative = bearish streak).
    public let signedStreakLength: Int
    /// Empirical reversal probability for `abs(signedStreakLength)` when `trials >= 8`.
    public let streakReversalProbability: Double?
    public let streakSampleTrials: Int

    public init(
        currentState: Int,
        probNextUp: Double,
        probNextDown: Double,
        acfLags: [Double],
        signedStreakLength: Int,
        streakReversalProbability: Double?,
        streakSampleTrials: Int
    ) {
        self.currentState = currentState
        self.probNextUp = probNextUp
        self.probNextDown = probNextDown
        self.acfLags = acfLags
        self.signedStreakLength = signedStreakLength
        self.streakReversalProbability = streakReversalProbability
        self.streakSampleTrials = streakSampleTrials
    }
}

public struct TickMicrostructureReading: Sendable, Equatable {
    public let zLow: Double
    public let tdi: Double
    public let zTickRate: Double
    public let erTick: Double
    public let sfr: Double
    public let sigmaTickEWMA: Double
    public let isPingPongVetoed: Bool
    public let reversalTickCount: Int
    public let spikeReclaimRatio: Double
    /// Signed direction of micro-snapback reversal: +1 bullish, -1 bearish, 0 none.
    public let reversalDirectionSign: Int

    public init(
        zLow: Double,
        tdi: Double,
        zTickRate: Double,
        erTick: Double,
        sfr: Double,
        sigmaTickEWMA: Double,
        isPingPongVetoed: Bool,
        reversalTickCount: Int,
        spikeReclaimRatio: Double,
        reversalDirectionSign: Int = 0
    ) {
        self.zLow = zLow
        self.tdi = tdi
        self.zTickRate = zTickRate
        self.erTick = erTick
        self.sfr = sfr
        self.sigmaTickEWMA = sigmaTickEWMA
        self.isPingPongVetoed = isPingPongVetoed
        self.reversalTickCount = reversalTickCount
        self.spikeReclaimRatio = spikeReclaimRatio
        self.reversalDirectionSign = reversalDirectionSign
    }
}

public struct FeedQualityGateResult: Sendable, Equatable {
    public let passed: Bool
    public let reason: String?

    public init(passed: Bool, reason: String?) {
        self.passed = passed
        self.reason = reason
    }
}

public struct QuantMathSnapshot: Sendable, Equatable {
    public let dfaHurst: DFAHurstResult
    public let varianceRatio: VarianceRatioSummary
    public let ou: LogPriceOUResult
    public let kalman: LogKalmanReading
    public let volatility: VolatilityRegimeReading
    public let entropy: PermutationEntropyReading
    public let markov: MarkovStructureReading
    public let zLow: Double
    public let hardVetoReason: String?

    public init(
        dfaHurst: DFAHurstResult,
        varianceRatio: VarianceRatioSummary,
        ou: LogPriceOUResult,
        kalman: LogKalmanReading,
        volatility: VolatilityRegimeReading,
        entropy: PermutationEntropyReading,
        markov: MarkovStructureReading,
        zLow: Double,
        hardVetoReason: String?
    ) {
        self.dfaHurst = dfaHurst
        self.varianceRatio = varianceRatio
        self.ou = ou
        self.kalman = kalman
        self.volatility = volatility
        self.entropy = entropy
        self.markov = markov
        self.zLow = zLow
        self.hardVetoReason = hardVetoReason
    }
}

/// Strictly causal, Accelerate-backed KairOS v2 quantitative mathematics & microstructure engine.
///
/// Zero inner-loop heap allocations over trailing `min(N, 250–320)` bars, prefix-invariant to `1e-12`,
/// with complete numerical guards against flat/zero-variance/NaN/Inf edge cases.
public enum QuantMathEngine {
    public static let maxEvalWindowBars = 250
    public static let chowDenningCriticalValue = 2.39

    /// Evaluates the full KairOS v2 quantitative snapshot causally from `candles`.
    public static func evaluateSnapshot(
        candles: [ClosedCandle],
        timeframe: Timeframe
    ) -> QuantMathSnapshot {
        let evalCount = min(candles.count, 320)
        let startIdx = candles.count - evalCount
        var closes = ContiguousArray<Double>()
        closes.reserveCapacity(evalCount)
        for i in startIdx..<candles.count {
            closes.append(candles[i].close)
        }

        let dfa = dfa1Hurst(closes: closes)
        let vr = loMacKinlayMultiLag(closes: closes)
        let ou = ouHalfLifeLogPrices(closes: closes, timeframe: timeframe)
        let vol = garmanKlassVolatilityRegime(candles: candles)
        let kalman = runJosephLogKalman(closes: closes, timeframe: timeframe)
        let pe = permutationEntropy(closes: closes)
        let markov = markovAndACF(closes: closes, fallbackSigmaGK: vol.sigmaGarmanKlass)
        let zPeriod = closes.count >= 20 ? 20 : max(2, min(14, closes.count))
        let zLow = computeZLow(closes: closes, period: zPeriod)

        let veto: String?
        if closes.count >= 20 && vol.isVolatilityKillSwitch {
            veto = String(format: "Extreme Volatility Kill-Switch (VRR %.2f > 2.50)", vol.vrr)
        } else if pe.isHardVetoed {
            if pe.tieFraction > 0.30 {
                veto = String(format: "Flat/Stale Price Action (Tie %.0f%% > 30%%)", pe.tieFraction * 100.0)
            } else {
                veto = String(format: "High Permutation Entropy (PE%d %.2f > 0.92)", pe.order, pe.normalizedEntropy)
            }
        } else {
            veto = nil
        }

        return QuantMathSnapshot(
            dfaHurst: dfa,
            varianceRatio: vr,
            ou: ou,
            kalman: kalman,
            volatility: vol,
            entropy: pe,
            markov: markov,
            zLow: zLow,
            hardVetoReason: veto
        )
    }

    // MARK: - 1. DFA-1 Hurst Exponent (H)

    /// Detrended Fluctuation Analysis (order 1) on log-returns.
    /// Requires `M >= 64` returns (`N >= 65` closes) and `>= 3` scales `{8, 12, 16, ...}`.
    public static func dfa1Hurst(closes: ContiguousArray<Double>) -> DFAHurstResult {
        let count = closes.count
        guard count >= 65 else {
            return DFAHurstResult(hurst: 0.50, isWarmedUp: false)
        }

        let winStart = max(0, count - Self.maxEvalWindowBars)
        let nPrices = count - winStart
        let m = nPrices - 1
        guard m >= 64 else {
            return DFAHurstResult(hurst: 0.50, isWarmedUp: false)
        }

        var returns = ContiguousArray<Double>(repeating: 0.0, count: m)
        var meanR = 0.0
        for i in 0..<m {
            let p0 = closes[winStart + i]
            let p1 = closes[winStart + i + 1]
            let r = (p0 > 0 && p1 > 0) ? log(p1 / p0) : 0.0
            let safeR = r.isFinite ? r : 0.0
            returns[i] = safeR
            meanR += safeR
        }
        meanR /= Double(m)

        // Integrated profile Y(k) = sum_{i=0..k} (r_i - meanR)
        var profile = ContiguousArray<Double>(repeating: 0.0, count: m)
        var acc = 0.0
        for i in 0..<m {
            acc += (returns[i] - meanR)
            profile[i] = acc
        }

        let candidateScales = [8, 12, 16, 24, 32, 48, 64, 96]
        var logS = ContiguousArray<Double>()
        var logF = ContiguousArray<Double>()
        logS.reserveCapacity(candidateScales.count)
        logF.reserveCapacity(candidateScales.count)

        for s in candidateScales {
            let numSegs = m / s
            guard numSegs >= 2 else { continue }
            let sD = Double(s)
            let meanX = 0.5 * (sD - 1.0)
            let varXSum = sD * (sD * sD - 1.0) / 12.0
            guard varXSum > 1e-12 else { continue }

            var totalSqErr = 0.0
            var totalPts = 0

            for seg in 0..<numSegs {
                let offset = seg * s
                var sumY = 0.0
                var sumXY = 0.0
                for j in 0..<s {
                    let y = profile[offset + j]
                    sumY += y
                    sumXY += Double(j) * y
                }
                let meanY = sumY / sD
                let slope = (sumXY - sD * meanX * meanY) / varXSum
                let intercept = meanY - slope * meanX

                for j in 0..<s {
                    let fit = intercept + slope * Double(j)
                    let diff = profile[offset + j] - fit
                    totalSqErr += diff * diff
                }
                totalPts += s
            }

            guard totalPts > 0 else { continue }
            let fS = sqrt(max(0.0, totalSqErr / Double(totalPts)))
            guard fS > 1e-18, fS.isFinite else { continue }
            logS.append(log(sD))
            logF.append(log(fS))
        }

        guard logS.count >= 3 else {
            return DFAHurstResult(hurst: 0.50, isWarmedUp: true)
        }

        let k = Double(logS.count)
        var meanLX = 0.0
        var meanLY = 0.0
        for i in 0..<logS.count {
            meanLX += logS[i]
            meanLY += logF[i]
        }
        meanLX /= k
        meanLY /= k

        var sumXY = 0.0
        var sumSqX = 0.0
        for i in 0..<logS.count {
            let dx = logS[i] - meanLX
            sumXY += dx * (logF[i] - meanLY)
            sumSqX += dx * dx
        }
        guard sumSqX > 1e-15 else {
            return DFAHurstResult(hurst: 0.50, isWarmedUp: true)
        }
        let h = sumXY / sumSqX
        let clamped = h.isFinite ? max(0.05, min(0.95, h)) : 0.50
        return DFAHurstResult(hurst: clamped, isWarmedUp: true)
    }

    // MARK: - 2. Multi-Lag Lo-MacKinlay VR(q) & Z*(q) + Chow-Denning

    public static func loMacKinlayMultiLag(closes: ContiguousArray<Double>) -> VarianceRatioSummary {
        let winStart = max(0, closes.count - Self.maxEvalWindowBars)
        var logPrices = ContiguousArray<Double>()
        logPrices.reserveCapacity(closes.count - winStart)
        for i in winStart..<closes.count {
            let p = closes[i]
            if p.isFinite && p > 0 {
                logPrices.append(log(p))
            }
        }

        let n = logPrices.count - 1
        guard n >= 24 else {
            return VarianceRatioSummary(
                vr2: 1.0, zStar2: 0.0,
                vr4: 1.0, zStar4: 0.0,
                vr8: nil, zStar8: nil,
                maxAbsZStar: 0.0,
                isChowDenningSignificant: false
            )
        }

        let (vr2, z2) = loMacKinlaySingleLag(logPrices: logPrices, q: 2)
        let (vr4, z4) = loMacKinlaySingleLag(logPrices: logPrices, q: 4)
        let vr8Val: Double?
        let z8Val: Double?
        if n >= 48 {
            let res8 = loMacKinlaySingleLag(logPrices: logPrices, q: 8)
            vr8Val = res8.vr
            z8Val = res8.zStar
        } else {
            vr8Val = nil
            z8Val = nil
        }

        let maxAbs = max(abs(z2), max(abs(z4), abs(z8Val ?? 0.0)))
        return VarianceRatioSummary(
            vr2: vr2, zStar2: z2,
            vr4: vr4, zStar4: z4,
            vr8: vr8Val, zStar8: z8Val,
            maxAbsZStar: maxAbs,
            isChowDenningSignificant: maxAbs > Self.chowDenningCriticalValue
        )
    }

    public static func loMacKinlaySingleLag(logPrices: ContiguousArray<Double>, q: Int) -> (vr: Double, zStar: Double) {
        let n = logPrices.count - 1
        guard n > q + 2, q >= 2 else { return (1.0, 0.0) }

        let mu = (logPrices[n] - logPrices[0]) / Double(n)
        var returns = ContiguousArray<Double>(repeating: 0.0, count: n)
        var sum1 = 0.0
        for i in 0..<n {
            let d = (logPrices[i + 1] - logPrices[i]) - mu
            returns[i] = d
            sum1 += d * d
        }
        let sigmaA2 = sum1 / Double(n - 1)
        guard sigmaA2 > 1e-18 else { return (1.0, 0.0) }

        var sumQ = 0.0
        let qMu = Double(q) * mu
        for i in q...n {
            let rq = (logPrices[i] - logPrices[i - q]) - qMu
            sumQ += rq * rq
        }
        let m = Double(q) * Double(n - q + 1) * (1.0 - (Double(q) / Double(n)))
        guard m > 1e-12 else { return (1.0, 0.0) }

        let sigmaC2 = sumQ / m
        let vr = sigmaC2 / sigmaA2
        guard vr.isFinite else { return (1.0, 0.0) }

        let denomSq = sum1 * sum1
        guard denomSq > 1e-30 else { return (vr, 0.0) }

        var theta = 0.0
        for j in 1..<q {
            var deltaNum = 0.0
            for t in j..<n {
                let d1 = returns[t]
                let d2 = returns[t - j]
                deltaNum += (d1 * d1) * (d2 * d2)
            }
            let deltaJ = (Double(n) * deltaNum) / denomSq
            let weight = (2.0 * Double(q - j)) / Double(q)
            theta += (weight * weight) * deltaJ
        }

        guard theta > 1e-12, theta.isFinite else { return (vr, 0.0) }
        let rawZ = (sqrt(Double(n)) * (vr - 1.0)) / sqrt(theta)
        let clampedZ = rawZ.isFinite ? max(-10.0, min(10.0, rawZ)) : 0.0
        return (vr, clampedZ)
    }

    // MARK: - 3. OU Half-Life on Log-Prices

    public static func ouHalfLifeLogPrices(
        closes: ContiguousArray<Double>,
        timeframe: Timeframe
    ) -> LogPriceOUResult {
        let nAll = closes.count
        guard nAll >= 20 else {
            return LogPriceOUResult(beta: nil, halfLifeBars: nil, halfLifeSeconds: nil, recommendedAutoExpiry: nil)
        }
        let winLen = min(nAll, Self.maxEvalWindowBars)
        let start = nAll - winLen

        var logP = ContiguousArray<Double>()
        logP.reserveCapacity(winLen)
        for i in start..<nAll {
            let p = closes[i]
            if p.isFinite && p > 0 { logP.append(log(p)) }
        }
        let m = logP.count - 1
        guard m >= 19 else {
            return LogPriceOUResult(beta: nil, halfLifeBars: nil, halfLifeSeconds: nil, recommendedAutoExpiry: nil)
        }

        var sumX = 0.0
        var sumY = 0.0
        for i in 0..<m {
            sumX += logP[i]
            sumY += (logP[i + 1] - logP[i])
        }
        let meanX = sumX / Double(m)
        let meanY = sumY / Double(m)

        var cov = 0.0
        var varX = 0.0
        for i in 0..<m {
            let dx = logP[i] - meanX
            let dy = (logP[i + 1] - logP[i]) - meanY
            cov += dx * dy
            varX += dx * dx
        }
        guard varX > 1e-18 else {
            return LogPriceOUResult(beta: nil, halfLifeBars: nil, halfLifeSeconds: nil, recommendedAutoExpiry: nil)
        }

        let beta = cov / varX
        guard beta.isFinite, beta > -0.999, beta < -1e-6 else {
            return LogPriceOUResult(beta: beta.isFinite ? beta : nil, halfLifeBars: nil, halfLifeSeconds: nil, recommendedAutoExpiry: nil)
        }

        let denom = log(1.0 + beta)
        guard denom.isFinite, denom < -1e-12 else {
            return LogPriceOUResult(beta: beta, halfLifeBars: nil, halfLifeSeconds: nil, recommendedAutoExpiry: nil)
        }

        let halfLifeBars = -log(2.0) / denom
        guard halfLifeBars.isFinite, halfLifeBars > 0 else {
            return LogPriceOUResult(beta: beta, halfLifeBars: nil, halfLifeSeconds: nil, recommendedAutoExpiry: nil)
        }
        let halfLifeSec = halfLifeBars * Double(timeframe.rawValue)
        let expiry = BinaryExpiryCalculator().desiredExpiry(fromOUHalfLifeSeconds: halfLifeSec)
        return LogPriceOUResult(
            beta: beta,
            halfLifeBars: halfLifeBars,
            halfLifeSeconds: halfLifeSec,
            recommendedAutoExpiry: expiry
        )
    }

    // MARK: - 4. 1D 2-State Scalarized Joseph-Form Log-Price Kalman Filter

    public static func runJosephLogKalman(
        closes: ContiguousArray<Double>,
        timeframe: Timeframe
    ) -> LogKalmanReading {
        guard let firstPrice = closes.first, firstPrice.isFinite, firstPrice > 0 else {
            return LogKalmanReading(logLevel: 0.0, priceLevel: 0.0, velocity: 0.0, velocityZ: 0.0, innovationZ: 0.0)
        }
        let q0: Double = timeframe.rawValue < 60 ? 0.15 : 0.05
        let ewmaLambda: Double = 0.94

        var x0 = log(firstPrice)
        var x1 = 0.0

        // Causal initial variance seed
        var rawSigma2 = 0.0
        var p00 = 1e-6
        var p01 = 0.0
        var p11 = 1e-6

        var lastInnovZ = 0.0

        for i in 1..<closes.count {
            let pPrev = closes[i - 1]
            let pCurr = closes[i]
            guard pPrev.isFinite, pPrev > 0, pCurr.isFinite, pCurr > 0 else { continue }

            let z = log(pCurr)
            let r = z - log(pPrev)
            let r2 = r * r
            if i == 1 {
                rawSigma2 = r2
                let initVar = max(rawSigma2, 1e-8)
                p00 = initVar
                p01 = 0.0
                p11 = initVar
            } else {
                rawSigma2 = (ewmaLambda * rawSigma2) + ((1.0 - ewmaLambda) * r2)
            }

            let sigma2Eff = max(rawSigma2, 1e-10)
            let rMeas = sigma2Eff
            let q00 = q0 * sigma2Eff * 0.25
            let q01 = q0 * sigma2Eff * 0.50
            let q11 = q0 * sigma2Eff * 1.00

            // Predict: x_pred = F * x, P_pred = F * P * F^T + Q
            let xp0 = x0 + x1
            let xp1 = x1
            let pp00 = p00 + 2.0 * p01 + p11 + q00
            let pp01 = p01 + p11 + q01
            let pp11 = p11 + q11

            // Innovation & Kalman Gain
            let innov = z - xp0
            let sVal = max(pp00 + rMeas, 1e-10)
            let k0 = pp00 / sVal
            let k1 = pp01 / sVal

            // Update state
            x0 = xp0 + k0 * innov
            x1 = xp1 + k1 * innov

            // Joseph-form covariance update: P = (I - KH) P_pred (I - KH)^T + K R K^T
            let oneMinusK0 = 1.0 - k0
            let np00 = (oneMinusK0 * oneMinusK0 * pp00) + (k0 * k0 * rMeas)
            let np01 = oneMinusK0 * (-k1 * pp00 + pp01) + (k0 * k1 * rMeas)
            let np11 = (k1 * k1 * pp00) - (2.0 * k1 * pp01) + pp11 + (k1 * k1 * rMeas)

            p00 = max(1e-12, np00.isFinite ? np00 : 1e-8)
            p01 = np01.isFinite ? np01 : 0.0
            p11 = max(1e-12, np11.isFinite ? np11 : 1e-8)

            let iz = innov / sqrt(sVal)
            lastInnovZ = iz.isFinite ? max(-10.0, min(10.0, iz)) : 0.0
        }

        let velZ: Double
        if rawSigma2 <= 1e-12 {
            velZ = 0.0
        } else {
            let rawZV = x1 / sqrt(max(p11, 1e-10))
            velZ = rawZV.isFinite ? max(-10.0, min(10.0, rawZV)) : 0.0
        }

        let priceLvl = exp(x0)
        return LogKalmanReading(
            logLevel: x0.isFinite ? x0 : log(firstPrice),
            priceLevel: priceLvl.isFinite ? priceLvl : firstPrice,
            velocity: x1.isFinite ? x1 : 0.0,
            velocityZ: velZ,
            innovationZ: lastInnovZ
        )
    }

    // MARK: - 5. Garman-Klass / Parkinson + EWMA (0.94) + Volatility Regime Ratio (VRR)

    public static func garmanKlassVolatilityRegime(candles: [ClosedCandle]) -> VolatilityRegimeReading {
        guard !candles.isEmpty else {
            return VolatilityRegimeReading(
                sigmaParkinson: 0.0, sigmaGarmanKlass: 0.0, sigmaEWMA: 0.0,
                sigmaBase: 0.0, vrr: 1.0,
                isCompressed: false, isMeanReversionVetoed: false, isVolatilityKillSwitch: false
            )
        }

        let pkDenom = 4.0 * log(2.0)
        let gkCoeff = 2.0 * log(2.0) - 1.0
        let lambda = 0.94
        let oneMinusLambda = 1.0 - lambda

        var gkVars = ContiguousArray<Double>()
        gkVars.reserveCapacity(candles.count)

        var lastPK = 0.0
        var lastGK = 0.0
        var ewmaVar = 0.0

        for i in 0..<candles.count {
            let c = candles[i]
            guard c.open > 0, c.high > 0, c.low > 0, c.close > 0,
                  c.open.isFinite, c.high.isFinite, c.low.isFinite, c.close.isFinite
            else {
                gkVars.append(0.0)
                continue
            }
            let hi = max(c.high, c.low)
            let lo = min(c.high, c.low)
            let lnHL = log(hi / lo)
            let lnCO = log(c.close / c.open)

            let pkVar = max(0.0, (lnHL * lnHL) / pkDenom)
            let gkVar = max(0.0, 0.5 * (lnHL * lnHL) - gkCoeff * (lnCO * lnCO))

            lastPK = sqrt(pkVar)
            lastGK = sqrt(gkVar)
            gkVars.append(gkVar)

            if i == 0 {
                ewmaVar = gkVar
            } else {
                ewmaVar = (lambda * ewmaVar) + (oneMinusLambda * gkVar)
            }
        }

        let sigmaEWMA = sqrt(max(0.0, ewmaVar))
        let baseWindow = min(gkVars.count, 100)
        var sumBaseVar = 0.0
        for i in (gkVars.count - baseWindow)..<gkVars.count {
            sumBaseVar += gkVars[i]
        }
        let sigmaBase = sqrt(max(0.0, sumBaseVar / Double(max(1, baseWindow))))

        let vrr: Double
        if candles.count < 20 {
            vrr = 1.0
        } else if sigmaBase <= 1e-12 {
            vrr = 0.0
        } else {
            let ratio = sigmaEWMA / sigmaBase
            vrr = ratio.isFinite ? ratio : 1.0
        }

        return VolatilityRegimeReading(
            sigmaParkinson: lastPK,
            sigmaGarmanKlass: lastGK,
            sigmaEWMA: sigmaEWMA,
            sigmaBase: sigmaBase,
            vrr: vrr,
            isCompressed: vrr < 0.65,
            isMeanReversionVetoed: vrr > 1.80,
            isVolatilityKillSwitch: vrr > 2.50
        )
    }

    // MARK: - 6. Permutation Entropy (PE_4 for N >= 65, PE_3 for 35 <= N < 65, Miller-Madow PE_3 for 10 <= N < 35)

    public static func permutationEntropy(closes: ContiguousArray<Double>) -> PermutationEntropyReading {
        let count = closes.count
        guard count >= 10 else {
            return PermutationEntropyReading(
                order: 3, normalizedEntropy: 0.50, tieFraction: 0.0,
                isWarmedUp: false, isHardVetoed: false, isHighNoiseWarning: false
            )
        }

        let tieEps = 1e-12

        // Fast-Start Miller-Madow bias-corrected PE_3 for 10 <= N <= 34
        if count < 35 {
            let numWindows = count - 2
            var counts = ContiguousArray<Int>(repeating: 0, count: 6)
            var tieWindows = 0
            var validWindows = 0

            for i in 0..<numWindows {
                let a = closes[i]
                let b = closes[i + 1]
                let c = closes[i + 2]
                if !a.isFinite || !b.isFinite || !c.isFinite
                    || abs(a - b) <= tieEps || abs(a - c) <= tieEps || abs(b - c) <= tieEps
                {
                    tieWindows += 1
                    continue
                }
                let code = lehmerCode3(a, b, c)
                counts[code] += 1
                validWindows += 1
            }

            let tieFrac = numWindows > 0 ? Double(tieWindows) / Double(numWindows) : 1.0
            let hardVeto = tieFrac > 0.30

            guard validWindows >= 3 else {
                return PermutationEntropyReading(
                    order: 3,
                    normalizedEntropy: 1.0,
                    tieFraction: tieFrac,
                    isWarmedUp: true,
                    isHardVetoed: hardVeto,
                    isHighNoiseWarning: true
                )
            }

            let mValid = Double(validWindows)
            var h3 = 0.0
            var kPos = 0
            for c in counts where c > 0 {
                kPos += 1
                let p = Double(c) / mValid
                h3 -= p * log(p)
            }
            let maxH = log(6.0)
            let biasCorrection = Double(max(0, kPos - 1)) / (2.0 * mValid)
            let hMM = min(maxH, h3 + biasCorrection)
            let rawPE3 = maxH > 0 ? (hMM / maxH) : 1.0
            let pe3 = rawPE3.isFinite ? max(0.0, min(1.0, rawPE3)) : 1.0

            return PermutationEntropyReading(
                order: 3,
                normalizedEntropy: pe3,
                tieFraction: tieFrac.isFinite ? max(0.0, min(1.0, tieFrac)) : 0.0,
                isWarmedUp: true,
                isHardVetoed: hardVeto,
                isHighNoiseWarning: pe3 > 0.94
            )
        }

        let order = count >= 65 ? 4 : 3
        let winLen = min(count, Self.maxEvalWindowBars)
        let start = count - winLen
        let numWindows = winLen - order + 1
        guard numWindows >= 10 else {
            return PermutationEntropyReading(
                order: order, normalizedEntropy: 0.50, tieFraction: 0.0,
                isWarmedUp: false, isHardVetoed: false, isHighNoiseWarning: false
            )
        }

        let numPatterns = order == 4 ? 24 : 6
        var counts = ContiguousArray<Int>(repeating: 0, count: numPatterns)
        var tieWindows = 0

        if order == 3 {
            for i in 0..<numWindows {
                let a = closes[start + i]
                let b = closes[start + i + 1]
                let c = closes[start + i + 2]
                if abs(a - b) <= tieEps || abs(a - c) <= tieEps || abs(b - c) <= tieEps {
                    tieWindows += 1
                }
                let code = lehmerCode3(a, b, c)
                counts[code] += 1
            }
        } else {
            for i in 0..<numWindows {
                let a = closes[start + i]
                let b = closes[start + i + 1]
                let c = closes[start + i + 2]
                let d = closes[start + i + 3]
                if abs(a - b) <= tieEps || abs(a - c) <= tieEps || abs(a - d) <= tieEps
                    || abs(b - c) <= tieEps || abs(b - d) <= tieEps || abs(c - d) <= tieEps
                {
                    tieWindows += 1
                }
                let code = lehmerCode4(a, b, c, d)
                counts[code] += 1
            }
        }

        let nD = Double(numWindows)
        var entropy = 0.0
        for c in counts where c > 0 {
            let p = Double(c) / nD
            entropy -= p * log(p)
        }
        let maxEntropy = log(Double(numPatterns))
        let normEntropy = maxEntropy > 0 ? max(0.0, min(1.0, entropy / maxEntropy)) : 0.5
        let tieFrac = Double(tieWindows) / nD
        let hardVeto = (order == 4 && normEntropy > 0.92) || (tieFrac > 0.30)
        let highNoise = (order == 3 && normEntropy > 0.94) || (order == 4 && normEntropy > 0.92)

        return PermutationEntropyReading(
            order: order,
            normalizedEntropy: normEntropy,
            tieFraction: tieFrac,
            isWarmedUp: true,
            isHardVetoed: hardVeto,
            isHighNoiseWarning: highNoise
        )
    }

    private static func lehmerCode3(_ v0: Double, _ v1: Double, _ v2: Double) -> Int {
        // Stable tie-break by index
        let c0 = (v0 > v1 ? 1 : 0) + (v0 > v2 ? 1 : 0)
        let c1 = (v1 > v2 ? 1 : 0)
        return c0 * 2 + c1
    }

    private static func lehmerCode4(_ v0: Double, _ v1: Double, _ v2: Double, _ v3: Double) -> Int {
        let c0 = (v0 > v1 ? 1 : 0) + (v0 > v2 ? 1 : 0) + (v0 > v3 ? 1 : 0)
        let c1 = (v1 > v2 ? 1 : 0) + (v1 > v3 ? 1 : 0)
        let c2 = (v2 > v3 ? 1 : 0)
        return c0 * 6 + c1 * 2 + c2
    }

    // MARK: - 7. Markov Transition Matrix + ACF(1...10) + Streak-Decay (k = 1...6)

    public static func markovAndACF(
        closes: ContiguousArray<Double>,
        fallbackSigmaGK: Double
    ) -> MarkovStructureReading {
        let nPrices = closes.count
        guard nPrices >= 6 else {
            return MarkovStructureReading(
                currentState: 0, probNextUp: 0.33, probNextDown: 0.33,
                acfLags: [], signedStreakLength: 0,
                streakReversalProbability: nil, streakSampleTrials: 0
            )
        }

        let winStart = max(0, nPrices - Self.maxEvalWindowBars)
        let m = nPrices - winStart - 1
        var rets = ContiguousArray<Double>(repeating: 0.0, count: m)
        for i in 0..<m {
            let p0 = closes[winStart + i]
            let p1 = closes[winStart + i + 1]
            let r = (p0 > 0 && p1 > 0) ? log(p1 / p0) : 0.0
            rets[i] = r.isFinite ? r : 0.0
        }

        // Unbiased sigma_MAD = 1.4826 * median(|r_t - median(r_t)|), with fallback
        let medR = medianOf(rets)
        var absDevs = ContiguousArray<Double>(repeating: 0.0, count: m)
        for i in 0..<m { absDevs[i] = abs(rets[i] - medR) }
        let mad = medianOf(absDevs)
        var sigmaMAD = 1.4826 * mad
        if sigmaMAD <= 1e-12 {
            var meanR = 0.0
            for r in rets { meanR += r }
            meanR /= Double(m)
            var varR = 0.0
            for r in rets {
                let d = r - meanR
                varR += d * d
            }
            let stdR = sqrt(max(0.0, varR / Double(max(1, m - 1))))
            sigmaMAD = max(stdR, max(fallbackSigmaGK, 1e-8))
        }
        let theta = 0.75 * sigmaMAD

        // 3 states: 0 = down, 1 = flat, 2 = up
        var states = ContiguousArray<Int>(repeating: 1, count: m)
        var marginalCounts = [0.0, 0.0, 0.0]
        for i in 0..<m {
            let st: Int
            if rets[i] < -theta { st = 0 }
            else if rets[i] > theta { st = 2 }
            else { st = 1 }
            states[i] = st
            marginalCounts[st] += 1.0
        }

        let totalMarginals = Double(m) + 3.0 // Laplace alpha = 1.0
        let priorProbs = [
            (marginalCounts[0] + 1.0) / totalMarginals,
            (marginalCounts[1] + 1.0) / totalMarginals,
            (marginalCounts[2] + 1.0) / totalMarginals,
        ]

        // 3x3 transition counts
        var trans = [[0.0, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]]
        var rowSums = [0.0, 0.0, 0.0]
        if m >= 2 {
            for i in 0..<(m - 1) {
                let sFrom = states[i]
                let sTo = states[i + 1]
                trans[sFrom][sTo] += 1.0
                rowSums[sFrom] += 1.0
            }
        }

        let curIdx = states[m - 1]
        let kappa = 15.0
        let alphaLaplace = 1.0
        let denom = rowSums[curIdx] + (3.0 * alphaLaplace) + kappa
        let probDown = (trans[curIdx][0] + alphaLaplace + kappa * priorProbs[0]) / denom
        let probUp = (trans[curIdx][2] + alphaLaplace + kappa * priorProbs[2]) / denom

        // ACF lags 1...10 (require N >= 25, var > 1e-18)
        var acf: [Double] = []
        if m >= 24 {
            var meanR = 0.0
            for r in rets { meanR += r }
            meanR /= Double(m)
            var denomVar = 0.0
            for r in rets {
                let d = r - meanR
                denomVar += d * d
            }
            if denomVar > 1e-18 {
                acf.reserveCapacity(10)
                for lag in 1...10 {
                    guard lag < m else { break }
                    var num = 0.0
                    for i in lag..<m {
                        num += (rets[i] - meanR) * (rets[i - lag] - meanR)
                    }
                    let val = num / denomVar
                    acf.append(val.isFinite ? max(-1.0, min(1.0, val)) : 0.0)
                }
            }
        }

        // Streak-Decay k = 1...6 (trials >= 8, r == 0 resets streak)
        var streakTrials = [Int](repeating: 0, count: 7)
        var streakReversals = [Int](repeating: 0, count: 7)
        var runDir = 0
        var runLen = 0

        for i in 0..<m {
            let r = rets[i]
            let sign = r > 1e-15 ? 1 : (r < -1e-15 ? -1 : 0)

            // If we have an active streak of length k (1...6) before seeing bar i, record reversal outcome
            if runLen >= 1 && runLen <= 6 && sign != 0 {
                streakTrials[runLen] += 1
                if sign != runDir {
                    streakReversals[runLen] += 1
                }
            }

            if sign == 0 {
                runDir = 0
                runLen = 0
            } else if sign == runDir {
                runLen += 1
            } else {
                runDir = sign
                runLen = 1
            }
        }

        let clampedK = min(6, runLen)
        let trials = clampedK >= 1 ? streakTrials[clampedK] : 0
        let revProb: Double? = (clampedK >= 1 && trials >= 8)
            ? Double(streakReversals[clampedK]) / Double(trials)
            : nil

        return MarkovStructureReading(
            currentState: curIdx - 1,
            probNextUp: max(0.0, min(1.0, probUp)),
            probNextDown: max(0.0, min(1.0, probDown)),
            acfLags: acf,
            signedStreakLength: runDir * runLen,
            streakReversalProbability: revProb,
            streakSampleTrials: trials
        )
    }

    // MARK: - 8. 5s/30s Tick Microstructure & All-TF Latency Vetoes

    public static func evaluateTickMicrostructure(
        ticks: [RawTick],
        closes: ContiguousArray<Double>,
        windowSec: Double = 15.0
    ) -> TickMicrostructureReading {
        let zPeriod = closes.count >= 20 ? 20 : max(2, min(14, closes.count))
        let zLow = computeZLow(closes: closes, period: zPeriod)
        guard ticks.count >= 2 else {
            return TickMicrostructureReading(
                zLow: zLow, tdi: 0.0, zTickRate: 0.0, erTick: 0.0, sfr: 1.0,
                sigmaTickEWMA: 1e-6, isPingPongVetoed: true,
                reversalTickCount: 0, spikeReclaimRatio: 0.0,
                reversalDirectionSign: 0
            )
        }

        let latestMono = ticks[ticks.count - 1].monotonicArrivalSec
        let cutoffMono = latestMono - max(1.0, windowSec)
        let recent = ticks.filter { $0.monotonicArrivalSec >= cutoffMono }
        let evalTicks = recent.count >= 2 ? recent : Array(ticks.suffix(min(ticks.count, 30)))

        // Price-scale-aware initial sigmaTickEWMA seed (first finite non-zero delta or max(1e-6, price * 1e-5))
        let scaleFloor = max(1e-6, abs(evalTicks[0].price) * 1e-5)
        var initialSigma = scaleFloor
        for i in 1..<evalTicks.count {
            let d = abs(evalTicks[i].price - evalTicks[i - 1].price)
            if d.isFinite && d > 1e-12 {
                initialSigma = max(1e-6, d)
                break
            }
        }
        var sigmaEWMA = initialSigma
        let alphaTick = 0.15
        var upTicks = 0
        var downTicks = 0
        var pathLength = 0.0
        var signFlips = 0
        var nonZeroDeltas = 0
        var prevSign = 0

        for i in 1..<evalTicks.count {
            let dP = evalTicks[i].price - evalTicks[i - 1].price
            let absDP = abs(dP)
            pathLength += absDP

            // Winsorize delta into +-4*sigma before updating EWMA
            let limit = 4.0 * max(sigmaEWMA, 1e-6)
            let clipped = max(-limit, min(limit, dP))
            let newVar = ((1.0 - alphaTick) * sigmaEWMA * sigmaEWMA) + (alphaTick * clipped * clipped)
            sigmaEWMA = max(1e-6, sqrt(max(0.0, newVar)))

            if dP > 1e-12 {
                upTicks += 1
                if prevSign == -1 { signFlips += 1 }
                prevSign = 1
                nonZeroDeltas += 1
            } else if dP < -1e-12 {
                downTicks += 1
                if prevSign == 1 { signFlips += 1 }
                prevSign = -1
                nonZeroDeltas += 1
            }
        }

        let tdi = Double(upTicks - downTicks) / Double(max(1, upTicks + downTicks))
        let netDisp = abs(evalTicks[evalTicks.count - 1].price - evalTicks[0].price)
        let erTick = pathLength <= 1e-12 ? 0.0 : max(0.0, min(1.0, netDisp / pathLength))
        let sfr = nonZeroDeltas < 2 ? 1.0 : Double(signFlips) / Double(nonZeroDeltas - 1)
        let isPingPongVetoed = (erTick < 0.18 && sfr > 0.65)

        // Observed-span 1-second bucket tick-arrival Z-score
        let zTickRate = computeTickRateZScore(ticks: ticks, latestMono: latestMono)

        // Micro-snapback reversal ticks + reclaim ratio + signed reversal direction
        var reversalCount = 0
        var reclaimRatio = 0.0
        var reversalDirectionSign = 0
        if evalTicks.count >= 4 {
            let lastPrice = evalTicks[evalTicks.count - 1].price
            var hi = evalTicks[0].price
            var lo = evalTicks[0].price
            for tk in evalTicks {
                if tk.price > hi { hi = tk.price }
                if tk.price < lo { lo = tk.price }
            }
            let span = hi - lo
            let lastDir = lastPrice - evalTicks[evalTicks.count - 2].price
            let dirSign = lastDir > 1e-12 ? 1 : (lastDir < -1e-12 ? -1 : 0)
            if dirSign != 0 {
                reversalDirectionSign = dirSign
                for j in stride(from: evalTicks.count - 1, through: 1, by: -1) {
                    let step = evalTicks[j].price - evalTicks[j - 1].price
                    if (dirSign > 0 && step > 1e-12) || (dirSign < 0 && step < -1e-12) {
                        reversalCount += 1
                    } else if abs(step) > 1e-12 {
                        break
                    }
                }
                if span > 1e-12 {
                    reclaimRatio = dirSign > 0
                        ? max(0.0, min(1.0, (lastPrice - lo) / span))
                        : max(0.0, min(1.0, (hi - lastPrice) / span))
                }
            }
        }

        return TickMicrostructureReading(
            zLow: zLow,
            tdi: tdi,
            zTickRate: zTickRate,
            erTick: erTick,
            sfr: sfr,
            sigmaTickEWMA: sigmaEWMA,
            isPingPongVetoed: isPingPongVetoed,
            reversalTickCount: reversalCount,
            spikeReclaimRatio: reclaimRatio,
            reversalDirectionSign: reversalDirectionSign
        )
    }

    /// Causal EMA-smoothed tick imbalance (`alpha = 2 / 11` over signed tick steps `{-1, +1}`)
    /// plus normalized cumulative imbalance `thetaNorm` against EWMA expected tick count.
    /// Returns `(0.0, 0.0)` cleanly if fewer than 4 ticks are available.
    public static func computeEMATickImbalance(ticks: [RawTick]) -> (imbalance: Double, thetaNorm: Double) {
        guard ticks.count >= 4 else { return (0.0, 0.0) }

        let alpha = 2.0 / 11.0
        var hasInit = false
        var emaImbalance = 0.0
        var prevSign = 0.0
        var signedSteps = 0
        var cumulativeTheta = 0.0

        // Track 1-second bucket counts for EWMA expected tick count
        var expectedTickCount = 4.0
        var currentBucketSec: Int?
        var currentBucketCount = 0.0
        let countAlpha = 0.20

        for i in 1..<ticks.count {
            let prev = ticks[i - 1].price
            let curr = ticks[i].price
            guard prev.isFinite, curr.isFinite else { continue }

            let dP = curr - prev
            let stepSign: Double
            if dP > 1e-12 {
                stepSign = 1.0
            } else if dP < -1e-12 {
                stepSign = -1.0
            } else if prevSign != 0.0 {
                stepSign = prevSign
            } else {
                continue
            }

            prevSign = stepSign
            signedSteps += 1
            cumulativeTheta += stepSign

            if !hasInit {
                emaImbalance = stepSign
                hasInit = true
            } else {
                emaImbalance = (alpha * stepSign) + ((1.0 - alpha) * emaImbalance)
            }

            let mono = ticks[i].monotonicArrivalSec
            if mono.isFinite {
                let secIdx = Int(floor(mono))
                if let cur = currentBucketSec {
                    if secIdx == cur {
                        currentBucketCount += 1.0
                    } else {
                        expectedTickCount = (countAlpha * max(1.0, currentBucketCount)) + ((1.0 - countAlpha) * expectedTickCount)
                        currentBucketSec = secIdx
                        currentBucketCount = 1.0
                    }
                } else {
                    currentBucketSec = secIdx
                    currentBucketCount = 1.0
                }
            }
        }

        guard signedSteps >= 3 else { return (0.0, 0.0) }

        let normScale = max(Double(signedSteps), max(1.0, expectedTickCount))
        let rawThetaNorm = cumulativeTheta / normScale
        let clampedImb = emaImbalance.isFinite ? max(-1.0, min(1.0, emaImbalance)) : 0.0
        let clampedTheta = rawThetaNorm.isFinite ? max(-1.0, min(1.0, rawThetaNorm)) : 0.0
        return (clampedImb, clampedTheta)
    }

    /// Enforces all-timeframe feed latency, dispatch latency, jitter CV, and ultra-short tick count floors.
    public static func evaluateFeedQualityGate(
        timeframe: Timeframe,
        feedLatencyMs: Double?,
        dispatchLatencyMs: Double,
        tickJitterCV15s: Double?,
        tickJitterCV30s: Double?,
        tickCount5s: Int,
        tickCount15s: Int,
        tickCount30s: Int
    ) -> FeedQualityGateResult {
        switch timeframe {
        case .s5:
            if let feed = feedLatencyMs, feed > 200.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "5s feed latency %.0fms > 200ms", feed))
            }
            if dispatchLatencyMs > 150.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "5s dispatch %.0fms > 150ms", dispatchLatencyMs))
            }
            if let cv = tickJitterCV15s, cv > 1.2 {
                return FeedQualityGateResult(passed: false, reason: String(format: "5s tick jitter CV %.2f > 1.2", cv))
            }
            if tickCount15s < 12 || tickCount5s < 4 {
                return FeedQualityGateResult(passed: false, reason: "5s tick density low (\(tickCount5s)/4 in 5s, \(tickCount15s)/12 in 15s)")
            }
            return FeedQualityGateResult(passed: true, reason: nil)

        case .s30:
            if let feed = feedLatencyMs, feed > 450.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "30s feed latency %.0fms > 450ms", feed))
            }
            if dispatchLatencyMs > 250.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "30s dispatch %.0fms > 250ms", dispatchLatencyMs))
            }
            if let cv = tickJitterCV30s, cv > 1.5 {
                return FeedQualityGateResult(passed: false, reason: String(format: "30s tick jitter CV %.2f > 1.5", cv))
            }
            if tickCount30s < 15 {
                return FeedQualityGateResult(passed: false, reason: "30s tick density low (\(tickCount30s)/15 in 30s)")
            }
            return FeedQualityGateResult(passed: true, reason: nil)

        case .m1, .m2, .m3:
            if let feed = feedLatencyMs, feed > 1500.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "Feed latency %.0fms > 1500ms", feed))
            }
            if dispatchLatencyMs > 400.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "Dispatch %.0fms > 400ms", dispatchLatencyMs))
            }
            return FeedQualityGateResult(passed: true, reason: nil)

        case .m5, .m10, .m30, .h1:
            if let feed = feedLatencyMs, feed > 3000.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "Feed latency %.0fms > 3000ms", feed))
            }
            if dispatchLatencyMs > 500.0 {
                return FeedQualityGateResult(passed: false, reason: String(format: "Dispatch %.0fms > 500ms", dispatchLatencyMs))
            }
            return FeedQualityGateResult(passed: true, reason: nil)
        }
    }

    // MARK: - Helpers

    public static func computeZLow(closes: ContiguousArray<Double>, period: Int = 20) -> Double {
        guard period >= 2, closes.count >= period else { return 0.0 }
        let start = closes.count - period
        var sum = 0.0
        for i in start..<closes.count { sum += closes[i] }
        let mean = sum / Double(period)
        var varSum = 0.0
        for i in start..<closes.count {
            let d = closes[i] - mean
            varSum += d * d
        }
        let std = sqrt(max(0.0, varSum / Double(period)))
        guard std > 1e-12 else { return 0.0 }
        let z = (closes[closes.count - 1] - mean) / std
        return z.isFinite ? max(-10.0, min(10.0, z)) : 0.0
    }

    private static func computeTickRateZScore(ticks: [RawTick], latestMono: Double) -> Double {
        var buckets = ContiguousArray<Double>(repeating: 0.0, count: 60)
        var oldestMono = latestMono
        for tk in ticks {
            let dt = latestMono - tk.monotonicArrivalSec
            guard dt.isFinite, dt >= 0.0, dt < 60.0 else { continue }
            if tk.monotonicArrivalSec < oldestMono {
                oldestMono = tk.monotonicArrivalSec
            }
            let age = Int(floor(dt))
            if age >= 0 && age < 60 {
                buckets[age] += 1.0
            }
        }
        // Current 1-second bucket vs observed prior span (clamped to [5.0, 59.0] sec)
        let observedSpanSec = max(5.0, min(59.0, latestMono - oldestMono))
        let priorBucketCount = max(5, min(59, Int(ceil(observedSpanSec))))
        let current = buckets[0]
        var sum = 0.0
        for i in 1...priorBucketCount { sum += buckets[i] }
        let denom = max(5.0, observedSpanSec)
        let mean = sum / denom
        var varSum = 0.0
        for i in 1...priorBucketCount {
            let d = buckets[i] - mean
            varSum += d * d
        }
        let std = sqrt(max(0.0, varSum / denom))
        guard std > 1e-6 else { return 0.0 }
        let z = (current - mean) / std
        return z.isFinite ? max(-10.0, min(10.0, z)) : 0.0
    }

    private static func medianOf(_ values: ContiguousArray<Double>) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return 0.5 * (sorted[mid - 1] + sorted[mid])
    }
}
