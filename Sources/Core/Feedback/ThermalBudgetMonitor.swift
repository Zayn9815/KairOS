import Foundation
import Observation

public struct ThermalPolicy: Sendable, Equatable {
    public let state: ProcessInfo.ThermalState
    public let maxActivePairsCap: Int
    public let allowSparklines: Bool
    public let allowLiquidGlass: Bool
    public let allowAnimations: Bool
    public let allowCurrentCandle: Bool
    public let allowPiP: Bool
    public let pipCountdownHz: Int
    public let bootstrapPathBudget: Int
    public let label: String

    public static func forState(_ state: ProcessInfo.ThermalState) -> ThermalPolicy {
        switch state {
        case .nominal:
            return ThermalPolicy(
                state: .nominal,
                maxActivePairsCap: 5,
                allowSparklines: true,
                allowLiquidGlass: true,
                allowAnimations: true,
                allowCurrentCandle: true,
                allowPiP: true,
                pipCountdownHz: 1,
                bootstrapPathBudget: 10_000,
                label: "Nominal"
            )
        case .fair:
            return ThermalPolicy(
                state: .fair,
                maxActivePairsCap: 3,
                allowSparklines: false,
                allowLiquidGlass: true,
                allowAnimations: true,
                allowCurrentCandle: true,
                allowPiP: true,
                pipCountdownHz: 1,
                bootstrapPathBudget: 2_500,
                label: "Fair (Cap 3)"
            )
        case .serious:
            return ThermalPolicy(
                state: .serious,
                maxActivePairsCap: 2,
                allowSparklines: false,
                allowLiquidGlass: false,
                allowAnimations: false,
                allowCurrentCandle: false,
                allowPiP: true,
                pipCountdownHz: 0,
                bootstrapPathBudget: 0,
                label: "Serious (Cap 2 • Flat UI)"
            )
        case .critical:
            return ThermalPolicy(
                state: .critical,
                maxActivePairsCap: 1,
                allowSparklines: false,
                allowLiquidGlass: false,
                allowAnimations: false,
                allowCurrentCandle: false,
                allowPiP: false,
                pipCountdownHz: 0,
                bootstrapPathBudget: 0,
                label: "Critical (Focus Only)"
            )
        @unknown default:
            return ThermalPolicy.forState(.fair)
        }
    }

    public func effectiveActivePairCap(userSelectionCount: Int) -> Int {
        min(max(1, userSelectionCount), maxActivePairsCap)
    }
}

/// 4-tier `ProcessInfo.thermalState` publisher enforcing `min(userSelectionCount, thermalTierCap)`.
@MainActor
@Observable
public final class ThermalBudgetMonitor {
    public private(set) var policy: ThermalPolicy
    private nonisolated(unsafe) var observer: (any NSObjectProtocol)?

    public init(initialState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) {
        self.policy = ThermalPolicy.forState(initialState)
        self.observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    deinit {
        if let token = observer {
            NotificationCenter.default.removeObserver(token)
        }
    }

    public func stop() {
        if let token = observer {
            NotificationCenter.default.removeObserver(token)
            observer = nil
        }
    }

    public func refresh() {
        let next = ThermalPolicy.forState(ProcessInfo.processInfo.thermalState)
        if self.policy != next {
            self.policy = next
        }
    }

    public func applySimulatedState(_ state: ProcessInfo.ThermalState) {
        let next = ThermalPolicy.forState(state)
        if self.policy != next {
            self.policy = next
        }
    }
}
