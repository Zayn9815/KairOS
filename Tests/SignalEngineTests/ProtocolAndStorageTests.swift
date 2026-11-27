import Foundation
import GRDB
import XCTest
@testable import Kairos

final class ProtocolAndStorageTests: XCTestCase {
    private var sandboxRoot: URL!
    private var paths: RuntimeContainerPaths!
    private var pools: DatabasePools!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("KairosTests-\(UUID().uuidString)", isDirectory: true)
        sandboxRoot = base
        paths = RuntimeContainerPaths.temporarySandbox(rootDirectory: base)
        pools = try DatabaseBootstrap.openAll(paths: paths)
    }

    override func tearDownWithError() throws {
        pools = nil
        if let sandboxRoot {
            try? FileManager.default.removeItem(at: sandboxRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1. 4-Pool Physical Isolation & SQLite CHECK Constraints

    func testFourPoolPhysicalIsolationAndCheckConstraints() throws {
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: paths.marketCandlesDBURL.path))
        XCTAssertTrue(fm.fileExists(atPath: paths.shadowSignalsDBURL.path))
        XCTAssertTrue(fm.fileExists(atPath: paths.ledgerRealDBURL.path))
        XCTAssertTrue(fm.fileExists(atPath: paths.ledgerDemoDBURL.path))

        // Verify WAL journal mode across all 4 isolated pools
        for pool in [pools.marketPool, pools.shadowPool, pools.ledgerRealPool, pools.ledgerDemoPool] {
            let mode = try pool.read { db in
                try String.fetchOne(db, sql: "PRAGMA journal_mode")
            }
            XCTAssertEqual(mode?.lowercased(), "wal")
        }

        // Verify shadow_signals.sqlite has ZERO `is_demo` column in any table
        let shadowColumns = try pools.shadowPool.read { db -> [String] in
            let s1 = try Row.fetchAll(db, sql: "PRAGMA table_info(shadow_signals)").map { $0["name"] as String }
            let s2 = try Row.fetchAll(db, sql: "PRAGMA table_info(pooled_bucket_states)").map { $0["name"] as String }
            return s1 + s2
        }
        XCTAssertFalse(shadowColumns.contains("is_demo"))

        // Verify ledger_real.sqlite rejects is_demo = 1 via CHECK constraint
        XCTAssertThrowsError(try pools.ledgerRealPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO passive_fills (
                    order_id, is_demo, symbol, direction, stake, open_time, expiry_time, utc_day
                ) VALUES ('bad-real', 1, 'EURUSD', 'call', 10.0, 1700000000, 1700000060, '2023-11-14')
                """
            )
        })

        // Verify ledger_demo.sqlite rejects is_demo = 0 via CHECK constraint
        XCTAssertThrowsError(try pools.ledgerDemoPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO passive_fills (
                    order_id, is_demo, symbol, direction, stake, open_time, expiry_time, utc_day
                ) VALUES ('bad-demo', 0, 'EURUSD_otc', 'put', 10.0, 1700000000, 1700000060, '2023-11-14')
                """
            )
        })
    }

    func testDemoSandboxResetDoesNotAffectRealOrShadow() async throws {
        let realLedger = LedgerStore<RealMode>(dbPool: pools.ledgerRealPool)
        let demoLedger = LedgerStore<DemoMode>(dbPool: pools.ledgerDemoPool)
        let shadowStore = ShadowSignalStore(dbPool: pools.shadowPool)

        try await realLedger.recordPassiveFill(
            orderID: "real-1",
            symbol: "EURUSD",
            direction: .call,
            stake: 25.0,
            openTime: 1_700_000_000,
            expiryTime: 1_700_000_300
        )
        try await demoLedger.recordPassiveFill(
            orderID: "demo-1",
            symbol: "EURUSD_otc",
            direction: .put,
            stake: 50.0,
            openTime: 1_700_000_000,
            expiryTime: 1_700_000_300
        )
        try await shadowStore.recordSignal(makeCandidate(symbol: "EURUSD_otc", marketKind: .otc))

        try await demoLedger.resetDemoSandbox()

        let demoCount = try await demoLedger.totalFillCount()
        let realCount = try await realLedger.totalFillCount()
        let shadowCount = try await shadowStore.totalSignalCount()

        XCTAssertEqual(demoCount, 0)
        XCTAssertEqual(realCount, 1)
        XCTAssertEqual(shadowCount, 1)
    }

    // MARK: - 2. MarketDataStore Selection, Live Payout Preservation & Retention

    func testMarketDataStoreSelectionPayoutPreservationAndRetention() async throws {
        let store = MarketDataStore(dbPool: pools.marketPool)

        // Attempt to enable currentCandle on 1m -> must be sanitized to nextCandle
        let pair1 = SelectedPairConfig(
            symbol: "EURUSD_otc",
            displayName: "EUR/USD (OTC)",
            marketKind: .otc,
            sortOrder: 0,
            enabledTimeframes: [.m1, .m5],
            entryModeByTimeframe: [.m1: .currentCandle, .m5: .currentCandle]
        )
        try await store.saveSelectedPair(pair1)

        let loaded = try await store.loadSelectedPairs()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].entryMode(for: .m1, intrabarMasterEnabled: true), .nextCandle)
        XCTAssertEqual(loaded[0].entryMode(for: .m5, intrabarMasterEnabled: true), .currentCandle)
        XCTAssertEqual(loaded[0].entryMode(for: .m5, intrabarMasterEnabled: false), .nextCandle)

        // Add 4 more pairs to hit max-5 limit, then verify 6th throws
        for idx in 1...4 {
            try await store.saveSelectedPair(
                SelectedPairConfig(
                    symbol: "PAIR\(idx)",
                    displayName: "Pair \(idx)",
                    marketKind: .live,
                    sortOrder: idx
                )
            )
        }
        do {
            try await store.saveSelectedPair(
                SelectedPairConfig(
                    symbol: "PAIR_OVERFLOW",
                    displayName: "Overflow",
                    marketKind: .live,
                    sortOrder: 5
                )
            )
            XCTFail("Expected maxPinnedPairsExceeded error")
        } catch MarketDataStoreError.maxPinnedPairsExceeded(let limit) {
            XCTAssertEqual(limit, 5)
        }

        // Verify live-captured payout is never overwritten by synthetic backfill
        let now: TimeInterval = 1_750_000_000
        let liveBar = ClosedCandle(
            symbol: "EURUSD",
            timeframe: .m1,
            openTime: now - 120,
            open: 1.1000,
            high: 1.1010,
            low: 1.0995,
            close: 1.1005,
            payoutPct: 86.0,
            payoutSource: .liveCaptured,
            priceAtT0: 1.1005,
            priceAtT05: 1.1006,
            priceAtT10: 1.1007,
            priceAtT20: 1.1008,
            second55Price: 1.1004
        )
        try await store.upsertCandles([liveBar])

        let backfillBar = ClosedCandle(
            symbol: "EURUSD",
            timeframe: .m1,
            openTime: now - 120,
            open: 1.1000,
            high: 1.1010,
            low: 1.0995,
            close: 1.1005,
            payoutPct: nil,
            payoutSource: .syntheticFallback
        )
        try await store.upsertCandles([backfillBar])

        let fetched = try await store.fetchCandles(symbol: "EURUSD", timeframe: .m1, limit: 10)
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched[0].payoutSource, .liveCaptured)
        XCTAssertEqual(fetched[0].payoutPct, 86.0)
        XCTAssertTrue(fetched[0].hasIntrabarCheckpoints)

        // Verify horizon retention pruning (1m: 60d, 5m: 90d, 30m: 365d)
        let expiredM1 = ClosedCandle(
            symbol: "EURUSD",
            timeframe: .m1,
            openTime: now - (61.0 * 86_400.0),
            open: 1.1, high: 1.1, low: 1.1, close: 1.1
        )
        let validM5 = ClosedCandle(
            symbol: "EURUSD",
            timeframe: .m5,
            openTime: now - (80.0 * 86_400.0),
            open: 1.1, high: 1.1, low: 1.1, close: 1.1
        )
        let expiredH1 = ClosedCandle(
            symbol: "EURUSD",
            timeframe: .h1,
            openTime: now - (366.0 * 86_400.0),
            open: 1.1, high: 1.1, low: 1.1, close: 1.1
        )
        try await store.upsertCandles([expiredM1, validM5, expiredH1])

        let deleted = try await store.pruneExpiredCandles(nowEpoch: now)
        XCTAssertEqual(deleted, 2)
        let remainingM1 = try await store.candleCount(symbol: "EURUSD", timeframe: .m1)
        let remainingM5 = try await store.candleCount(symbol: "EURUSD", timeframe: .m5)
        let remainingH1 = try await store.candleCount(symbol: "EURUSD", timeframe: .h1)
        XCTAssertEqual(remainingM1, 1)
        XCTAssertEqual(remainingM5, 1)
        XCTAssertEqual(remainingH1, 0)
    }

    // MARK: - 3. ShadowSignalStore: 4-Loss Quarantine, Recovery & Pooled Holm-Bonferroni

    func testShadowSignalStoreFourLossQuarantineAndShadowRecovery() async throws {
        let store = ShadowSignalStore(dbPool: pools.shadowPool)
        let baseEpoch: TimeInterval = 1_750_000_000
        let pooledKey = PooledStrategyKey(
            strategyID: .otcExhaustion1m5m,
            marketKind: .otc,
            expiryHorizon: .s300,
            entryMode: .nextCandle
        )

        // 4 consecutive losses -> immediate coolingDown quarantine
        for i in 0..<4 {
            let expiry = baseEpoch + Double((i + 1) * 300)
            let sig = makeCandidate(
                symbol: "EURUSD_otc",
                marketKind: .otc,
                expiryHorizon: .s300,
                strategyID: .otcExhaustion1m5m,
                entryMode: .nextCandle,
                direction: .call,
                entryPrice: 1.1000,
                expiryTime: expiry,
                payoutDecimal: 0.85
            )
            try await store.recordSignal(sig)
            try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: expiry, closePrice: 1.0990)
        }

        let quarantined = try await store.pooledCalibrationStats(for: pooledKey)
        XCTAssertTrue(quarantined.isCoolingDownQuarantine)
        XCTAssertTrue(quarantined.isAutoMuted)
        XCTAssertEqual(quarantined.consecutiveLosses, 4)
        XCTAssertEqual(quarantined.shadowRecoveryCount, 0)

        // 14 recovery wins -> still quarantined (< 15 shadow trades)
        for i in 0..<14 {
            let expiry = baseEpoch + Double((10 + i) * 300)
            let sig = makeCandidate(
                symbol: "EURUSD_otc",
                marketKind: .otc,
                expiryHorizon: .s300,
                strategyID: .otcExhaustion1m5m,
                entryMode: .nextCandle,
                direction: .call,
                entryPrice: 1.1000,
                expiryTime: expiry,
                payoutDecimal: 0.85
            )
            try await store.recordSignal(sig)
            try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: expiry, closePrice: 1.1010)
        }

        let stillCooling = try await store.pooledCalibrationStats(for: pooledKey)
        XCTAssertTrue(stillCooling.isCoolingDownQuarantine)
        XCTAssertEqual(stillCooling.shadowRecoveryCount, 14)

        // 15th recovery win -> WR = 1.0 > p_BE + 0.05 -> unmuted cleanly
        let finalExpiry = baseEpoch + Double(30 * 300)
        let recoverySig = makeCandidate(
            symbol: "EURUSD_otc",
            marketKind: .otc,
            expiryHorizon: .s300,
            strategyID: .otcExhaustion1m5m,
            entryMode: .nextCandle,
            direction: .call,
            entryPrice: 1.1000,
            expiryTime: finalExpiry,
            payoutDecimal: 0.85
        )
        try await store.recordSignal(recoverySig)
        try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: finalExpiry, closePrice: 1.1010)

        let recovered = try await store.pooledCalibrationStats(for: pooledKey)
        XCTAssertFalse(recovered.isCoolingDownQuarantine)
        XCTAssertFalse(recovered.isAutoMuted)
        XCTAssertEqual(recovered.shadowRecoveryCount, 15)
    }

    func testShadowSignalStoreEntryModeIsolationRepaintAndPooledHolmPromotion() async throws {
        let store = ShadowSignalStore(dbPool: pools.shadowPool)
        let baseEpoch: TimeInterval = 1_750_100_000

        let winnerKey = PooledStrategyKey(
            strategyID: .liveMeanReversion1m5m,
            marketKind: .live,
            expiryHorizon: .s300,
            entryMode: .nextCandle
        )
        let intrabarKey = PooledStrategyKey(
            strategyID: .liveMeanReversion1m5m,
            marketKind: .live,
            expiryHorizon: .s300,
            entryMode: .currentCandle
        )

        // Record 2 intrabar signals (1 repainted, 1 held) -> must stay isolated from nextCandle
        for i in 0..<2 {
            let expiry = baseEpoch + Double((i + 1) * 300)
            let sig = makeCandidate(
                symbol: "EURUSD",
                marketKind: .live,
                expiryHorizon: .s300,
                strategyID: .liveMeanReversion1m5m,
                entryMode: .currentCandle,
                direction: .call,
                entryPrice: 1.1000,
                expiryTime: expiry,
                payoutDecimal: 0.85
            )
            try await store.recordSignal(sig)
            try await store.recordIntrabarCloseCheck(signalID: sig.id, stillHeldAtCandleClose: i == 0)
            try await store.gradeExpiredSignals(symbol: "EURUSD", expiryTime: expiry, closePrice: 1.0990)
        }

        // Record 210 pooled nextCandle trades across 2 symbols (140 wins / 70 losses -> 66.7% WR vs 54.05% p_BE)
        // Interleave W/W/L so we never hit 4 consecutive losses.
        try await store.markLabPromotionPassed(for: winnerKey, labOOSWinRate: 0.63, labOOSTrades: 240)
        for i in 0..<210 {
            let symbol = (i % 2 == 0) ? "EURUSD" : "GBPUSD"
            let expiry = baseEpoch + Double((100 + i) * 300)
            let isWin = (i % 3) != 2 // 2 wins per 3 trades => 140 wins / 70 losses
            let sig = makeCandidate(
                symbol: symbol,
                marketKind: .live,
                expiryHorizon: .s300,
                strategyID: .liveMeanReversion1m5m,
                entryMode: .nextCandle,
                direction: .call,
                entryPrice: 1.2000,
                expiryTime: expiry,
                payoutDecimal: 0.85
            )
            try await store.recordSignal(sig)
            try await store.gradeExpiredSignals(
                symbol: symbol,
                expiryTime: expiry,
                closePrice: isWin ? 1.2010 : 1.1990
            )
        }

        try await store.recomputePooledHolmBonferroniAndPromotions()

        let winnerStats = try await store.pooledCalibrationStats(for: winnerKey)
        let intrabarStats = try await store.pooledCalibrationStats(for: intrabarKey)

        // M = 2 evaluated buckets (failed intrabar bucket is NOT dropped from M)
        XCTAssertEqual(winnerStats.totalBucketsTestedM, 2)
        XCTAssertEqual(winnerStats.totalNonTie, 210)
        XCTAssertEqual(winnerStats.wins, 140)
        XCTAssertTrue(winnerStats.holmAdjustedSignificant)
        XCTAssertEqual(winnerStats.promotionStatus, .realEligible)

        XCTAssertEqual(intrabarStats.totalNonTie, 2)
        XCTAssertEqual(intrabarStats.repaintRate ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(intrabarStats.promotionStatus, .shadowOnly)
    }

    // MARK: - 4. ExpiryHorizon Verified Fallback & ProtocolConfigStore

    func testExpiryHorizonFallbackAndProtocolConfigStorePersistence() async throws {
        // Unverified s180 equidistant between s60 (diff 120) and s300 (diff 120) -> tie-break to safer longer s300
        XCTAssertEqual(
            ExpiryHorizon.s180.resolved(against: ExpiryHorizon.baselineVerifiedSlots),
            .s300
        )
        // Verified slot returns itself
        XCTAssertEqual(
            ExpiryHorizon.s180.resolved(against: [.s60, .s180, .s300]),
            .s180
        )

        let marketStore = MarketDataStore(dbPool: pools.marketPool)
        let configStore = ProtocolConfigStore(marketDataStore: marketStore, maxFrameCapacity: 25)

        var cfg = try await configStore.loadConfig()
        XCTAssertEqual(cfg.colStandardPayout, 5)
        XCTAssertEqual(cfg.colTurboPayout, 18)
        XCTAssertFalse(cfg.enableExperimentalCurrentCandle)

        cfg.colTurboPayout = 19
        cfg.verifiedExpirySlots.insert(.s120)
        try await configStore.saveConfig(cfg)

        // Fresh actor instance reads persisted config from SQLite
        let freshConfigStore = ProtocolConfigStore(marketDataStore: marketStore, maxFrameCapacity: 25)
        let reloaded = try await freshConfigStore.loadConfig()
        XCTAssertEqual(reloaded.colTurboPayout, 19)
        XCTAssertTrue(reloaded.verifiedExpirySlots.contains(.s120))

        // Verify frame ring buffer bounds at configured capacity (25)
        for i in 0..<40 {
            await freshConfigStore.appendCapturedFrame(
                CapturedRawFrame(
                    kind: .inboundText,
                    eventTag: "settings/apply",
                    payloadPreview: "frame-\(i)",
                    byteLength: 12,
                    monotonicSec: Double(i)
                )
            )
        }
        let stats = await freshConfigStore.frameStats()
        XCTAssertEqual(stats.bufferedCount, 25)
        XCTAssertEqual(stats.totalObserved, 40)
    }

    // MARK: - Test Fixture Helper

    private func makeCandidate(
        symbol: String,
        marketKind: MarketKind,
        expiryHorizon: ExpiryHorizon = .s300,
        strategyID: StrategyID = .otcExhaustion1m5m,
        entryMode: EntryMode = .nextCandle,
        direction: TradeDirection = .call,
        entryPrice: Double = 1.1000,
        expiryTime: TimeInterval = 1_750_000_300,
        payoutDecimal: Double = 0.85
    ) -> SignalCandidate {
        let bucket = StrategyBucketKey(
            symbol: symbol,
            marketKind: marketKind,
            signalTimeframe: .m5,
            expiryHorizon: expiryHorizon,
            strategyID: strategyID,
            entryMode: entryMode
        )
        let regime = RegimeSnapshot(
            regime: .meanReverting,
            hurstH2: 0.38,
            varianceRatio4: 0.72,
            zStar4: -2.10,
            chop14: 44.0,
            ewmaVolatility: 0.0008,
            ewmaVolPercentile120: 0.62,
            isPinRiskBlocked: false,
            kalmanLevel: entryPrice,
            kalmanVelocity: 0.0,
            kalmanInnovationZ: -1.5,
            ouGamma: -0.25,
            ouHalfLifeBars: 2.41,
            session: .asian,
            regimeWeight: 0.90
        )
        return SignalCandidate(
            bucket: bucket,
            displayName: symbol,
            tickSource: .sniffer,
            direction: direction,
            entryMode: entryMode,
            candleOpenTime: expiryTime - Double(expiryHorizon.rawValue),
            targetExpiryTime: expiryTime,
            armReferencePrice: entryPrice,
            entryReferencePrice: entryPrice,
            payoutDecimal: payoutDecimal,
            setupQualityScore: 84.0,
            calibratedWinProb: 0.58,
            expectedValue: (0.58 * payoutDecimal) - 0.42,
            toxicScore: marketKind == .otc ? 22.0 : 0.0,
            ouHalfLifeBars: 2.41,
            rollingBucketWinRate: nil,
            rollingBucketSampleCount: 0,
            regime: regime,
            rankScore: 0.05,
            promotionStatus: .shadowOnly,
            isShadowOnly: true
        )
    }
}
