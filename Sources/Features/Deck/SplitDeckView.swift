import SwiftUI
import WebKit

/// Primary Split-Deck execution workspace:
/// - Mounts `SapphireAtmosphereBackground` behind an unconditionally mounted, `.equatable()`
///   `IsolatedQuotexWebViewHost` at the base of `ZStack` (zero `WKWebView` reparenting or `updateUIView` churn).
/// - Overlays `FloatingHUDOverlayView` with pass-through hit-testing preserving 78%–86% chart visibility.
@MainActor
public struct SplitDeckView: View {
    public let orchestrator: SignalOrchestrator
    public let bridgeController: QuotexBridgeController
    public let pipCoordinator: PiPHUDCoordinator
    public let marketDataStore: MarketDataStore
    public let thermalPolicy: ThermalPolicy
    public let onOpenDrawer: (ActiveHUDDrawer) -> Void
    public let onSelectTab: (KairosTab) -> Void

    public init(
        orchestrator: SignalOrchestrator,
        bridgeController: QuotexBridgeController,
        pipCoordinator: PiPHUDCoordinator,
        marketDataStore: MarketDataStore,
        thermalPolicy: ThermalPolicy,
        onOpenDrawer: @escaping (ActiveHUDDrawer) -> Void,
        onSelectTab: @escaping (KairosTab) -> Void
    ) {
        self.orchestrator = orchestrator
        self.bridgeController = bridgeController
        self.pipCoordinator = pipCoordinator
        self.marketDataStore = marketDataStore
        self.thermalPolicy = thermalPolicy
        self.onOpenDrawer = onOpenDrawer
        self.onSelectTab = onSelectTab
    }

    public var body: some View {
        ZStack {
            SapphireAtmosphereBackground(thermalState: thermalPolicy.state)

            IsolatedQuotexWebViewHost(bridgeController: bridgeController)
                .equatable()
                .ignoresSafeArea(.container, edges: .bottom)

            FloatingHUDOverlayView(
                orchestrator: orchestrator,
                bridgeController: bridgeController,
                pipCoordinator: pipCoordinator,
                marketDataStore: marketDataStore,
                thermalPolicy: thermalPolicy,
                onOpenDrawer: onOpenDrawer,
                onSelectTab: onSelectTab
            )
        }
    }
}

/// Strictly isolated `WKWebView` host holding ONLY `let bridgeController: QuotexBridgeController`
/// with zero `@Environment`/`@Observable` reads in `body` and explicit pointer-identity `Equatable`.
private struct IsolatedQuotexWebViewHost: View, Equatable {
    let bridgeController: QuotexBridgeController

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bridgeController === rhs.bridgeController
    }

    var body: some View {
        QuotexDirectWebView(bridgeController: bridgeController)
    }
}

private struct QuotexDirectWebView: UIViewRepresentable {
    let bridgeController: QuotexBridgeController

    func makeUIView(context: Context) -> WKWebView {
        bridgeController.makeOrReuseWebView()
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// User-friendly Signal & Quant Diagnostics Sheet driven directly by KairOS v2 `ArmingState` / `LockedSignal`
/// (zero `LiveSignalReadout` shim).
@MainActor
public struct SignalDiagnosticCardSheet: View {
    public let diagnostics: PairLiveDiagnostics?
    public let lockedSignal: LockedSignal?
    public let signal: SignalCandidate?
    public let armingState: ArmingState
    public let riskState: SessionRiskState
    public let clockSyncStatus: ClockSyncStatus
    public let expiryValidation: ExpiryValidationResult?
    public let thermalState: ProcessInfo.ThermalState

    @Environment(\.dismiss) private var dismiss

    public init(
        diagnostics: PairLiveDiagnostics?,
        lockedSignal: LockedSignal? = nil,
        signal: SignalCandidate?,
        armingState: ArmingState,
        riskState: SessionRiskState,
        clockSyncStatus: ClockSyncStatus,
        expiryValidation: ExpiryValidationResult?,
        thermalState: ProcessInfo.ThermalState
    ) {
        self.diagnostics = diagnostics
        self.lockedSignal = lockedSignal
        self.signal = signal
        self.armingState = armingState
        self.riskState = riskState
        self.clockSyncStatus = clockSyncStatus
        self.expiryValidation = expiryValidation
        self.thermalState = thermalState
    }

    private var summaryTuple: (headline: String, subtitle: String, color: Color, expiryLabel: String, confluencePct: Int, modeTag: String) {
        if let locked = lockedSignal,
           diagnostics == nil || locked.symbol == diagnostics?.symbol
        {
            let isCall = locked.direction == .call
            return (
                isCall ? "CALL ▲" : "PUT ▼",
                locked.isDemoWarmupUncalibrated
                    ? "DEMO WARMUP (N=\(locked.sampleCount)/30 • Uncalibrated)"
                    : String(format: "%@ • EV %+.1f%% • %@", locked.tier.displayLabel, locked.expectedValue * 100.0, locked.safeMargin.badgeLabel),
                isCall ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut,
                locked.expiryHorizon.displayLabel,
                locked.confluencePct,
                locked.isDemoWarmupUncalibrated ? "Demo Warmup" : "Locked v2"
            )
        }
        switch armingState {
        case .blocked(let reason):
            return ("BLOCKED", reason.displayLabel, ArcticGlassTheme.crimsonPut, "—", 0, "Vetoed")
        case .noSignalFound(let reason):
            return ("NO SIGNAL FOUND", reason.displayLabel, ArcticGlassTheme.arcticCyan, "—", 0, "Standby")
        case .manualScrollRequired(let loaded, let target):
            return ("SCROLL CHART", "Drag chart left to load \(loaded)/\(target) bars", ArcticGlassTheme.arcticAmber, "—", 0, "History")
        case .loadingHistory(let loaded, let target):
            return ("LOADING HISTORY", "Loaded \(loaded)/\(target) closed bars", ArcticGlassTheme.arcticCyan, "—", 0, "History")
        case .disciplineTelemetryOnly(let reason):
            return ("DISCIPLINE", reason, ArcticGlassTheme.arcticCyan, "—", 0, "Shadow")
        default:
            return (
                "SCANNING",
                "Evaluating 5-family orthogonal confluence",
                ArcticGlassTheme.arcticCyan,
                expiryValidation?.effectiveHorizon.displayLabel ?? "1m",
                0,
                "Calibrating"
            )
        }
    }

    public var body: some View {
        let info = summaryTuple

        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)
                ScrollView {
                    VStack(spacing: 12) {
                        ArcticGlassCard(cornerRadius: 18, thermalState: thermalState, accentBorder: info.color) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(info.headline)
                                        .font(.system(size: 18, weight: .black, design: .rounded))
                                        .foregroundStyle(info.color)
                                    Spacer()
                                    InfoTipButton(topic: .signalBanner)
                                }
                                Text(info.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                HStack {
                                    kvPill("Expiry", info.expiryLabel)
                                    if info.confluencePct > 0 {
                                        kvPill("Confluence", "\(info.confluencePct)%")
                                    }
                                    kvPill("Status", info.modeTag)
                                }
                            }
                        }

                        if let diag = diagnostics {
                            ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text(diag.displayName)
                                            .font(.system(size: 16, weight: .bold, design: .rounded))
                                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                                        Text(diag.marketKind.displayLabel)
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(diag.marketKind == .otc ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)
                                        Spacer()
                                        Text(String(format: "%.5f", diag.lastPrice))
                                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(ArcticGlassTheme.mintCall)
                                    }
                                    Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))
                                    kvRow("Tick Source", diag.tickSource.rawValue)
                                    kvRow("Payout (Turbo / Std)", "\(Int(diag.turboPayoutPct))% / \(Int(diag.standardPayoutPct))%")
                                    kvRow("Collected Candles", "\(diag.barsCollectedM1) (1m) • \(diag.barsCollectedM5) (5m)")
                                    kvRow("Setup Quality", signal.map { String(format: "%.0f / 100", $0.setupQualityScore) } ?? "Warming up")
                                    kvRow("Calibrated EV", signal.map { String(format: "%+.2f%%", $0.expectedValue * 100.0) } ?? "Pending shadow N")
                                }
                            }

                            if let regime = diag.regime {
                                ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Text("Market Regime, Kalman & OU Half-Life")
                                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                                .foregroundStyle(ArcticGlassTheme.arcticCyan)
                                            Spacer()
                                            InfoTipButton(topic: .regimeAndOU)
                                        }
                                        kvRow("Regime", regime.regime.rawValue.uppercased())
                                        kvRow("Hurst H(2)", String(format: "%.3f", regime.hurstH2))
                                        kvRow("Lo-MacKinlay VR(4) / Z*(4)", String(format: "%.3f / %+.2f", regime.varianceRatio4, regime.zStar4))
                                        kvRow("CHOP(14)", String(format: "%.1f", regime.chop14))
                                        HStack {
                                            Text("Pin-Risk Kill-Switch")
                                                .font(.system(size: 12))
                                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                                            InfoTipButton(topic: .pinRisk, iconSize: 13)
                                            Spacer()
                                            Text(regime.isPinRiskBlocked ? "BLOCKED (FLAT)" : "CLEAR")
                                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                                .foregroundStyle(regime.isPinRiskBlocked ? ArcticGlassTheme.crimsonPut : ArcticGlassTheme.mintCall)
                                        }
                                        kvRow("OU Half-Life", regime.ouHalfLifeBars.map { String(format: "%.2f bars", $0) } ?? "N/A")
                                        kvRow("UTC Session", regime.session.rawValue)
                                    }
                                }
                            }

                            if diag.marketKind == .otc {
                                ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Text("OTC Toxic Radar & Crowd-Trap Shield")
                                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                                .foregroundStyle(ArcticGlassTheme.arcticAmber)
                                            Spacer()
                                            InfoTipButton(topic: .toxicRadar)
                                            InfoTipButton(topic: .crowdTrap)
                                        }
                                        if let toxic = diag.toxicReading {
                                            kvRow("Toxic Score", String(format: "%.0f / 100 (%@)", toxic.score, toxic.band.rawValue.uppercased()))
                                            kvRow("Last-5s Reversals (L5R)", String(format: "%.1f%%", toxic.l5rRate * 100))
                                            kvRow("Wick-to-Body Ratio", String(format: "%.2f", toxic.wickBodyRatio))
                                            kvRow("5-pt Payout Drop Guard", toxic.payoutCompressionOverrideActive ? "ACTIVE (AUTO-SKIP)" : "Clear")
                                        } else {
                                            Text("Toxic Radar activates once 25 closed candles are built.")
                                                .font(.system(size: 11))
                                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                                        }
                                        if let crowd = diag.crowdTrapReading {
                                            kvRow("Retail CALL Herd", crowd.crowdCallRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "Waiting for depth/change")
                                            kvRow("Crowd Herd Veto (>70%)", (crowd.isSentimentVetoedForCall || crowd.isSentimentVetoedForPut) ? "ACTIVE" : "Clear")
                                            kvRow(".000/.500 Round Pin Guard", crowd.isRoundNumberPinRisk ? "Sweep Reclaim Required" : "Clear")
                                        }
                                    }
                                }
                            }
                        } else {
                            ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                Text("Waiting for live ticks from your open Quotex chart...")
                                    .font(.system(size: 14))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Live Signal & Math")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        .fontWeight(.bold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func kvPill(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(ArcticGlassTheme.canvasTop.opacity(0.75)))
    }

    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 12))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(ArcticGlassTheme.textPrimary)
        }
    }
}
