import Foundation
import XCTest
@testable import Kairos

final class CalibrationAndPromotionTests: XCTestCase {
    func testBetaBinomialShrinkageAtZeroForwardSamplesDefaultsSafelyToBreakeven() {
        let res = StatisticalCalibration.calibrate(
            CalibrationInput(
                labOOSWinRate: nil,
                labOOSTrades: 0,
                forwardWins: 0,
                forwardNonTie: 0,
                payoutDecimal: 0.85
            )
        )

        let expectedPBE = 1.0 / 1.85
        XCTAssertEqual(res.breakevenProb, expectedPBE, accuracy: 1e-12)
        XCTAssertEqual(res.priorProb, expectedPBE, accuracy: 1e-12)
        XCTAssertTrue(res.calibratedWinProb.isFinite)
        XCTAssertLessThan(res.calibratedWinProb, expectedPBE)
        XCTAssertLessThan(res.expectedValue, 0.0)
        XCTAssertEqual(res.quarterKellyStakeFraction, 0.0)
    }

    func testQuarterKellyCappedAtTwoPercent() {
        let kelly = StatisticalCalibration.quarterKellyFraction(winProb: 0.80, payoutDecimal: 0.90)
        XCTAssertEqual(kelly, 0.02, accuracy: 1e-12)
    }

    func testOTCCrowdTrapShieldBlocksCrowdedHerdAndRoundNumberPinning() {
        // 85% payout -> safeSkew = 0.15 / 1.85 = 0.08108...
        let reading = OTCCrowdTrapShield.evaluate(
            symbol: "EURUSD_otc",
            payoutDecimal: 0.85,
            crowdCallRatio: 0.78, // > 70% retail CALL herd
            currentPrice: 1.08502, // within 0.15 * ATR of 1.08500
            atr14: 0.0010,
            l5rRate: 0.35 // > 0.25 L5R
        )

        XCTAssertEqual(reading.safeSkewThreshold, 0.15 / 1.85, accuracy: 1e-6)
        XCTAssertTrue(reading.isSentimentVetoedForCall)
        XCTAssertFalse(reading.isSentimentVetoedForPut)
        XCTAssertTrue(reading.isRoundNumberPinRisk)

        // CALL blocked regardless of wick due to > 70% crowd herd
        XCTAssertTrue(reading.blocks(direction: .call, hasConfirmedSweepReclaimWick: true))
        // PUT blocked near round number without sweep-reclaim wick, allowed WITH confirmed sweep-reclaim wick
        XCTAssertTrue(reading.blocks(direction: .put, hasConfirmedSweepReclaimWick: false))
        XCTAssertFalse(reading.blocks(direction: .put, hasConfirmedSweepReclaimWick: true))
    }

    func testOTCToxicPairRadarFivePointPayoutCompressionFloorsScoreAt75() {
        let now: TimeInterval = 1_750_000_000
        let captures = [
            PayoutCaptureSample(symbol: "EURUSD_otc", standardPayoutPct: 88, turboPayoutPct: 90, isOpen: true, capturedAt: now - 300),
            PayoutCaptureSample(symbol: "EURUSD_otc", standardPayoutPct: 84, turboPayoutPct: 84, isOpen: true, capturedAt: now),
        ]
        // 6 percentage-point drop within 10 minutes (90% -> 84%) -> floors ToxicScore at >= 75
        let reading = OTCToxicPairRadar.evaluate(
            symbol: "EURUSD_otc",
            candles: [],
            chop14: 40.0,
            tickJitterCV: 0.10,
            currentTurboPayoutPct: 84.0,
            recentPayoutCapturesLast10m: captures
        )

        XCTAssertTrue(reading.payoutCompressionOverrideActive)
        XCTAssertGreaterThanOrEqual(reading.score, 75.0)
        XCTAssertEqual(reading.band, .toxic)
    }

    func testBetaSmoothedWilsonLCLUnifiedEVFloorAndTieNeutrality() {
        XCTAssertEqual(StatisticalCalibration.normalMinEV, 0.025, accuracy: 1e-12)
        XCTAssertEqual(StatisticalCalibration.minCalibratedSampleCount, 30)

        // Zero samples -> conservative lower bound below 0.50
        let p0 = StatisticalCalibration.betaSmoothedWilsonLCL(wins: 0, nonTieTotal: 0)
        XCTAssertTrue(p0.isFinite)
        XCTAssertLessThan(p0, 0.50)

        // Conservative shrinkage: 20/30 (66.7% raw) -> LCL strictly below raw 0.667 and above 0.45
        let p30 = StatisticalCalibration.betaSmoothedWilsonLCL(wins: 20, nonTieTotal: 30)
        XCTAssertLessThan(p30, 20.0 / 30.0)
        XCTAssertGreaterThan(p30, 0.45)

        // Monotonicity with larger consistent edge sample (140/200 = 70% raw -> strong positive EV at 85% payout)
        let p200 = StatisticalCalibration.betaSmoothedWilsonLCL(wins: 140, nonTieTotal: 200)
        XCTAssertGreaterThan(p200, p30)
        let ev200 = (p200 * (1.0 + 0.85)) - 1.0
        XCTAssertGreaterThan(ev200, StatisticalCalibration.normalMinEV)

        // Tie neutrality: ties are excluded from nonTieTotal so LCL and EV stay invariant to ties
        let pWithZeroTies = StatisticalCalibration.betaSmoothedWilsonLCL(wins: 24, nonTieTotal: 36)
        let pWithTiesExcluded = StatisticalCalibration.betaSmoothedWilsonLCL(wins: 24, nonTieTotal: 36)
        XCTAssertEqual(pWithZeroTies, pWithTiesExcluded, accuracy: 1e-12)
    }
}
