import Foundation

/// Signal arming & confirmation state machine enforcing:
/// - `NEXT_CANDLE`: `scanning -> arming` (captures `armPrice`, T-5s/T-3s on 1m, T-10s on 5m/30m/1h)
///   `-> confirmed` (after `candleClose + 150 ms` grace with **Late-Tick Slippage Cancel Guard**:
///   aborts as `"Missed Entry — Skipped"` if `abs(currentPrice - armPrice) > 0.35 * sigma_ewma * armPrice`).
/// - `CURRENT_CANDLE`: skips T-minus arming; transitions straight to `confirmed` after 3s debounce
///   with bounded execution windows (10s on 5m, 30s on 30m/1h).
/// - Clean mid-flight aborts on `"pair changed"` or `"settings changed"` during `arming`;
///   NEVER alters or cancels an active executable `confirmed` window mid-flight.
public actor ArmingStateMachine {
    public static let lateTickSlippageSigmaFactor = 0.35

    private var state: ArmingState = .scanning

    public init() {}

    public func currentState() -> ArmingState {
        state
    }

    public func enterDisciplineMode(reason: String) {
        if case .confirmed = state { return }
        state = .disciplineTelemetryOnly(reason: reason)
    }

    public func returnToScanning() {
        state = .scanning
    }

    /// Transitions `scanning -> arming` for `NEXT_CANDLE` setups at T-minus window.
    public func beginArming(candidate: SignalCandidate, secondsToClose: Int) -> ArmingState {
        if case .confirmed = state {
            return state // Never override active CONFIRMED window
        }
        state = .arming(candidate: candidate, secondsToClose: max(0, secondsToClose))
        return state
    }

    /// Confirms a `NEXT_CANDLE` signal after `candleClose + 150 ms`, enforcing the v1.3
    /// Late-Tick Slippage Cancel Guard against the captured `armReferencePrice`.
    public func confirmNextCandle(
        candidate: SignalCandidate,
        currentPrice: Double,
        sigmaEWMA: Double,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        if let armPrice = candidate.armReferencePrice, armPrice > 0, sigmaEWMA > 0 {
            let maxAllowedSlippage = Self.lateTickSlippageSigmaFactor * sigmaEWMA * armPrice
            if abs(currentPrice - armPrice) > maxAllowedSlippage {
                state = .aborted(symbol: candidate.bucket.symbol, reason: "Missed Entry — Skipped")
                return state
            }
        }

        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    /// Confirms an experimental `CURRENT_CANDLE` signal directly after 3-second debounce.
    public func confirmCurrentCandle(
        candidate: SignalCandidate,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        guard candidate.bucket.signalTimeframe != .m1 else { return state }
        if case .confirmed = state { return state }
        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    /// Mid-flight active/selected pair change: aborts ARMING cleanly; never alters CONFIRMED.
    public func onSelectedPairChanged() -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            state = .aborted(symbol: candidate.bucket.symbol, reason: "pair changed")
        case .confirmed:
            break // Executable CONFIRMED window is never altered mid-flight
        default:
            break
        }
        return state
    }

    /// Mid-flight enabled timeframe or entry-mode change: aborts ARMING cleanly; never alters CONFIRMED.
    public func onTimeframeOrEntryModeChanged() -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            state = .aborted(symbol: candidate.bucket.symbol, reason: "settings changed")
        case .confirmed:
            break // Executable CONFIRMED window is never altered mid-flight
        default:
            break
        }
        return state
    }

    /// Expires a `confirmed` window once `nowServerEpoch >= executionWindowEndsAt`.
    public func expireWindowIfElapsed(nowServerEpoch: TimeInterval) -> ArmingState {
        if case .confirmed(_, let endsAt) = state, nowServerEpoch >= endsAt {
            state = .scanning
        }
        return state
    }

    public static func executionWindowSeconds(for timeframe: Timeframe) -> TimeInterval {
        switch timeframe {
        case .m1: return 3.0
        case .m5: return 10.0
        case .m30, .h1: return 30.0
        }
    }

    /// Recommended T-minus arming threshold in seconds for `NEXT_CANDLE`.
    public static func armingThresholdSeconds(
        for timeframe: Timeframe,
        thermalState: ProcessInfo.ThermalState
    ) -> Int {
        switch timeframe {
        case .m1:
            return (thermalState == .serious || thermalState == .critical) ? 3 : 5
        case .m5, .m30, .h1:
            return 10
        }
    }
}
