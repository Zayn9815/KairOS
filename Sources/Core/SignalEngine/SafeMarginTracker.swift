import Foundation

/// Per-`SignalKey` monotone-terminal Safe Entry Margin & Invalidation tracker (KairOS v2).
///
/// Guarantees:
/// - Immutable `P_ref = lockedSignal.referencePrice` for the entire lifetime of `SignalKey`.
/// - `.invalidated` (`minAdverseDeltaATR < -0.60`) and `.cutoffLocked` (`remainingSec <= 30.0` on `.time`)
///   are permanently latched per `SignalKey` and NEVER revert on subsequent price bounce-back.
/// - Applies `0.05 * ATR` hysteresis across exhaustive price zones (`deepPullbackCaution`, `optimal`,
///   `marginal(targetPrice:)`, `doNotChase`).
public actor SafeMarginTracker {
    public static let hysteresisATR: Double = 0.05
    public static let invalidationThresholdATR: Double = -0.60
    public static let deepPullbackThresholdATR: Double = -0.45
    public static let optimalUpperThresholdATR: Double = 0.15
    public static let marginalUpperThresholdATR: Double = 0.28
    public static let marginalPullbackTargetATR: Double = 0.08
    public static let hardCutoffSeconds: TimeInterval = 30.0
    public static let closingSoonSeconds: TimeInterval = 32.0
    public static let maxElapsedEntryFraction: Double = 0.50

    private struct KeyState {
        var minAdverseDeltaATR: Double
        var terminalState: SafeMarginState?
        var lastZone: SafeMarginState
    }

    private var statesByKey: [SignalKey: KeyState] = [:]
    private var activeSessionEpoch: UInt64 = 0

    public init() {}

    public func switchEpoch(_ newEpoch: UInt64) {
        if newEpoch > activeSessionEpoch {
            activeSessionEpoch = newEpoch
            statesByKey = statesByKey.filter { $0.key.sessionEpoch == newEpoch }
        }
    }

    public func clear(key: SignalKey) {
        statesByKey.removeValue(forKey: key)
    }

    public func clearAll() {
        statesByKey.removeAll(keepingCapacity: true)
    }

    /// Evaluates and updates the live `SafeMarginState` for `signal` at `currentPrice` and `serverNow`.
    public func evaluate(
        signal: LockedSignal,
        currentPrice: Double,
        serverNow: TimeInterval
    ) -> SafeMarginState {
        guard currentPrice.isFinite, currentPrice > 0 else {
            return statesByKey[signal.key]?.lastZone ?? signal.safeMargin
        }

        var st = statesByKey[signal.key] ?? KeyState(
            minAdverseDeltaATR: 0.0,
            terminalState: signal.safeMargin.isTerminal ? signal.safeMargin : nil,
            lastZone: signal.safeMargin
        )

        // 1. Permanent monotone-terminal latch check
        if let terminal = st.terminalState {
            return terminal
        }

        // 2. Effective ATR with ultra-short scaling (sqrt(expirySec / barSec) on 5s/30s)
        let pRef = signal.referencePrice
        let rawATR = (signal.atr14.isFinite && signal.atr14 > 0) ? signal.atr14 : (pRef * 1e-5)
        var effATR = max(rawATR, pRef * 1e-5)
        if signal.timeframe.isUltraShortManualOnly {
            let ratio = Double(max(1, signal.durationSec)) / Double(max(1, signal.timeframe.rawValue))
            effATR *= sqrt(max(1.0, ratio))
        }

        // 3. Signed excursion deltaATR (positive = price moved in signal direction, negative = adverse)
        let d = signal.direction.sign
        let deltaATR = d * (currentPrice - pRef) / effATR
        if deltaATR < st.minAdverseDeltaATR {
            st.minAdverseDeltaATR = deltaATR
        }

        // 4. Permanent Invalidation latch (< -0.60 ATR adverse excursion)
        if st.minAdverseDeltaATR < Self.invalidationThresholdATR {
            st.terminalState = .invalidated
            st.lastZone = .invalidated
            statesByKey[signal.key] = st
            return .invalidated
        }

        // 5. Time / Cutoff / Elapsed checks
        let remainingSec = signal.targetExpiryEpochSec - serverNow
        if signal.expiryMode == .time && !signal.expiryHorizon.isManualSpotOnly {
            if remainingSec <= Self.hardCutoffSeconds {
                st.terminalState = .cutoffLocked
                st.lastZone = .cutoffLocked
                statesByKey[signal.key] = st
                return .cutoffLocked
            }
            if remainingSec <= Self.closingSoonSeconds {
                let remInt = max(1, Int(ceil(remainingSec)))
                st.lastZone = .closingSoon(remainingSec: remInt)
                statesByKey[signal.key] = st
                return .closingSoon(remainingSec: remInt)
            }
        }

        let duration = max(1.0, Double(signal.durationSec))
        let elapsedFraction = max(0.0, (serverNow - signal.tradeStartEpochSec) / duration)
        if elapsedFraction > Self.maxElapsedEntryFraction {
            st.lastZone = .expiredWaitNext
            statesByKey[signal.key] = st
            return .expiredWaitNext
        }

        // 6. Exhaustive Price Zones with 0.05 * ATR hysteresis
        let targetPrice = pRef + (d * Self.marginalPullbackTargetATR * effATR)
        let nextZone = classifyZoneWithHysteresis(
            deltaATR: deltaATR,
            previousZone: st.lastZone,
            marginalTargetPrice: targetPrice
        )
        st.lastZone = nextZone
        statesByKey[signal.key] = st
        return nextZone
    }

    private func classifyZoneWithHysteresis(
        deltaATR: Double,
        previousZone: SafeMarginState,
        marginalTargetPrice: Double
    ) -> SafeMarginState {
        let h = Self.hysteresisATR

        switch previousZone {
        case .deepPullbackCaution:
            if deltaATR < Self.deepPullbackThresholdATR + h {
                return .deepPullbackCaution
            }
        case .optimal:
            if deltaATR >= Self.deepPullbackThresholdATR - h && deltaATR <= Self.optimalUpperThresholdATR + h {
                return .optimal
            }
        case .marginal:
            if deltaATR > Self.optimalUpperThresholdATR - h && deltaATR <= Self.marginalUpperThresholdATR + h {
                return .marginal(targetPrice: marginalTargetPrice)
            }
        case .doNotChase:
            if deltaATR > Self.marginalUpperThresholdATR - h {
                return .doNotChase
            }
        default:
            break
        }

        if deltaATR < Self.deepPullbackThresholdATR {
            return .deepPullbackCaution
        }
        if deltaATR <= Self.optimalUpperThresholdATR {
            return .optimal
        }
        if deltaATR <= Self.marginalUpperThresholdATR {
            return .marginal(targetPrice: marginalTargetPrice)
        }
        return .doNotChase
    }
}
