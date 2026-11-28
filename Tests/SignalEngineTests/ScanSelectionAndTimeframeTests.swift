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

    func testAntiRepaintPairHopEpochFenceAndExpiryRelease() async {
        let fsm = ArmingStateMachine()
        let key = SignalKey(
            symbol: "EURUSD_otc",
            marketKind: .otc,
            timeframe: .m1,
            expiryMode: .timer,
            durationSec: 60,
            anchorEpochSec: 1_750_000_100,
            sessionEpoch: 1
        )
        let locked = LockedSignal(
            key: key,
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
            lockedAtEpochSec: 1_750_000_100,
            tradeStartEpochSec: 1_750_000_100,
            targetExpiryEpochSec: 1_750_000_160,
            referencePrice: 1.1000,
            atr14: 0.0010,
            payoutDecimal: 0.85,
            tier: .higher,
            confluencePct: 84,
            effectiveConfirmations: 3,
            strongConfirmations: 1,
            confirmations: [],
            estimatedWinRate: 0.62,
            expectedValue: 0.147,
            sampleCount: 45,
            regime: .meanReverting
        )

        _ = await fsm.switchEpoch(1)
        let lockedState = await fsm.lockSignal(locked, serverNow: 1_750_000_100)
        if case .lockedSignal(let s) = lockedState {
            XCTAssertEqual(s.key, key)
        } else {
            XCTFail("Expected lockedSignal")
        }

        let scope1 = ActiveLockScope(
            symbol: "EURUSD_otc",
            timeframe: .m1,
            expiryMode: .timer,
            durationSec: 60,
            sessionEpoch: 1
        )
        let activeBeforeExpiry = await fsm.activeLock(for: scope1, serverNow: 1_750_000_130)
        XCTAssertEqual(activeBeforeExpiry?.id, locked.id)

        // Pair-hop advances sessionEpoch -> active scope for new epoch has no stale lock
        let afterHop = await fsm.switchEpoch(2)
        XCTAssertEqual(afterHop, .idle)
        let scope2 = ActiveLockScope(
            symbol: "GBPUSD_otc",
            timeframe: .m1,
            expiryMode: .timer,
            durationSec: 60,
            sessionEpoch: 2
        )
        let hopActive = await fsm.activeLock(for: scope2, serverNow: 1_750_000_131)
        XCTAssertNil(hopActive)

        // Re-lock on epoch 2 and verify expiry release past targetExpiryEpochSec
        let key2 = SignalKey(
            symbol: "GBPUSD_otc",
            marketKind: .otc,
            timeframe: .m1,
            expiryMode: .timer,
            durationSec: 60,
            anchorEpochSec: 1_750_000_200,
            sessionEpoch: 2
        )
        let locked2 = LockedSignal(
            key: key2,
            symbol: "GBPUSD_otc",
            displayName: "GBP/USD (OTC)",
            marketKind: .otc,
            timeframe: .m1,
            direction: .put,
            strategyID: .s2DynamicSRRejection,
            entryMode: .nextCandle,
            expiryMode: .timer,
            expiryHorizon: .s60,
            durationSec: 60,
            lockedAtEpochSec: 1_750_000_200,
            tradeStartEpochSec: 1_750_000_200,
            targetExpiryEpochSec: 1_750_000_260,
            referencePrice: 1.2500,
            atr14: 0.0010,
            payoutDecimal: 0.85,
            tier: .veryStrong,
            confluencePct: 88,
            effectiveConfirmations: 4,
            strongConfirmations: 2,
            confirmations: [],
            estimatedWinRate: 0.64,
            expectedValue: 0.184,
            sampleCount: 50,
            regime: .meanReverting
        )
        _ = await fsm.lockSignal(locked2, serverNow: 1_750_000_200)
        let expired = await fsm.expireLocksIfElapsed(nowServerEpoch: 1_750_000_265)
        XCTAssertEqual(expired.count, 1)
        XCTAssertEqual(expired.first?.key, key2)
    }

    func testSafeMarginTrackerAllFiveZonesAndPermanentInvalidatedLatch() async {
        let tracker = SafeMarginTracker()
        let baseEpoch: TimeInterval = 1_750_000_000
        let atr = 0.0010
        let refPrice = 1.1000
        let key = SignalKey(
            symbol: "EURUSD",
            marketKind: .live,
            timeframe: .m5,
            expiryMode: .time,
            durationSec: 300,
            anchorEpochSec: Int64(baseEpoch + 300),
            sessionEpoch: 1
        )
        let signal = LockedSignal(
            key: key,
            symbol: "EURUSD",
            displayName: "EUR/USD",
            marketKind: .live,
            timeframe: .m5,
            direction: .call,
            strategyID: .s1QuantMeanReversion,
            entryMode: .nextCandle,
            expiryMode: .time,
            expiryHorizon: .s300,
            durationSec: 300,
            lockedAtEpochSec: baseEpoch,
            tradeStartEpochSec: baseEpoch,
            targetExpiryEpochSec: baseEpoch + 300,
            referencePrice: refPrice,
            atr14: atr,
            payoutDecimal: 0.85,
            tier: .veryStrong,
            confluencePct: 88,
            effectiveConfirmations: 4,
            strongConfirmations: 2,
            confirmations: [],
            estimatedWinRate: 0.63,
            expectedValue: 0.165,
            sampleCount: 60,
            regime: .meanReverting
        )

        // Zone 1: Optimal (at or slightly better than reference price)
        let optimal = await tracker.evaluate(signal: signal, currentPrice: refPrice - 0.0001, serverNow: baseEpoch + 5)
        XCTAssertEqual(optimal, .optimal)
        XCTAssertFalse(optimal.isTerminal)

        // Zone 2: Marginal (small chase within (0.20, 0.28] ATR after 0.05 ATR hysteresis)
        let marginal = await tracker.evaluate(signal: signal, currentPrice: refPrice + 0.24 * atr, serverNow: baseEpoch + 10)
        if case .marginal = marginal {} else {
            XCTFail("Expected .marginal for mild adverse move, got \(marginal)")
        }

        // Zone 3: Do Not Chase (large chase in direction of CALL > 0.28 ATR)
        let doNotChase = await tracker.evaluate(signal: signal, currentPrice: refPrice + 0.85 * atr, serverNow: baseEpoch + 15)
        XCTAssertEqual(doNotChase, .doNotChase)

        // Zone 4: Deep Pullback Caution (deep move against CALL in [-0.60, -0.45) ATR, not yet invalidating)
        let pullback = await tracker.evaluate(signal: signal, currentPrice: refPrice - 0.52 * atr, serverNow: baseEpoch + 20)
        XCTAssertEqual(pullback, .deepPullbackCaution)

        // Zone 5: Permanent Invalidated Latch (extreme breach against CALL < -0.60 * ATR)
        let invalidated = await tracker.evaluate(signal: signal, currentPrice: refPrice - 1.50 * atr, serverNow: baseEpoch + 25)
        XCTAssertEqual(invalidated, .invalidated)
        XCTAssertTrue(invalidated.isTerminal)

        // Monotone-terminal latch: returning to exact entry price MUST remain .invalidated forever for this key
        let afterBounce = await tracker.evaluate(signal: signal, currentPrice: refPrice, serverNow: baseEpoch + 30)
        XCTAssertEqual(afterBounce, .invalidated)

        // Separate key verifies cutoff terminal transition on .time mode (remainingSec <= 30s)
        let keyCutoff = SignalKey(
            symbol: "EURUSD",
            marketKind: .live,
            timeframe: .m1,
            expiryMode: .time,
            durationSec: 60,
            anchorEpochSec: Int64(baseEpoch + 60),
            sessionEpoch: 2
        )
        let signalCutoff = LockedSignal(
            key: keyCutoff,
            symbol: "EURUSD",
            displayName: "EUR/USD",
            marketKind: .live,
            timeframe: .m1,
            direction: .call,
            strategyID: .s1QuantMeanReversion,
            entryMode: .nextCandle,
            expiryMode: .time,
            expiryHorizon: .s60,
            durationSec: 60,
            lockedAtEpochSec: baseEpoch,
            tradeStartEpochSec: baseEpoch,
            targetExpiryEpochSec: baseEpoch + 60,
            referencePrice: refPrice,
            atr14: atr,
            payoutDecimal: 0.85,
            tier: .higher,
            confluencePct: 82,
            effectiveConfirmations: 3,
            strongConfirmations: 1,
            confirmations: [],
            estimatedWinRate: 0.61,
            expectedValue: 0.128,
            sampleCount: 40,
            regime: .meanReverting
        )
        let cutoff = await tracker.evaluate(signal: signalCutoff, currentPrice: refPrice, serverNow: baseEpoch + 62)
        XCTAssertEqual(cutoff, .cutoffLocked)
        XCTAssertTrue(cutoff.isTerminal)
    }

    func testThermalPolicyAllowAnimationsAndThemeInvariants() {
        XCTAssertTrue(ThermalPolicy.forState(.nominal).allowAnimations)
        XCTAssertTrue(ThermalPolicy.forState(.fair).allowAnimations)
        XCTAssertFalse(ThermalPolicy.forState(.serious).allowAnimations)
        XCTAssertFalse(ThermalPolicy.forState(.critical).allowAnimations)

        XCTAssertEqual(KairOSThemeID.allCases.count, 4)
        for theme in KairOSThemeID.allCases {
            XCTAssertGreaterThanOrEqual(theme.palette.webViewScrim.opacity, 0.72)
            XCTAssertEqual(theme.palette.onAccentText.hex, 0x050F20)
        }
        XCTAssertFalse(KairOSThemeID.pureStealthOLED.palette.usesBlur)
        XCTAssertEqual(KairOSThemeID.pureStealthOLED.palette.canvasTop.hex, 0x000000)
        XCTAssertLessThanOrEqual(KairOSThemeID.saharaSandGlass.palette.canvasTop.hex, 0x261D15)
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
