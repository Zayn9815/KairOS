import Foundation
import XCTest
@testable import Kairos

final class ClockAndExpiryTests: XCTestCase {
    func testHampelClockSyncRejectsJitterOutliersAndConverges() async {
        let clock = ServerClockSync()
        let trueOffset = 1_750_000_000.0

        // Feed 15 clean samples + 2 extreme outliers (cellular stall & future spike)
        for i in 0..<15 {
            let mono = Double(100 + i)
            let jitter = Double(i % 3) * 0.004
            await clock.ingestTick(serverTimestamp: mono + trueOffset - jitter, monotonicArrivalSec: mono)
        }
        await clock.ingestTick(serverTimestamp: 120 + trueOffset - 4.5, monotonicArrivalSec: 120) // 4.5s stall outlier
        await clock.ingestTick(serverTimestamp: 121 + trueOffset + 8.0, monotonicArrivalSec: 121) // +8s future spike
        await clock.ingestPingRTT(0.040) // 40ms RTT -> +20ms

        let status = await clock.syncStatus()
        if case .synced(let offset, let minRTT, _) = status {
            XCTAssertEqual(minRTT, 0.040, accuracy: 1e-6)
            XCTAssertEqual(offset, trueOffset + 0.020, accuracy: 0.030)
        } else {
            XCTFail("Expected synced clock status")
        }

        await clock.resetForNetworkChange()
        let afterReset = await clock.syncStatus()
        XCTAssertEqual(afterReset, .unsynced(samplesCollected: 0))
    }

    func testOneMinute30SecondCutoffAndOUVerifiedSlotFallback() {
        let calc = BinaryExpiryCalculator()

        // 1m at second :42 (> 30s) -> cutoff locked & rolls to step = 2 (+120s boundary)
        let locked = calc.evaluate(
            requestedHorizon: .s60,
            verifiedSlots: ExpiryHorizon.baselineVerifiedSlots,
            serverNow: 1_750_000_002, // 1750000002 % 60 == 42
            expiryMode: .time
        )
        XCTAssertTrue(locked.isCutoffLocked)
        XCTAssertEqual(locked.effectiveHorizon, .s60)

        // OU half-life 3.2 bars on 1m -> desires s180 -> resolves to nearest verified slot s300
        let desired = calc.desiredExpiry(fromOUHalfLifeBars: 3.2, signalTimeframe: .m1, defaultHorizon: .s300)
        XCTAssertEqual(desired, .s180)
        let resolved = calc.evaluate(
            requestedHorizon: desired,
            verifiedSlots: ExpiryHorizon.baselineVerifiedSlots,
            serverNow: 1_750_000_020,
            expiryMode: .time
        )
        XCTAssertTrue(resolved.didFallbackToVerifiedSlot)
        XCTAssertEqual(resolved.effectiveHorizon, .s300)
    }

    func testQuotexFrameParserFifo451QueueAndLiveCapturedFormats() async {
        let parser = QuotexFrameParser()

        // 1. Live captured quotes/stream format from iPhone screenshot
        _ = await parser.parseTextFrame("451-[\"quotes/stream\",{\"_placeholder\":true,\"num\":0}]", monotonicArrivalSec: 50.0)
        // 2. Live captured depth/change format from iPhone screenshot
        _ = await parser.parseTextFrame("451-[\"depth/change\",{\"_placeholder\":true,\"num\":0}]", monotonicArrivalSec: 50.1)

        // FIFO order: first binary binds to quotes/stream, second binds to depth/change
        let tickData = Data([0x04]) + Data("[[\"ATOUSD_otc\",1795795414.098,1.2465]]".utf8)
        let tickEvents = await parser.parseBinaryFrame(tickData, monotonicArrivalSec: 50.2)
        if case .tick(let t) = tickEvents.first {
            XCTAssertEqual(t.symbol, "ATOUSD_otc")
            XCTAssertEqual(t.price, 1.2465, accuracy: 1e-6)
        } else {
            XCTFail("Expected parsed tick event")
        }

        let depthData = Data([0x04]) + Data("[[\"ATOUSD_otc\",3]]".utf8)
        let depthEvents = await parser.parseBinaryFrame(depthData, monotonicArrivalSec: 50.3)
        if case .depthSentimentUpdated(let sym, let callRatio) = depthEvents.first {
            XCTAssertEqual(sym, "ATOUSD_otc")
            XCTAssertEqual(callRatio, 0.03, accuracy: 1e-6)
        } else {
            XCTFail("Expected parsed depth sentiment event")
        }
    }

    func testTelemetryHealthMonitorFailClosedKillSwitches() async {
        let monitor = TelemetryHealthMonitor()
        await monitor.recordAuthenticated(at: 100.0)

        // Timeout > 60s without instruments/list -> signalsDisabled
        let timedOut = await monitor.evaluateTimeout(nowMonotonicSec: 165.0, isAuthenticated: true)
        if case .signalsDisabled = timedOut {} else {
            XCTFail("Expected signalsDisabled after 60s without instruments/list")
        }

        // Valid instruments/list restores healthy
        await monitor.recordValidInstrumentsList(at: 170.0)
        let restored = await monitor.currentState()
        XCTAssertEqual(restored, .healthy)

        // Broken Real order telemetry -> riskGuardBlind
        await monitor.recordOrderTelemetryFailure("Missing stake", isDemo: false)
        let blind = await monitor.currentState()
        if case .riskGuardBlind = blind {} else {
            XCTFail("Expected riskGuardBlind on broken Real order telemetry")
        }
    }
}
