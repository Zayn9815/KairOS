import Foundation
import XCTest
@testable import Kairos

final class RiskAndBootstrapTests: XCTestCase {
    private var sandboxRoot: URL!
    private var pools: DatabasePools!

    override func setUpWithError() throws {
        try super.setUpWithError()
        sandboxRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KairosRiskTests-\(UUID().uuidString)", isDirectory: true)
        let paths = RuntimeContainerPaths.temporarySandbox(rootDirectory: sandboxRoot)
        pools = try DatabaseBootstrap.openAll(paths: paths)
    }

    override func tearDownWithError() throws {
        pools = nil
        if let sandboxRoot {
            try? FileManager.default.removeItem(at: sandboxRoot)
        }
        try super.tearDownWithError()
    }

    func testAntiMartingaleTiltBreakerTripsAbove135xAfterLoss() async throws {
        let demoLedger = LedgerStore<DemoMode>(dbPool: pools.ledgerDemoPool)
        let guardActor = SessionRiskGuard<DemoMode>(ledgerStore: demoLedger)
        try await guardActor.syncAccountBalance(1000.0, nowServerEpoch: 1_750_000_000)

        // Lose $10 trade
        _ = try await guardActor.onPassiveOrderOpened(stake: 10.0, equity: 1000.0, nowServerEpoch: 1_750_000_010)
        _ = try await guardActor.onPassiveOrderClosed(profit: -10.0, isWin: false, equity: 990.0, nowServerEpoch: 1_750_000_070)

        // Next stake $15 (> 1.35 * $10 = $13.50) -> immediate Anti-Martingale cooldown lock!
        let state = try await guardActor.onPassiveOrderOpened(stake: 15.0, equity: 990.0, nowServerEpoch: 1_750_000_120)
        if case .cooldownLocked(let anchor) = state {
            XCTAssertEqual(anchor.reason, .antiMartingaleTiltBreaker)
        } else {
            XCTFail("Expected cooldownLocked with antiMartingaleTiltBreaker, got \(state)")
        }
    }

    func testTripleAnchorLockoutImmuneToClockTamperAndFailsClosedAfterReboot() {
        let anchor = LockoutAnchorValidator.makeAnchor(
            durationSec: 1800,
            reason: .consecutiveLosses,
            nowServerEpoch: 1_750_000_000,
            bootTimeSec: 1_749_900_000,
            monotonicSec: 5000.0
        )

        // Same boot, 600s elapsed -> still locked even if wall clock were edited forward
        XCTAssertTrue(
            LockoutAnchorValidator.isLocked(
                anchor: anchor,
                nowServerEpoch: 1_750_999_999,
                currentBootTimeSec: 1_749_900_000,
                currentMonotonicSec: 5600.0
            )
        )

        // Same boot, 1805s elapsed -> unlocked
        XCTAssertFalse(
            LockoutAnchorValidator.isLocked(
                anchor: anchor,
                nowServerEpoch: nil,
                currentBootTimeSec: 1_749_900_000,
                currentMonotonicSec: 6805.0
            )
        )

        // Post-reboot offline (serverNow == nil) -> MUST fail closed (locked)
        XCTAssertTrue(
            LockoutAnchorValidator.isLocked(
                anchor: anchor,
                nowServerEpoch: nil,
                currentBootTimeSec: 1_750_000_500,
                currentMonotonicSec: 10.0
            )
        )

        // Post-reboot online past unlockServerEpoch -> unlocked
        XCTAssertFalse(
            LockoutAnchorValidator.isLocked(
                anchor: anchor,
                nowServerEpoch: 1_750_001_900,
                currentBootTimeSec: 1_750_000_500,
                currentMonotonicSec: 10.0
            )
        )
    }

    func testWalkForwardInsufficientDataHardGate() {
        let key = PooledStrategyKey(
            strategyID: .otcExhaustion1m5m,
            marketKind: .otc,
            expiryHorizon: .s300,
            entryMode: .nextCandle
        )
        let cfg = WalkForwardConfig(
            pooledKey: key,
            symbols: ["EURUSD_otc"],
            signalTimeframe: .m5,
            bootstrapPaths: 500
        )
        let outcome = WalkForwardEngine.evaluatePooledCandles(
            candlesBySymbol: [:],
            config: cfg,
            effectiveHorizon: .s300
        )
        if case .insufficientData(_, let count) = outcome {
            XCTAssertEqual(count, 0)
        } else {
            XCTFail("Expected insufficientData outcome for empty candle history")
        }
    }

    func testStationaryBlockBootstrapDeterministicAndBounded() {
        // 62% win rate at 85% payout -> strong positive edge, low P95 drawdown at 2% stake
        let returns: [Double] = (0..<250).map { ($0 % 5 < 3) ? 0.85 : -1.0 }
        let run1 = BlockBootstrapSimulator.simulate(
            tradeReturns: returns,
            paths: 1_000,
            tradesPerPath: 250,
            meanBlockLength: 8.0,
            stakeFraction: 0.02,
            seed: 12345
        )
        let run2 = BlockBootstrapSimulator.simulate(
            tradeReturns: returns,
            paths: 1_000,
            tradesPerPath: 250,
            meanBlockLength: 8.0,
            stakeFraction: 0.02,
            seed: 12345
        )

        XCTAssertEqual(run1, run2)
        XCTAssertLessThanOrEqual(run1.p50MaxDrawdown, run1.p95MaxDrawdown)
        XCTAssertLessThanOrEqual(run1.p95MaxDrawdown, run1.p99MaxDrawdown)
        XCTAssertLessThan(run1.p95MaxDrawdown, 0.25)
    }

    func testModeASingleSniperVsModeBOneStepRecoveryAndStep2Lockout() async throws {
        let demoLedger = LedgerStore<DemoMode>(dbPool: pools.ledgerDemoPool)
        let guardActor = SessionRiskGuard<DemoMode>(ledgerStore: demoLedger)
        let t0: TimeInterval = 1_750_000_000
        try await guardActor.syncAccountBalance(1_000.0, nowServerEpoch: t0)

        // 1. Mode A (Single Sniper): never activates Step-1 recovery after a loss
        try await guardActor.setRecoveryPolicy(.singleSniper)
        let policyA = await guardActor.currentRecoveryPolicy()
        XCTAssertEqual(policyA, .singleSniper)

        _ = try await guardActor.onPassiveOrderOpened(symbol: "EURUSD_otc", stake: 10.0, equity: 1_000.0, nowServerEpoch: t0 + 10)
        let afterModeALoss = try await guardActor.onPassiveOrderClosed(symbol: "EURUSD_otc", profit: -10.0, isWin: false, equity: 990.0, nowServerEpoch: t0 + 70)
        if case .recoveryStep1Active = afterModeALoss {
            XCTFail("Mode A Single Sniper must never enter recoveryStep1Active")
        }
        let stepA = await guardActor.currentRecoveryStep()
        XCTAssertEqual(stepA, .base)

        // 2. Reset & verify Mode B (1-Step Recovery): caps strictly at 1 step and locks out on Step-2 / failure
        try await demoLedger.resetDemoSandbox()
        let guardB = SessionRiskGuard<DemoMode>(ledgerStore: demoLedger)
        try await guardB.syncAccountBalance(1_000.0, nowServerEpoch: t0 + 200)
        try await guardB.setRecoveryPolicy(.oneStepRecovery)
        let policyB = await guardB.currentRecoveryPolicy()
        XCTAssertEqual(policyB, .oneStepRecovery)

        // Base loss #1
        _ = try await guardB.onPassiveOrderOpened(symbol: "EURUSD_otc", stake: 10.0, equity: 1_000.0, nowServerEpoch: t0 + 210)
        _ = try await guardB.onPassiveOrderClosed(symbol: "EURUSD_otc", profit: -10.0, isWin: false, equity: 990.0, nowServerEpoch: t0 + 270)

        // Step-1 loss #2 followed by Step-2 escalation -> MUST lock out (never unbounded Martingale)
        _ = try await guardB.onPassiveOrderOpened(symbol: "EURUSD_otc", stake: 18.0, equity: 990.0, nowServerEpoch: t0 + 300)
        let afterStep1Loss = try await guardB.onPassiveOrderClosed(symbol: "EURUSD_otc", profit: -18.0, isWin: false, equity: 972.0, nowServerEpoch: t0 + 360)
        let afterStep2Attempt = try await guardB.onPassiveOrderOpened(symbol: "EURUSD_otc", stake: 32.0, equity: 972.0, nowServerEpoch: t0 + 390)

        let lockedOut: Bool = {
            if case .cooldownLocked = afterStep1Loss { return true }
            if case .dailyStopLocked = afterStep1Loss { return true }
            if case .cooldownLocked = afterStep2Attempt { return true }
            if case .dailyStopLocked = afterStep2Attempt { return true }
            return false
        }()
        XCTAssertTrue(lockedOut, "Mode B must enforce hard lockout on failed Step-1 / Step-2 escalation (afterStep1=\(afterStep1Loss), afterStep2=\(afterStep2Attempt))")
    }
}
