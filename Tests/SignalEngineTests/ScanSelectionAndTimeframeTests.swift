import Foundation
import XCTest
@testable import Kairos

final class ScanSelectionAndTimeframeTests: XCTestCase {
    func testFocusModeStaysIdleWithZeroOutboundFrames() async {
        let parser = QuotexFrameParser()
        let socket = QuotexSocketActor(frameParser: parser)
        await socket.enforceFocusModeIdle()
        await socket.subscribeMarketData(symbols: ["EURUSD_otc"], scanMode: .focus, enabledByUser: true)

        let state = await socket.currentState()
        let sent = await socket.outboundFramesSentCount
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(sent, 0)
    }

    func testDisabledTimeframesProduceZeroCandleAggregation() async {
        let agg = CandleAggregator(symbol: "EURUSD_otc", enabledTimeframes: [.m1])
        let base: TimeInterval = 1_750_000_020

        _ = await agg.ingestTick(
            TickEvent(symbol: "EURUSD_otc", serverTimestamp: base, monotonicArrivalSec: 1.0, price: 1.1000, source: .sniffer),
            liveTurboPayoutPct: 85.0,
            liveStandardPayoutPct: 85.0
        )
        let closed = await agg.ingestTick(
            TickEvent(symbol: "EURUSD_otc", serverTimestamp: base + 65, monotonicArrivalSec: 66.0, price: 1.1010, source: .sniffer),
            liveTurboPayoutPct: 85.0,
            liveStandardPayoutPct: 85.0
        )

        XCTAssertEqual(closed.count, 1)
        XCTAssertEqual(closed[0].timeframe, .m1)
        let m5Bars = await agg.closedCandles(for: .m5)
        let m30Forming = await agg.formingCandle(for: .m30)
        XCTAssertTrue(m5Bars.isEmpty)
        XCTAssertNil(m30Forming)
    }

    func testThermalCapObeysMinSelectionAndThermalTier() {
        XCTAssertEqual(ThermalPolicy.forState(.nominal).effectiveActivePairCap(userSelectionCount: 5), 5)
        XCTAssertEqual(ThermalPolicy.forState(.fair).effectiveActivePairCap(userSelectionCount: 5), 3)
        XCTAssertEqual(ThermalPolicy.forState(.serious).effectiveActivePairCap(userSelectionCount: 5), 2)
        XCTAssertEqual(ThermalPolicy.forState(.critical).effectiveActivePairCap(userSelectionCount: 5), 1)
        XCTAssertEqual(ThermalPolicy.forState(.nominal).effectiveActivePairCap(userSelectionCount: 2), 2)
    }

    func testArmingAbortsOnPairSettingsChangeAndLateTickSlippageButProtectsConfirmed() async {
        let fsm = ArmingStateMachine()
        let cand = makeDummyCandidate(armPrice: 1.1000, sigmaEWMA: 0.0010)

        // 1. Mid-ARMING pair change -> aborted("pair changed")
        _ = await fsm.beginArming(candidate: cand, secondsToClose: 4)
        let pairAbort = await fsm.onSelectedPairChanged()
        XCTAssertEqual(pairAbort, .aborted(symbol: "EURUSD_otc", reason: "pair changed"))

        // 2. Mid-ARMING settings change -> aborted("settings changed")
        _ = await fsm.beginArming(candidate: cand, secondsToClose: 4)
        let settingsAbort = await fsm.onTimeframeOrEntryModeChanged()
        XCTAssertEqual(settingsAbort, .aborted(symbol: "EURUSD_otc", reason: "settings changed"))

        // 3. KairOS v2 anti-repaint lockSignal: locks immutably per ActiveLockScope until targetExpiryEpochSec
        let key1 = SignalKey(
            symbol: "EURUSD_otc",
            marketKind: .otc,
            timeframe: .m1,
            expiryMode: .timer,
            durationSec: 60,
            anchorEpochSec: 1_750_000_060,
            sessionEpoch: 0
        )
        let locked1 = LockedSignal(
            key: key1,
            symbol: "EURUSD_otc",
            displayName: "EUR/USD (OTC)",
            marketKind: .otc,
            timeframe: .m1,
            direction: .call,
            strategyID: .s1QuantMeanReversion,
            entryMode: .nextCandle,
            expiryMode: .timer,
            expiryHorizon: .s60,
            durationSec: 60,
            lockedAtEpochSec: 1_750_000_060,
            tradeStartEpochSec: 1_750_000_060,
            targetExpiryEpochSec: 1_750_000_120,
            referencePrice: 1.1001,
            atr14: 0.0008,
            payoutDecimal: 0.85,
            tier: .higher,
            confluencePct: 83,
            effectiveConfirmations: 3,
            strongConfirmations: 1,
            confirmations: [],
            estimatedWinRate: 0.61,
            expectedValue: 0.1285,
            sampleCount: 40,
            regime: .meanReverting,
            legacyCandidate: cand
        )
        let stateLocked = await fsm.lockSignal(locked1, serverNow: 1_750_000_060)
        if case .lockedSignal(let active) = stateLocked {
            XCTAssertEqual(active.id, locked1.id)
            // Re-evaluating 1s later in rolling TIMER mode must NEVER overwrite or repaint the locked signal
            let key2 = SignalKey(
                symbol: "EURUSD_otc",
                marketKind: .otc,
                timeframe: .m1,
                expiryMode: .timer,
                durationSec: 60,
                anchorEpochSec: 1_750_000_061,
                sessionEpoch: 0
            )
            let duplicate = LockedSignal(
                key: key2,
                symbol: "EURUSD_otc",
                displayName: "EUR/USD (OTC)",
                marketKind: .otc,
                timeframe: .m1,
                direction: .put,
                strategyID: .s1QuantMeanReversion,
                entryMode: .nextCandle,
                expiryMode: .timer,
                expiryHorizon: .s60,
                durationSec: 60,
                lockedAtEpochSec: 1_750_000_061,
                tradeStartEpochSec: 1_750_000_061,
                targetExpiryEpochSec: 1_750_000_121,
                referencePrice: 1.1005,
                atr14: 0.0008,
                payoutDecimal: 0.85,
                tier: .elite,
                confluencePct: 94,
                effectiveConfirmations: 5,
                strongConfirmations: 2,
                confirmations: [],
                estimatedWinRate: 0.65,
                expectedValue: 0.20,
                sampleCount: 40,
                regime: .meanReverting
            )
            let afterRescan = await fsm.lockSignal(duplicate, serverNow: 1_750_000_061)
            XCTAssertEqual(afterRescan, stateLocked)
            // Mid-flight pair/settings notifications never alter an active lock; explicit Reset clears it
            let afterPairChange = await fsm.onSelectedPairChanged()
            let afterSettingsChange = await fsm.onTimeframeOrEntryModeChanged()
            XCTAssertEqual(afterPairChange, stateLocked)
            XCTAssertEqual(afterSettingsChange, stateLocked)
            let afterReset = await fsm.resetActiveLock()
            XCTAssertEqual(afterReset, .idle)
        } else {
            XCTFail("Expected lockedSignal state")
        }
    }

    func testCurrentCandleBlockedOn1mAndEnforces3SecondDebounceAnd20PctWindow() async {
        let evaluator = IntrabarEvaluator()
        let proposal = TechnicalSetupProposal(
            strategyID: .otcExhaustion1m5m,
            direction: .call,
            desiredExpiry: .s300,
            setupQualityScore: 86,
            hasConfirmedSweepReclaimWick: true,
            rationale: "test"
        )

        // Hard-blocked on 1m
        let blocked1m = await evaluator.evaluateTick(
            symbol: "EURUSD_otc",
            timeframe: .m1,
            candleOpenTime: 1_750_000_000,
            nowServerEpoch: 1_750_000_005,
            monotonicSec: 10,
            isCutoffLocked: false,
            isThermalPaused: false,
            proposal: proposal
        )
        XCTAssertNil(blocked1m)

        // Past first 20% window on 5m (> 60s) -> blocked
        let pastWindow = await evaluator.evaluateTick(
            symbol: "EURUSD_otc",
            timeframe: .m5,
            candleOpenTime: 1_750_000_000,
            nowServerEpoch: 1_750_000_075,
            monotonicSec: 20,
            isCutoffLocked: false,
            isThermalPaused: false,
            proposal: proposal
        )
        XCTAssertNil(pastWindow)

        // 3 consecutive 1-second ticks inside first 20% of 5m -> fires ONLY on 3rd tick
        let hit1 = await evaluator.evaluateTick(
            symbol: "EURUSD_otc", timeframe: .m5, candleOpenTime: 1_750_000_300,
            nowServerEpoch: 1_750_000_305, monotonicSec: 100.0, isCutoffLocked: false, isThermalPaused: false, proposal: proposal
        )
        let hit2 = await evaluator.evaluateTick(
            symbol: "EURUSD_otc", timeframe: .m5, candleOpenTime: 1_750_000_300,
            nowServerEpoch: 1_750_000_306, monotonicSec: 101.0, isCutoffLocked: false, isThermalPaused: false, proposal: proposal
        )
        let hit3 = await evaluator.evaluateTick(
            symbol: "EURUSD_otc", timeframe: .m5, candleOpenTime: 1_750_000_300,
            nowServerEpoch: 1_750_000_307, monotonicSec: 102.0, isCutoffLocked: false, isThermalPaused: false, proposal: proposal
        )
        XCTAssertNil(hit1)
        XCTAssertNil(hit2)
        XCTAssertNotNil(hit3)
    }

    private func makeDummyCandidate(armPrice: Double, sigmaEWMA: Double) -> SignalCandidate {
        let bucket = StrategyBucketKey(
            symbol: "EURUSD_otc",
            marketKind: .otc,
            signalTimeframe: .m1,
            expiryHorizon: .s60,
            strategyID: .otcExhaustion1m5m,
            entryMode: .nextCandle
        )
        let regime = RegimeSnapshot(
            regime: .meanReverting, hurstH2: 0.36, varianceRatio4: 0.70, zStar4: -2.0, chop14: 45,
            ewmaVolatility: sigmaEWMA, ewmaVolPercentile120: 0.65, isPinRiskBlocked: false,
            kalmanLevel: armPrice, kalmanVelocity: 0, kalmanInnovationZ: -1.4,
            ouGamma: -0.3, ouHalfLifeBars: 1.9, session: .asian, regimeWeight: 0.95
        )
        return SignalCandidate(
            bucket: bucket, displayName: "EUR/USD (OTC)", tickSource: .sniffer, direction: .call,
            entryMode: .nextCandle, candleOpenTime: 1_750_000_000, targetExpiryTime: 1_750_000_060,
            armReferencePrice: armPrice, entryReferencePrice: armPrice, payoutDecimal: 0.85,
            setupQualityScore: 84, calibratedWinProb: 0.58, expectedValue: 0.073, toxicScore: 20,
            ouHalfLifeBars: 1.9, rollingBucketWinRate: 0.60, rollingBucketSampleCount: 25,
            regime: regime, rankScore: 0.06, promotionStatus: .demoForwardTesting, isShadowOnly: false
        )
    }
}
