import Foundation

/// Layer 0 Unbiased Regime Classifier, Causal 2-State Kalman Filter, and 50-Bar
/// Ornstein-Uhlenbeck AR(1) Half-Life Expiry Matcher (v1.3).
///
/// Strictly causal and prefix-invariant: evaluating on `candles[0...t]` produces
/// bit-identical output to evaluating index `t` inside `candles[0...T]`.
public enum RegimeClassifier {
    public static let minimumBarsForFullConfidence = 200
    public static let ouRegressionWindow = 50
    public static let maxAllowedOUHalfLifeBars = 6.0

    public struct KalmanOutput: Sendable, Equatable {
        public let level: Double
        public let velocity: Double
        public let innovationZ: Double
    }

    public struct OUResult: Sendable, Equatable {
        public let gamma: Double?
        public let halfLifeBars: Double?
    }

    public static func classify(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        marketKind: MarketKind,
        fastStartMinBars: Int = 35
    ) -> RegimeSnapshot {
        let minBars = max(10, min(35, fastStartMinBars))
        let ewma = VectorIndicators.ewmaVolatilityAndPinRisk(candles: candles, timeframe: timeframe)
        let lastTime = candles.last?.openTime ?? Date().timeIntervalSince1970
        let session = classifySession(utcEpoch: lastTime)

        // Tier 0 Cold: below active warmup threshold (preserves legacy < 25 pin-risk block when default 35)
        if candles.count < minBars {
            let lastPrice = candles.last?.close ?? 0.0
            let coldPinBlocked = (minBars == 35 && candles.count < 25)
                ? true
                : (ewma.isDojiClusterBlocked || ewma.sigmaEWMA <= 1e-12)
            return RegimeSnapshot(
                regime: .chopOrRandomWalk,
                hurstH2: 0.50,
                varianceRatio4: 1.0,
                zStar4: 0.0,
                chop14: 65.0,
                ewmaVolatility: ewma.sigmaEWMA,
                ewmaVolPercentile120: ewma.percentile120,
                isPinRiskBlocked: coldPinBlocked,
                kalmanLevel: lastPrice,
                kalmanVelocity: 0.0,
                kalmanInnovationZ: 0.0,
                ouGamma: nil,
                ouHalfLifeBars: nil,
                session: session,
                regimeWeight: 0.50,
                warmupTier: .cold
            )
        }

        // Tier 1 Fast-Start (fastStartMinBars...34 when fastStartMinBars < 35)
        if candles.count < 35 {
            let evalWindow = Array(candles.suffix(min(candles.count, 34)))
            let closes = evalWindow.map(\.close)
            let contiguousCloses = ContiguousArray(closes)

            let atrPeriod = min(10, max(2, evalWindow.count - 1))
            let atrSeries = VectorIndicators.wilderATR(candles: evalWindow, period: atrPeriod)
            let latestATR = atrSeries.last ?? 0.0
            let isDeadFeed = !latestATR.isFinite || latestATR <= 1e-12
            let isFastPinBlocked = ewma.isDojiClusterBlocked || isDeadFeed

            let chopPeriod = min(10, max(2, evalWindow.count - 1))
            let chopFast = dreissChoppiness14(candles: evalWindow, period: chopPeriod)
            let logKalman = QuantMathEngine.runJosephLogKalman(closes: contiguousCloses, timeframe: timeframe)
            let kalmanSeries = runCausalKalman2State(closes: closes)
            let latestKalman = kalmanSeries.last ?? KalmanOutput(level: closes.last ?? 0.0, velocity: 0.0, innovationZ: 0.0)

            let ema5 = VectorIndicators.ema(values: closes, period: 5).last ?? (closes.last ?? 0.0)
            let ema9 = VectorIndicators.ema(values: closes, period: 9).last ?? (closes.last ?? 0.0)
            let ema14 = VectorIndicators.ema(values: closes, period: 14).last ?? (closes.last ?? 0.0)
            let bullStack = ema5 > ema9 && ema9 > ema14
            let bearStack = ema5 < ema9 && ema9 < ema14
            let zLowFast = QuantMathEngine.computeZLow(closes: contiguousCloses, period: min(14, contiguousCloses.count))

            let fastRegime: MarketRegime
            if isFastPinBlocked || chopFast > 61.8 {
                fastRegime = .chopOrRandomWalk
            } else if ((bullStack && logKalman.velocityZ >= 0.70) || (bearStack && logKalman.velocityZ <= -0.70)) && chopFast < 52.0 {
                fastRegime = .trending
            } else if chopFast <= 61.8 && (abs(zLowFast) >= 1.45 || abs(logKalman.innovationZ) >= 1.25 || (!bullStack && !bearStack && chopFast >= 42.0)) {
                fastRegime = .meanReverting
            } else if abs(logKalman.velocityZ) >= 1.15 && chopFast < 55.0 {
                fastRegime = .trending
            } else {
                fastRegime = .chopOrRandomWalk
            }

            return RegimeSnapshot(
                regime: fastRegime,
                hurstH2: 0.50,
                varianceRatio4: 1.0,
                zStar4: 0.0,
                chop14: chopFast,
                ewmaVolatility: ewma.sigmaEWMA,
                ewmaVolPercentile120: ewma.percentile120,
                isPinRiskBlocked: isFastPinBlocked,
                kalmanLevel: latestKalman.level,
                kalmanVelocity: latestKalman.velocity,
                kalmanInnovationZ: logKalman.innovationZ,
                ouGamma: nil,
                ouHalfLifeBars: nil,
                session: session,
                regimeWeight: 0.60,
                warmupTier: .fastStart
            )
        }

        let evalWindow = Array(candles.suffix(Self.minimumBarsForFullConfidence))
        let closes = evalWindow.map(\.close)
        let contiguousCloses = ContiguousArray(closes)

        let dfa = QuantMathEngine.dfa1Hurst(closes: contiguousCloses)
        let vrSummary = QuantMathEngine.loMacKinlayMultiLag(closes: contiguousCloses)
        let hurst = dfa.isWarmedUp ? dfa.hurst : variogramHurstH2(closes: closes)
        let vr4 = vrSummary.vr4
        let zStar4 = vrSummary.zStar4
        let chop14 = dreissChoppiness14(candles: evalWindow)
        let volRegime = QuantMathEngine.garmanKlassVolatilityRegime(candles: evalWindow)

        // Causal 2-State Kalman Filter across full prefix so state at t is strictly prefix-invariant
        let allCloses = candles.map(\.close)
        let kalmanSeries = runCausalKalman2State(closes: allCloses)
        let latestKalman = kalmanSeries.last ?? KalmanOutput(level: allCloses.last ?? 0.0, velocity: 0.0, innovationZ: 0.0)

        // 50-bar Ornstein-Uhlenbeck AR(1) OLS regression on deviations y_t = close_t - kalmanLevel_t
        let ou = fitOUHalfLife(closes: allCloses, kalmanSeries: kalmanSeries, window: Self.ouRegressionWindow)
        let logOU = QuantMathEngine.ouHalfLifeLogPrices(closes: ContiguousArray(allCloses), timeframe: timeframe)
        let effectiveOUHalfLife = ou.halfLifeBars ?? logOU.halfLifeBars

        let zThreshold = (marketKind == .live) ? 1.65 : 1.50
        let regime: MarketRegime
        let isWarmupPhase = candles.count >= 35 && !dfa.isWarmedUp
        let tier: WarmupTier = isWarmupPhase ? .standard : .fullQuant

        if volRegime.isVolatilityKillSwitch {
            regime = .chopOrRandomWalk
        } else if isWarmupPhase {
            // Tier 2 Standard (35 <= N <= 64): bypass DFA Hurst [0.45, 0.55] Random-Walk veto;
            // classify causally via Z*(2)/Z*(4) + CHOP(14) + OU with 0.75 warmup weight.
            let strongTrendZ = (vrSummary.zStar2 > zThreshold || zStar4 > zThreshold)
            let strongMeanRevZ = (vrSummary.zStar2 < -zThreshold || zStar4 < -zThreshold)
            if chop14 > 61.8 {
                regime = .chopOrRandomWalk
            } else if strongTrendZ && chop14 < 50.0 {
                regime = .trending
            } else if strongMeanRevZ && !volRegime.isMeanReversionVetoed && chop14 <= 61.8
                && (effectiveOUHalfLife == nil || (effectiveOUHalfLife ?? 99.0) <= 10.0)
            {
                regime = .meanReverting
            } else {
                regime = .chopOrRandomWalk
            }
        } else {
            // Tier 3 Full Quant DFA-1 warmed-up classification (N >= 65)
            if chop14 > 61.8 || (dfa.hurst >= 0.45 && dfa.hurst <= 0.55) {
                regime = .chopOrRandomWalk
            } else if dfa.hurst > 0.55 && (zStar4 > zThreshold || vrSummary.zStar2 > zThreshold) && chop14 < 50.0 {
                regime = .trending
            } else if dfa.hurst < 0.45
                && (zStar4 < -zThreshold || vrSummary.zStar2 < -zThreshold)
                && !volRegime.isMeanReversionVetoed
                && chop14 <= 61.8
            {
                regime = .meanReverting
            } else {
                regime = .chopOrRandomWalk
            }
        }

        let baseWeight: Double
        switch regime {
        case .trending:
            baseWeight = chop14 < 38.2 ? 1.0 : 0.85
        case .meanReverting:
            if let hl = effectiveOUHalfLife, hl <= 4.5 {
                baseWeight = 0.95
            } else {
                baseWeight = 0.78
            }
        case .chopOrRandomWalk:
            baseWeight = 0.50
        }
        let regimeWeight = isWarmupPhase ? max(0.50, baseWeight * 0.75) : baseWeight

        return RegimeSnapshot(
            regime: regime,
            hurstH2: dfa.isWarmedUp ? dfa.hurst : hurst,
            varianceRatio4: vr4,
            zStar4: zStar4,
            chop14: chop14,
            ewmaVolatility: ewma.sigmaEWMA,
            ewmaVolPercentile120: ewma.percentile120,
            isPinRiskBlocked: ewma.isPinRiskBlocked,
            kalmanLevel: latestKalman.level,
            kalmanVelocity: latestKalman.velocity,
            kalmanInnovationZ: latestKalman.innovationZ,
            ouGamma: ou.gamma ?? logOU.beta,
            ouHalfLifeBars: effectiveOUHalfLife,
            session: session,
            regimeWeight: regimeWeight,
            warmupTier: tier
        )
    }

    // MARK: - 1. Generalized Variogram Hurst H(2)

    /// Estimates `H(2)` via log-log OLS slope of `E[(log P(t+q) - log P(t))^2] ~ q^(2H)` across lags `[1, 2, 4, 8, 16]`.
    public static func variogramHurstH2(closes: [Double]) -> Double {
        let logPrices = closes.compactMap { $0 > 0 ? log($0) : nil }
        guard logPrices.count >= 24 else { return 0.50 }

        let lags = [1, 2, 4, 8, 16].filter { $0 * 2 < logPrices.count }
        guard lags.count >= 3 else { return 0.50 }

        var xs: [Double] = []
        var ys: [Double] = []
        for q in lags {
            let count = logPrices.count - q
            var sumSq = 0.0
            for i in 0..<count {
                let d = logPrices[i + q] - logPrices[i]
                sumSq += d * d
            }
            let variogram = sumSq / Double(count)
            guard variogram > 1e-18 else { continue }
            xs.append(log(Double(q)))
            ys.append(log(variogram))
        }
        guard xs.count >= 2 else { return 0.50 }

        let n = Double(xs.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var num = 0.0
        var den = 0.0
        for i in 0..<xs.count {
            let dx = xs[i] - meanX
            num += dx * (ys[i] - meanY)
            den += dx * dx
        }
        guard den > 1e-15 else { return 0.50 }
        let slope = num / den
        let h = 0.5 * slope
        return h.isFinite ? max(0.05, min(0.95, h)) : 0.50
    }

    // MARK: - 2. Exact Finite-Sample Lo-MacKinlay Heteroscedasticity-Robust VR(4) & Z*(4)

    public static func loMacKinlayVR4(closes: [Double]) -> (vr4: Double, zStar4: Double) {
        let q = 4
        let logPrices = closes.compactMap { $0 > 0 ? log($0) : nil }
        let n = logPrices.count - 1 // number of 1-period returns
        guard n > q + 4 else { return (1.0, 0.0) }

        var r = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            r[i] = logPrices[i + 1] - logPrices[i]
        }

        let mu = (logPrices[n] - logPrices[0]) / Double(n)

        // Unbiased 1-period variance sigma_a^2
        var sum1 = 0.0
        for i in 0..<n {
            let d = r[i] - mu
            sum1 += d * d
        }
        let sigmaA2 = sum1 / Double(n - 1)
        guard sigmaA2 > 1e-18 else { return (1.0, 0.0) }

        // Finite-sample bias-adjusted overlapping q-period variance sigma_c^2(q)
        var sumQ = 0.0
        let qMu = Double(q) * mu
        for i in q...n {
            let rq = logPrices[i] - logPrices[i - q] - qMu
            sumQ += rq * rq
        }
        let m = Double(q) * Double(n - q + 1) * (1.0 - (Double(q) / Double(n)))
        guard m > 1e-12 else { return (1.0, 0.0) }
        let sigmaC2 = sumQ / m

        let vr = sigmaC2 / sigmaA2

        // Heteroscedasticity-consistent asymptotic variance theta*(q)
        let denomSq = sum1 * sum1
        guard denomSq > 1e-30 else { return (vr, 0.0) }

        var theta = 0.0
        for j in 1..<q {
            var deltaNum = 0.0
            for t in j..<n {
                let d1 = r[t] - mu
                let d2 = r[t - j] - mu
                deltaNum += (d1 * d1) * (d2 * d2)
            }
            let deltaJ = (Double(n) * deltaNum) / denomSq
            let weight = (2.0 * Double(q - j)) / Double(q)
            theta += (weight * weight) * deltaJ
        }

        guard theta > 1e-18 else { return (vr, 0.0) }
        let zStar = (sqrt(Double(n)) * (vr - 1.0)) / sqrt(theta)
        return (
            vr.isFinite ? vr : 1.0,
            zStar.isFinite ? zStar : 0.0
        )
    }

    // MARK: - 3. Dreiss Choppiness Index CHOP(14)

    public static func dreissChoppiness14(candles: [ClosedCandle], period: Int = 14) -> Double {
        guard candles.count > period else { return 55.0 }
        let slice = Array(candles.suffix(period + 1))

        var trSum = 0.0
        var highest = -Double.infinity
        var lowest = Double.infinity

        for i in 1..<slice.count {
            let c = slice[i]
            let prevClose = slice[i - 1].close
            let tr = max(c.high - c.low, max(abs(c.high - prevClose), abs(c.low - prevClose)))
            trSum += max(0.0, tr)
            if c.high > highest { highest = c.high }
            if c.low < lowest { lowest = c.low }
        }

        let range = highest - lowest
        guard range > 1e-12, trSum > 1e-12 else { return 100.0 }
        let chop = 100.0 * log10(trSum / range) / log10(Double(period))
        return chop.isFinite ? max(0.0, min(100.0, chop)) : 55.0
    }

    // MARK: - 4. Strictly Causal 2-State Kalman Filter (Level, Velocity, Innovation Z)

    public static func runCausalKalman2State(closes: [Double]) -> [KalmanOutput] {
        guard !closes.isEmpty else { return [] }

        // State x = [level, velocity]^T, Transition F = [[1, 1], [0, 1]], Measurement H = [1, 0]
        var level = closes[0]
        var velocity = 0.0

        // Scale process/measurement noise proportionally to initial price magnitude so filter
        // behaves consistently across FX (1.10), JPY (150.0), Gold (2600.0), and Crypto (90000.0).
        let scale = max(abs(closes[0]) * 0.0005, 1e-6)
        let qLevel = scale * scale * 0.08
        let qVel = scale * scale * 0.015
        let rMeas = scale * scale * 1.0

        var p00 = rMeas
        var p01 = 0.0
        var p10 = 0.0
        var p11 = qVel * 10.0

        var results: [KalmanOutput] = []
        results.reserveCapacity(closes.count)
        results.append(KalmanOutput(level: level, velocity: 0.0, innovationZ: 0.0))

        for i in 1..<closes.count {
            let z = closes[i]

            // Predict step: x_pred = F * x, P_pred = F * P * F^T + Q
            let predLevel = level + velocity
            let predVel = velocity

            let pp00 = p00 + p10 + p01 + p11 + qLevel
            let pp01 = p01 + p11
            let pp10 = p10 + p11
            let pp11 = p11 + qVel

            // Innovation y = z - H * x_pred, S = H * P_pred * H^T + R
            let innovation = z - predLevel
            let s = max(pp00 + rMeas, 1e-18)
            let innovationZ = innovation / sqrt(s)

            // Kalman gain K = P_pred * H^T / S
            let k0 = pp00 / s
            let k1 = pp10 / s

            // Update state & covariance
            level = predLevel + k0 * innovation
            velocity = predVel + k1 * innovation

            p00 = max(1e-18, (1.0 - k0) * pp00)
            p01 = (1.0 - k0) * pp01
            p10 = pp10 - k1 * pp00
            p11 = max(1e-18, pp11 - k1 * pp01)

            results.append(
                KalmanOutput(
                    level: level.isFinite ? level : z,
                    velocity: velocity.isFinite ? velocity : 0.0,
                    innovationZ: innovationZ.isFinite ? innovationZ : 0.0
                )
            )
        }
        return results
    }

    // MARK: - 5. 50-Bar Ornstein-Uhlenbeck AR(1) Half-Life OLS Fit

    /// Fits `delta_y_t = c + gamma * y_{t-1} + eps_t` via OLS over the trailing `window` bars
    /// where `y_t = close_t - kalmanLevel_t`. Valid mean reversion requires `-1.0 < gamma < -0.10`.
    public static func fitOUHalfLife(
        closes: [Double],
        kalmanSeries: [KalmanOutput],
        window: Int = 50
    ) -> OUResult {
        let count = min(closes.count, kalmanSeries.count)
        guard count >= max(12, window) else {
            return OUResult(gamma: nil, halfLifeBars: nil)
        }

        let start = count - window
        var yPrev: [Double] = []
        var deltaY: [Double] = []
        yPrev.reserveCapacity(window - 1)
        deltaY.reserveCapacity(window - 1)

        for i in (start + 1)..<count {
            let prevDev = closes[i - 1] - kalmanSeries[i - 1].level
            let currDev = closes[i] - kalmanSeries[i].level
            guard prevDev.isFinite, currDev.isFinite else { continue }
            yPrev.append(prevDev)
            deltaY.append(currDev - prevDev)
        }

        let m = yPrev.count
        guard m >= 10 else { return OUResult(gamma: nil, halfLifeBars: nil) }

        let nDouble = Double(m)
        let meanX = yPrev.reduce(0, +) / nDouble
        let meanY = deltaY.reduce(0, +) / nDouble

        var cov = 0.0
        var varX = 0.0
        for i in 0..<m {
            let dx = yPrev[i] - meanX
            cov += dx * (deltaY[i] - meanY)
            varX += dx * dx
        }
        guard varX > 1e-18 else { return OUResult(gamma: nil, halfLifeBars: nil) }

        let gamma = cov / varX
        guard gamma.isFinite, gamma > -1.0, gamma < -0.10 else {
            return OUResult(gamma: gamma.isFinite ? gamma : nil, halfLifeBars: nil)
        }

        let denom = log(1.0 + gamma)
        guard denom.isFinite, denom < -1e-12 else {
            return OUResult(gamma: gamma, halfLifeBars: nil)
        }

        let halfLife = -log(2.0) / denom
        guard halfLife.isFinite, halfLife > 0 else {
            return OUResult(gamma: gamma, halfLifeBars: nil)
        }
        return OUResult(gamma: gamma, halfLifeBars: halfLife)
    }

    // MARK: - 6. UTC Trading Session Classifier

    public static func classifySession(utcEpoch: TimeInterval) -> TradingSession {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = cal.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: utcEpoch))
        let totalMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)

        // Daily rollover blackout: 21:55–22:10 GMT
        if totalMinutes >= 1315 && totalMinutes <= 1330 {
            return .rolloverBlackout
        }
        let hour = comps.hour ?? 0
        switch hour {
        case 0..<7:
            return .asian
        case 7..<12:
            return .london
        case 12..<16:
            return .londonNYOverlap
        case 16..<22:
            return .lateNY
        default:
            return .asian
        }
    }
}
