import Foundation

/// Anti-Repaint Locked Signal & Arming State Machine (KairOS v2).
///
/// Guarantees:
/// - Separates lookup key `ActiveLockScope(symbol, timeframe, expiryMode, durationSec, sessionEpoch)`
///   (timestamp-free) from immutable `SignalKey(..., anchorEpochSec: Int64, sessionEpoch: UInt64)`.
/// - While `serverNow < locked.targetExpiryEpochSec`, re-evaluations for the same `ActiveLockScope`
///   NEVER overwrite or repaint the locked signal, even in rolling `TIMER` mode.
/// - Epoch fencing (`switchEpoch(_:)`) synchronously invalidates locks from prior symbols/accounts.
/// - Explicit user **Reset** (`resetActiveLock()`) clears the lock immediately.
/// - Retires legacy `confirmNextCandle` in favor of `lockSignal(_:serverNow:)`.
public actor ArmingStateMachine {
    public static let lateTickSlippageSigmaFactor = 0.35

    private var state: ArmingState = .idle
    private var activeLocks: [ActiveLockScope: LockedSignal] = [:]
    private var currentSessionEpoch: UInt64 = 0

    public init() {}

    public func currentState() -> ArmingState {
        state
    }

    public func currentEpoch() -> UInt64 {
        currentSessionEpoch
    }

    /// Advances the session epoch fence, discarding locks belonging to previous contexts.
    @discardableResult
    public func switchEpoch(_ newEpoch: UInt64) -> ArmingState {
        if newEpoch > currentSessionEpoch {
            currentSessionEpoch = newEpoch
            activeLocks = activeLocks.filter { $0.key.sessionEpoch == newEpoch }
            state = .idle
        }
        return state
    }

    /// Explicit user Reset tap: clears active locks and returns FSM to `.idle`.
    @discardableResult
    public func resetActiveLock() -> ArmingState {
        activeLocks.removeAll(keepingCapacity: true)
        state = .idle
        return state
    }

    public func activeLock(for scope: ActiveLockScope, serverNow: TimeInterval) -> LockedSignal? {
        guard let existing = activeLocks[scope] else { return nil }
        guard serverNow < existing.targetExpiryEpochSec else { return nil }
        return existing
    }

    public func allActiveLocks() -> [LockedSignal] {
        Array(activeLocks.values)
    }

    /// Locks a validated KairOS v2 signal immutably until `targetExpiryEpochSec` (or explicit Reset/epoch switch).
    /// If an unexpired lock already exists for `signal.scope`, returns the existing lock without repainting.
    @discardableResult
    public func lockSignal(_ signal: LockedSignal, serverNow: TimeInterval) -> ArmingState {
        guard signal.key.sessionEpoch >= currentSessionEpoch else {
            return state
        }
        let scope = signal.scope
        if let existing = activeLocks[scope], serverNow < existing.targetExpiryEpochSec {
            state = .lockedSignal(existing)
            return state
        }
        activeLocks[scope] = signal
        state = .lockedSignal(signal)
        return state
    }

    /// Updates only the mutable `safeMargin` badge on an already-locked signal (never alters direction/P_ref/tier).
    public func updateSafeMargin(for key: SignalKey, safeMargin: SafeMarginState) -> LockedSignal? {
        let scope = key.scope
        guard var locked = activeLocks[scope], locked.key == key else { return nil }
        locked.safeMargin = safeMargin
        activeLocks[scope] = locked
        if case .lockedSignal(let current) = state, current.key == key {
            state = .lockedSignal(locked)
        }
        return locked
    }

    /// Expires any locks whose `targetExpiryEpochSec <= nowServerEpoch` (including sleep/background catch-up),
    /// returning expired signals for grading and transitioning FSM to `.idle`.
    public func expireLocksIfElapsed(nowServerEpoch: TimeInterval) -> [LockedSignal] {
        var expired: [LockedSignal] = []
        for (scope, locked) in activeLocks where nowServerEpoch >= locked.targetExpiryEpochSec {
            expired.append(locked)
            activeLocks.removeValue(forKey: scope)
        }

        if case .lockedSignal(let current) = state, nowServerEpoch >= current.targetExpiryEpochSec {
            state = .idle
        } else if case .confirmed(_, let endsAt) = state, nowServerEpoch >= endsAt {
            state = .scanning
        }
        return expired
    }

    // MARK: - Non-Overriding Status Transitions

    @discardableResult
    public func setLoadingHistory(loaded: Int, target: Int) -> ArmingState {
        if hasActiveLockedState { return state }
        state = .loadingHistory(loaded: loaded, target: target)
        return state
    }

    @discardableResult
    public func setAutoScrolling(attempt: Int) -> ArmingState {
        if hasActiveLockedState { return state }
        state = .autoScrolling(attempt: attempt)
        return state
    }

    @discardableResult
    public func setManualScrollRequired(loaded: Int, target: Int) -> ArmingState {
        if hasActiveLockedState { return state }
        state = .manualScrollRequired(loaded: loaded, target: target)
        return state
    }

    @discardableResult
    public func setScanning(phase: ScanPhase) -> ArmingState {
        if hasActiveLockedState { return state }
        state = .scanningPhase(phase)
        return state
    }

    @discardableResult
    public func setNoSignalFound(_ reason: NoSignalReason) -> ArmingState {
        if hasActiveLockedState { return state }
        state = .noSignalFound(reason)
        return state
    }

    @discardableResult
    public func setBlocked(_ reason: BlockReason, forceOverride: Bool = false) -> ArmingState {
        if !forceOverride && hasActiveLockedState { return state }
        state = .blocked(reason)
        return state
    }

    // MARK: - Compatibility Helpers

    public func enterDisciplineMode(reason: String) {
        if hasActiveLockedState { return }
        state = .disciplineTelemetryOnly(reason: reason)
    }

    public func returnToScanning() {
        if hasActiveLockedState { return }
        state = .scanning
    }

    /// Transitions `scanning -> arming` for `NEXT_CANDLE` setups at T-minus window.
    public func beginArming(candidate: SignalCandidate, secondsToClose: Int) -> ArmingState {
        if hasActiveLockedState { return state }
        state = .arming(candidate: candidate, secondsToClose: max(0, secondsToClose))
        return state
    }

    /// Confirms an experimental `CURRENT_CANDLE` signal directly after 3-second debounce (hard-blocked on <= 1m).
    public func confirmCurrentCandle(
        candidate: SignalCandidate,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        guard candidate.bucket.signalTimeframe.rawValue > 60 else { return state }
        if hasActiveLockedState { return state }
        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    /// Mid-flight active/selected pair change: aborts ARMING cleanly; never alters active locked/confirmed window.
    public func onSelectedPairChanged() -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            state = .aborted(symbol: candidate.bucket.symbol, reason: "pair changed")
        case .confirmed, .lockedSignal:
            break
        default:
            break
        }
        return state
    }

    /// Mid-flight enabled timeframe or entry-mode change: aborts ARMING cleanly; never alters active locked/confirmed window.
    public func onTimeframeOrEntryModeChanged() -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            state = .aborted(symbol: candidate.bucket.symbol, reason: "settings changed")
        case .confirmed, .lockedSignal:
            break
        default:
            break
        }
        return state
    }

    /// Expires a legacy `confirmed` or v2 `lockedSignal` window once elapsed.
    public func expireWindowIfElapsed(nowServerEpoch: TimeInterval) -> ArmingState {
        _ = expireLocksIfElapsed(nowServerEpoch: nowServerEpoch)
        return state
    }

    private var hasActiveLockedState: Bool {
        switch state {
        case .confirmed, .lockedSignal:
            return true
        default:
            return false
        }
    }

    public static func executionWindowSeconds(for timeframe: Timeframe) -> TimeInterval {
        switch timeframe {
        case .s5: return 2.0
        case .s30: return 3.0
        case .m1: return 3.0
        case .m2, .m3: return 6.0
        case .m5, .m10: return 10.0
        case .m30, .h1: return 30.0
        }
    }

    /// Recommended T-minus arming threshold in seconds for `NEXT_CANDLE`.
    public static func armingThresholdSeconds(
        for timeframe: Timeframe,
        thermalState: ProcessInfo.ThermalState
    ) -> Int {
        switch timeframe {
        case .s5:
            return 1
        case .s30:
            return 3
        case .m1:
            return (thermalState == .serious || thermalState == .critical) ? 3 : 5
        case .m2, .m3:
            return 6
        case .m5, .m10, .m30, .h1:
            return 10
        }
    }
}
