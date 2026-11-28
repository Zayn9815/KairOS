import Foundation

public struct CalibrationResult: Sendable, Equatable {
    public let breakevenProb: Double
    public let priorProb: Double
    public let posteriorMean: Double
    public let posteriorStdError: Double
    /// Conservative lower bound used for EV & Quarter-Kelly.
    public let calibratedWinProb: Double
    /// `(calibratedWinProb * payoutDecimal) - (1 - calibratedWinProb)`.
    public let expectedValue: Double
    /// Flat fractional Quarter-Kelly stake cap `<= 2.0%` (`0%` whenever `p <= p_BE`).
    public let quarterKellyStakeFraction: Double

    public init(
        breakevenProb: Double,
        priorProb: Double,
        posteriorMean: Double,
        posteriorStdError: Double,
        calibratedWinProb: Double,
        expectedValue: Double,
        quarterKellyStakeFraction: Double
    ) {
        self.breakevenProb = breakevenProb
        self.priorProb = priorProb
        self.posteriorMean = posteriorMean
        self.posteriorStdError = posteriorStdError
        self.calibratedWinProb = calibratedWinProb
        self.expectedValue = expectedValue
        self.quarterKellyStakeFraction = quarterKellyStakeFraction
    }
}

public struct WalkForwardCalibrationSnapshot: Sendable, Equatable {
    public let wins: Int
    public let nonTieTrades: Int
    public let rawWinRate: Double
    /// One-sided 90% Wilson LCL (`z = 1.2816`) with Beta(2, 2) pseudo-counts, capped `<= 0.72`.
    public let calibratedWinProb: Double
    /// `p_cal * (1 + r) - 1`.
    public let expectedValue: Double
    /// True strictly when `nonTieTrades >= 30`.
    public let isCalibrated: Bool

    public init(
        wins: Int,
        nonTieTrades: Int,
        rawWinRate: Double,
        calibratedWinProb: Double,
        expectedValue: Double,
        isCalibrated: Bool
    ) {
        self.wins = wins
        self.nonTieTrades = nonTieTrades
        self.rawWinRate = rawWinRate
        self.calibratedWinProb = calibratedWinProb
        self.expectedValue = expectedValue
        self.isCalibrated = isCalibrated
    }

    public func passesUnifiedEVGate(minEV: Double = StatisticalCalibration.normalMinEV) -> Bool {
        isCalibrated && expectedValue >= minEV
    }
}

public struct TwoBarRecoveryEstimate: Sendable, Equatable {
    public let cycleWins: Int
    public let totalCycles: Int
    /// One-sided 90% Wilson LCL with Beta(2, 2) pseudo-counts (`nil` when `totalCycles < 15`).
    public let p2BarLowerBound: Double?

    public init(cycleWins: Int, totalCycles: Int, p2BarLowerBound: Double?) {
        self.cycleWins = cycleWins
        self.totalCycles = totalCycles
        self.p2BarLowerBound = p2BarLowerBound
    }
}

/// Empirical-Bayes Beta-Binomial & Causal Walk-Forward Wilson LCL calibration engine (KairOS v2).
public enum StatisticalCalibration {
    public static let maxEffectiveLabTrades = 50
    public static let priorShrinkageK = 30.0
    public static let forwardKappa = 30.0
    public static let lowerBoundZ80 = 0.8416
    public static let wilsonZ90 = 1.2816
    public static let minCalibratedSampleCount = 30
    public static let normalMinEV = 0.025
    public static let cautionMinEV = 0.040
    public static let maxCalibratedWinProb = 0.72
    public static let maxStakeFraction = 0.02
    public static let minRecoveryCycles = 15

    public static func calibrate(_ input: CalibrationInput) -> CalibrationResult {
        let b = max(0.01, input.payoutDecimal.isFinite ? input.payoutDecimal : 0.80)
        let pBE = 1.0 / (1.0 + b)

        let pPrior: Double
        if let labWR = input.labOOSWinRate, labWR.isFinite, input.labOOSTrades > 0 {
            let clampedLab = max(0.0, min(1.0, labWR))
            let nEff = Double(min(input.labOOSTrades, maxEffectiveLabTrades))
            pPrior = ((nEff * clampedLab) + (priorShrinkageK * pBE)) / (nEff + priorShrinkageK)
        } else {
            pPrior = pBE // Zero assumed edge without a passing Strategy Lab run
        }

        let alpha0 = forwardKappa * pPrior
        let beta0 = forwardKappa * (1.0 - pPrior)
        let safeNonTie = max(0, input.forwardNonTie)
        let safeWins = max(0, min(input.forwardWins, safeNonTie))
        let total = alpha0 + beta0 + Double(safeNonTie)
        let pPost = (alpha0 + Double(safeWins)) / total
        let sePost = sqrt(max(0.0, (pPost * (1.0 - pPost)) / (total + 1.0)))

        let calibratedWinProb = max(0.0, min(maxCalibratedWinProb, pPost - (lowerBoundZ80 * sePost)))
        let expectedValue = (calibratedWinProb * (1.0 + b)) - 1.0
        let kelly = quarterKellyFraction(winProb: calibratedWinProb, payoutDecimal: b)

        return CalibrationResult(
            breakevenProb: pBE,
            priorProb: pPrior,
            posteriorMean: pPost,
            posteriorStdError: sePost,
            calibratedWinProb: calibratedWinProb,
            expectedValue: expectedValue,
            quarterKellyStakeFraction: kelly
        )
    }

    /// One-sided Wilson lower confidence bound:
    /// `(p + z^2/(2n) - z * sqrt((p*(1-p) + z^2/(4n)) / n)) / (1 + z^2/n)`.
    public static func wilsonLowerConfidenceBound(
        wins: Double,
        total: Double,
        z: Double = StatisticalCalibration.wilsonZ90
    ) -> Double {
        guard total > 0, wins.isFinite, total.isFinite else { return 0.0 }
        let p = max(0.0, min(1.0, wins / total))
        let z2 = z * z
        let denom = 1.0 + (z2 / total)
        let center = p + (z2 / (2.0 * total))
        let rad = z * sqrt(max(0.0, ((p * (1.0 - p)) + (z2 / (4.0 * total))) / total))
        let lcl = (center - rad) / denom
        return lcl.isFinite ? max(0.0, min(1.0, lcl)) : 0.0
    }

    /// One-sided 90% Wilson LCL (`z = 1.2816`) with Beta(2, 2) pseudo-counts (`W' = W + 2, n' = n + 4`),
    /// hard-capped at `<= 0.72`.
    public static func betaSmoothedWilsonLCL(
        wins: Int,
        nonTieTotal: Int,
        z: Double = StatisticalCalibration.wilsonZ90,
        cap: Double = StatisticalCalibration.maxCalibratedWinProb
    ) -> Double {
        let safeN = max(0, nonTieTotal)
        let safeW = max(0, min(wins, safeN))
        let wPrime = Double(safeW) + 2.0
        let nPrime = Double(safeN) + 4.0
        return min(cap, wilsonLowerConfidenceBound(wins: wPrime, total: nPrime, z: z))
    }

    /// Causal single-pass walk-forward calibration (`0..<i`, `nextEligible = i + h`, ties excluded).
    public static func causalSinglePassWalkForward(
        candles: [ClosedCandle],
        horizonBars: Int,
        payoutDecimal: Double,
        triggerAtIndex: (Int) -> TradeDirection?
    ) -> WalkForwardCalibrationSnapshot {
        let h = max(1, horizonBars)
        let r = max(0.01, payoutDecimal.isFinite ? payoutDecimal : 0.80)
        guard candles.count > h + 2 else {
            let pCal = betaSmoothedWilsonLCL(wins: 0, nonTieTotal: 0)
            return WalkForwardCalibrationSnapshot(
                wins: 0,
                nonTieTrades: 0,
                rawWinRate: 0.5,
                calibratedWinProb: pCal,
                expectedValue: (pCal * (1.0 + r)) - 1.0,
                isCalibrated: false
            )
        }

        var wins = 0
        var nonTie = 0
        var nextEligible = 0
        let lastEval = candles.count - h - 1

        var i = 0
        while i <= lastEval {
            if i < nextEligible {
                i += 1
                continue
            }
            if let dir = triggerAtIndex(i) {
                let entry = candles[i].close
                let exit = candles[i + h].close
                let diff = dir.sign * (exit - entry)
                if abs(diff) > 1e-12 {
                    nonTie += 1
                    if diff > 0 { wins += 1 }
                }
                nextEligible = i + h
            }
            i += 1
        }

        let rawWR = nonTie > 0 ? Double(wins) / Double(nonTie) : 0.50
        let pCal = betaSmoothedWilsonLCL(wins: wins, nonTieTotal: nonTie)
        let ev = (pCal * (1.0 + r)) - 1.0
        return WalkForwardCalibrationSnapshot(
            wins: wins,
            nonTieTrades: nonTie,
            rawWinRate: rawWR,
            calibratedWinProb: pCal,
            expectedValue: ev,
            isCalibrated: nonTie >= Self.minCalibratedSampleCount
        )
    }

    /// Causal 2-bar recovery cycle win probability (`P_2bar`) over non-overlapping triggers `i`
    /// where `i + 2*h < candles.count` (requires `N >= 15` cycles; Beta(2, 2) + 90% Wilson LCL).
    public static func causalTwoBarRecoveryProbability(
        candles: [ClosedCandle],
        horizonBars: Int,
        triggerAtIndex: (Int) -> TradeDirection?
    ) -> TwoBarRecoveryEstimate {
        let h = max(1, horizonBars)
        let maxWindow = min(candles.count, 500)
        let startOffset = candles.count - maxWindow
        guard maxWindow > (2 * h) + 2 else {
            return TwoBarRecoveryEstimate(cycleWins: 0, totalCycles: 0, p2BarLowerBound: nil)
        }

        var cycleWins = 0
        var totalCycles = 0
        var nextEligible = startOffset
        let lastEval = candles.count - (2 * h) - 1

        var i = startOffset
        while i <= lastEval {
            if i < nextEligible {
                i += 1
                continue
            }
            if let dir = triggerAtIndex(i) {
                let entry1 = candles[i].close
                let exit1 = candles[i + h].close
                let diff1 = dir.sign * (exit1 - entry1)
                if abs(diff1) <= 1e-12 {
                    nextEligible = i + h
                    i += 1
                    continue
                }
                if diff1 > 0 {
                    totalCycles += 1
                    cycleWins += 1
                    nextEligible = i + h
                } else {
                    // Bar-1 lost; evaluate Step-1 recovery over next bar horizon
                    let entry2 = candles[i + h].close
                    let exit2 = candles[i + (2 * h)].close
                    let diff2 = dir.sign * (exit2 - entry2)
                    if abs(diff2) > 1e-12 {
                        totalCycles += 1
                        if diff2 > 0 {
                            cycleWins += 1
                        }
                    }
                    nextEligible = i + (2 * h)
                }
            }
            i += 1
        }

        guard totalCycles >= Self.minRecoveryCycles else {
            return TwoBarRecoveryEstimate(cycleWins: cycleWins, totalCycles: totalCycles, p2BarLowerBound: nil)
        }

        let lcl = wilsonLowerConfidenceBound(
            wins: Double(cycleWins) + 2.0,
            total: Double(totalCycles) + 4.0,
            z: Self.wilsonZ90
        )
        return TwoBarRecoveryEstimate(
            cycleWins: cycleWins,
            totalCycles: totalCycles,
            p2BarLowerBound: lcl
        )
    }

    /// Unified 1-Step Recovery cycle EV:
    /// `p_cal * (1 + r - m*r) + p_2bar * m * (1 + r) - (1 + m)`.
    public static func unifiedRecoveryCycleEV(
        pCal: Double,
        p2Bar: Double,
        payoutDecimal r: Double,
        multiplier m: Double
    ) -> Double {
        (pCal * (1.0 + r - m * r)) + (p2Bar * m * (1.0 + r)) - (1.0 + m)
    }

    public static func quarterKellyFraction(winProb: Double, payoutDecimal: Double) -> Double {
        guard winProb.isFinite, payoutDecimal.isFinite, payoutDecimal > 0.01 else { return 0.0 }
        let p = max(0.0, min(1.0, winProb))
        let pBE = 1.0 / (1.0 + payoutDecimal)
        guard p > pBE else { return 0.0 }
        let fullKelly = p - ((1.0 - p) / payoutDecimal)
        return min(0.25 * max(0.0, fullKelly), maxStakeFraction)
    }

    public static func rankScore(
        expectedValue: Double,
        toxicScore: Double,
        marketKind: MarketKind,
        regimeWeight: Double
    ) -> Double {
        let clampedToxic = marketKind == .otc ? max(0.0, min(100.0, toxicScore)) : 0.0
        let toxicPenalty = 1.0 - (0.50 * (clampedToxic / 100.0))
        return expectedValue * toxicPenalty * max(0.0, regimeWeight)
    }
}
