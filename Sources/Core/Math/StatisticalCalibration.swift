import Foundation

public struct CalibrationResult: Sendable, Equatable {
    public let breakevenProb: Double
    public let priorProb: Double
    public let posteriorMean: Double
    public let posteriorStdError: Double
    /// Conservative 80% one-sided lower bound (`z = 0.8416`) used for EV & Quarter-Kelly.
    public let calibratedWinProb: Double
    /// `(calibratedWinProb * payoutDecimal) - (1 - calibratedWinProb)`.
    public let expectedValue: Double
    /// Flat fractional Quarter-Kelly stake cap `<= 2.0%` (`0%` whenever `p <= p_BE`).
    public let quarterKellyStakeFraction: Double
}

/// Empirical-Bayes Beta-Binomial win-rate calibration (solves N = 0 cold start without
/// mapping technical quality scores linearly to win probabilities).
public enum StatisticalCalibration {
    public static let maxEffectiveLabTrades = 50
    public static let priorShrinkageK = 30.0
    public static let forwardKappa = 30.0
    public static let lowerBoundZ80 = 0.8416
    public static let maxStakeFraction = 0.02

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

        let calibratedWinProb = max(0.0, min(1.0, pPost - (lowerBoundZ80 * sePost)))
        let expectedValue = (calibratedWinProb * b) - (1.0 - calibratedWinProb)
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
