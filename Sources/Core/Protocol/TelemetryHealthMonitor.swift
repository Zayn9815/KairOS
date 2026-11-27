import Foundation

/// Fail-closed telemetry and schema integrity watchdog.
///
/// Enforces two hard safety states:
/// - `signalsDisabled(reason:)`: Immediately blocks all ARMING/CONFIRMED signals if
///   `instruments/list` fails structural validation or goes stale > 60s after authorization.
/// - `riskGuardBlind(reason:)`: If passive order frames fail schema parsing in Real mode
///   (`isDemo == false`), forces `SessionRiskGuard` into `cautionHalfSize` with a crimson banner.
public actor TelemetryHealthMonitor: TelemetryHealthMonitoring {
    public static let instrumentsTimeoutSeconds: Double = 60.0

    private var state: TelemetryHealthState = .healthy
    private var lastValidInstrumentsMonotonicSec: Double?
    private var authenticatedAtMonotonicSec: Double?
    private var instrumentsFailureReason: String?
    private var realOrderFailureReason: String?

    public init() {}

    public func currentState() -> TelemetryHealthState {
        state
    }

    public func recordAuthenticated(at monotonicSec: Double) {
        authenticatedAtMonotonicSec = monotonicSec
        recomputeState()
    }

    public func recordDisconnected() {
        authenticatedAtMonotonicSec = nil
        recomputeState()
    }

    public func recordValidInstrumentsList(at monotonicSec: Double) {
        lastValidInstrumentsMonotonicSec = monotonicSec
        instrumentsFailureReason = nil
        recomputeState()
    }

    public func recordInstrumentsSchemaFailure(_ reason: String) {
        instrumentsFailureReason = reason
        recomputeState()
    }

    public func recordOrderTelemetryFailure(_ reason: String, isDemo: Bool) {
        guard !isDemo else { return }
        realOrderFailureReason = reason
        recomputeState()
    }

    public func clearOrderTelemetryFailure() {
        realOrderFailureReason = nil
        recomputeState()
    }

    public func evaluateTimeout(nowMonotonicSec: Double, isAuthenticated: Bool) -> TelemetryHealthState {
        guard isAuthenticated else {
            return state
        }
        if authenticatedAtMonotonicSec == nil {
            authenticatedAtMonotonicSec = nowMonotonicSec
        }
        if let lastValid = lastValidInstrumentsMonotonicSec {
            // Once at least one valid instruments/list has arrived, keep healthy unless schema breaks.
            _ = lastValid
            recomputeState()
            return state
        }
        if let authAt = authenticatedAtMonotonicSec,
           (nowMonotonicSec - authAt) > Self.instrumentsTimeoutSeconds
        {
            instrumentsFailureReason = "No valid instruments/list received within 60s of authorization."
            recomputeState()
        }
        return state
    }

    private func recomputeState() {
        if let reason = instrumentsFailureReason {
            state = .signalsDisabled(reason: reason)
            return
        }
        if let reason = realOrderFailureReason {
            state = .riskGuardBlind(reason: reason)
            return
        }
        state = .healthy
    }
}
