import Foundation

/// Experimental `CURRENT_CANDLE` intrabar evaluator (off by default).
///
/// Safety Rules (v1.3):
/// - Hard-blocked on `1m` (30-second broker purchase lockout). Allowed ONLY on `5m`, `30m`, `1h`.
/// - Rate-limited to at most `<= 1 Hz` per `(symbol, timeframe)`.
/// - Evaluates strictly inside the first 20% of the candle duration (60s on 5m, 360s on 30m, 720s on 1h)
///   and never inside a broker purchase lockout.
/// - Requires **3 consecutive 1-second trigger confirmations** (`requiredConsecutiveHits == 3`)
///   in the same direction to filter single-tick spikes.
public actor IntrabarEvaluator {
    public static let requiredConsecutiveHits = 3
    public static let minimumEvaluationIntervalSec = 1.0
    public static let allowedEntryWindowFraction = 0.20

    private struct DebounceKey: Hashable {
        let symbol: String
        let timeframe: Timeframe
    }

    private struct DebounceState {
        var candleOpenTime: TimeInterval
        var lastEvaluatedSec: Double
        var consecutiveHits: Int
        var lastDirection: TradeDirection?
        var alreadyTriggeredForBar: Bool
    }

    private var states: [DebounceKey: DebounceState] = [:]

    public init() {}

    public func reset(symbol: String? = nil) {
        if let symbol {
            states = states.filter { $0.key.symbol != symbol }
        } else {
            states.removeAll()
        }
    }

    /// Evaluates whether an intrabar `CURRENT_CANDLE` trigger has held for 3 consecutive
    /// 1-second checks inside the first 20% window and outside purchase lockout.
    public func evaluateTick(
        symbol: String,
        timeframe: Timeframe,
        candleOpenTime: TimeInterval,
        nowServerEpoch: TimeInterval,
        monotonicSec: Double,
        isCutoffLocked: Bool,
        isThermalPaused: Bool,
        proposal: TechnicalSetupProposal?
    ) -> TechnicalSetupProposal? {
        // Hard-block on 1m and when paused by thermal tier (.serious/.critical) or lockout
        guard EntryMode.currentCandle.isAllowed(for: timeframe),
              !isCutoffLocked,
              !isThermalPaused
        else {
            return nil
        }

        let elapsed = nowServerEpoch - candleOpenTime
        let maxWindow = TimeInterval(timeframe.rawValue) * Self.allowedEntryWindowFraction
        guard elapsed >= 0, elapsed <= maxWindow else {
            return nil
        }

        let key = DebounceKey(symbol: symbol, timeframe: timeframe)
        var state = states[key] ?? DebounceState(
            candleOpenTime: candleOpenTime,
            lastEvaluatedSec: -Double.infinity,
            consecutiveHits: 0,
            lastDirection: nil,
            alreadyTriggeredForBar: false
        )

        if abs(state.candleOpenTime - candleOpenTime) > 0.5 {
            state = DebounceState(
                candleOpenTime: candleOpenTime,
                lastEvaluatedSec: -Double.infinity,
                consecutiveHits: 0,
                lastDirection: nil,
                alreadyTriggeredForBar: false
            )
        }

        if state.alreadyTriggeredForBar {
            return nil
        }

        // Enforce <= 1 Hz rate limit
        if (monotonicSec - state.lastEvaluatedSec) < (Self.minimumEvaluationIntervalSec - 1e-6) {
            return nil
        }
        state.lastEvaluatedSec = monotonicSec

        guard let proposal else {
            state.consecutiveHits = 0
            state.lastDirection = nil
            states[key] = state
            return nil
        }

        if state.lastDirection == proposal.direction {
            state.consecutiveHits += 1
        } else {
            state.lastDirection = proposal.direction
            state.consecutiveHits = 1
        }

        if state.consecutiveHits >= Self.requiredConsecutiveHits {
            state.alreadyTriggeredForBar = true
            states[key] = state
            return proposal
        }

        states[key] = state
        return nil
    }
}
