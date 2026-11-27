import SwiftUI
import WebKit

/// Primary Split-Deck execution workspace:
/// - Completely isolates the single persistent Quotex `WKWebView` inside `IsolatedQuotexWebViewHost`
///   so high-frequency ticks NEVER trigger `updateUIView` churn or UIKit `UpdateCycle` crashes on tap.
/// - Displays an unmistakable, user-friendly BUY ▲ (CALL) / SELL ▼ (PUT) / WAIT / BLOCKED Signal
///   Indicator bar with `(i)` plain-English InfoTip, 1-tap Math & Regime Diagnostics, PiP toggle,
///   and Settings access while keeping Quotex's Buy/Sell controls 100% unobstructed below.
public struct SplitDeckView: View {
    public let orchestrator: SignalOrchestrator
    public let bridgeController: QuotexBridgeController
    public let pipCoordinator: PiPHUDCoordinator
    public let thermalState: ProcessInfo.ThermalState
    public let onOpenInspector: () -> Void
    public let onOpenSettings: () -> Void
    public let onOpenLogs: () -> Void

    public init(
        orchestrator: SignalOrchestrator,
        bridgeController: QuotexBridgeController,
        pipCoordinator: PiPHUDCoordinator,
        thermalState: ProcessInfo.ThermalState,
        onOpenInspector: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenLogs: @escaping () -> Void
    ) {
        self.orchestrator = orchestrator
        self.bridgeController = bridgeController
        self.pipCoordinator = pipCoordinator
        self.thermalState = thermalState
        self.onOpenInspector = onOpenInspector
        self.onOpenSettings = onOpenSettings
        self.onOpenLogs = onOpenLogs
    }

    public var body: some View {
        VStack(spacing: 0) {
            DeckSignalHeaderView(
                orchestrator: orchestrator,
                bridgeController: bridgeController,
                pipCoordinator: pipCoordinator,
                thermalState: thermalState,
                onOpenInspector: onOpenInspector,
                onOpenSettings: onOpenSettings,
                onOpenLogs: onOpenLogs
            )

            IsolatedQuotexWebViewHost(bridgeController: bridgeController)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 6)
                .padding(.bottom, 4)
        }
        .background(SapphireAtmosphereBackground(thermalState: thermalState))
    }
}

/// Strictly isolated `WKWebView` wrapper reading ZERO `@Observable` properties in `body`.
/// Mirrors Slice 1's crash-free direct `UIViewRepresentable<WKWebView>` architecture:
/// `WKWebView` is created lazily inside `makeUIView` after `UIWindowScene` exists, returned
/// directly with zero wrapper `UIView` reparenting, and `updateUIView` is intentionally empty.
private struct IsolatedQuotexWebViewHost: View {
    let bridgeController: QuotexBridgeController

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

// MARK: - Compact Arctic Glass Signal Header (Unmistakable BUY / SELL / WAIT Indicator)

private struct DeckSignalHeaderView: View {
    @Bindable var orchestrator: SignalOrchestrator
    @Bindable var bridgeController: QuotexBridgeController
    @Bindable var pipCoordinator: PiPHUDCoordinator
    let thermalState: ProcessInfo.ThermalState
    let onOpenInspector: () -> Void
    let onOpenSettings: () -> Void
    let onOpenLogs: () -> Void

    @State private var showDiagnosticsPopover = false
    @State private var pipToastMessage: String?

    private var activeDiagnostics: PairLiveDiagnostics? {
        orchestrator.diagnosticsBySymbol[orchestrator.activeChartSymbol]
    }

    private var readout: LiveSignalReadout {
        orchestrator.liveSignalReadout
    }

    private var actionColor: Color {
        switch readout.action {
        case .buy: return ArcticGlassTheme.mintCall
        case .sell: return ArcticGlassTheme.crimsonPut
        case .armingBuy, .armingSell: return ArcticGlassTheme.arcticAmber
        case .wait: return ArcticGlassTheme.chipCyan
        case .blocked: return ArcticGlassTheme.crimsonPut
        }
    }

    private var actionIcon: String {
        switch readout.action {
        case .buy: return "arrow.up.circle.fill"
        case .sell: return "arrow.down.circle.fill"
        case .armingBuy: return "clock.arrow.circlepath"
        case .armingSell: return "clock.arrow.circlepath"
        case .wait: return "eye.fill"
        case .blocked: return "hand.raised.fill"
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            signalHudCard
                .padding(.horizontal, 8)
                .padding(.top, 5)
                .padding(.bottom, 4)

            if let pipToastMessage {
                bannerRow(
                    icon: "pip.enter",
                    text: pipToastMessage,
                    color: ArcticGlassTheme.arcticAmber,
                    actionTitle: "Hide",
                    action: { self.pipToastMessage = nil }
                )
                .padding(.horizontal, 8)
            }

            activeAlertBanners
        }
        .sheet(isPresented: $showDiagnosticsPopover) {
            SignalDiagnosticCardSheet(
                diagnostics: activeDiagnostics,
                readout: readout,
                signal: orchestrator.latestConfirmedOrArmedSignal ?? activeDiagnostics?.latestCandidate,
                armingState: orchestrator.armingState,
                riskState: orchestrator.riskState,
                clockSyncStatus: orchestrator.clockSyncStatus,
                expiryValidation: orchestrator.activeExpiryValidation,
                thermalState: thermalState
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private var signalHudCard: some View {
        let hudModel = orchestrator.currentHUDRenderModel()
        let borderDash: Color? = orchestrator.isDemoAccount ? ArcticGlassTheme.arcticAmber : nil

        return AdaptiveHudContainer(thermalState: thermalState, spacing: 8) {
            HStack(spacing: 8) {
                // LEFT: Unmistakable BUY ▲ / SELL ▼ / WAIT Action Pill (Tappable for full Math Diagnostics)
                Button {
                    showDiagnosticsPopover = true
                } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: actionIcon)
                                .font(.system(size: 13, weight: .heavy))
                            Text(readout.action.rawValue)
                                .font(.system(size: 13, weight: .black, design: .rounded))
                        }
                        .foregroundStyle(
                            (readout.action == .buy || readout.action == .sell)
                                ? ArcticGlassTheme.canvasTop
                                : actionColor
                        )

                        HStack(spacing: 4) {
                            Text(String(format: "%02ds", orchestrator.candleCountdownSeconds))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                            if readout.confidencePct > 0 {
                                Text("• \(readout.confidencePct)%")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                            } else {
                                Text("• \(readout.recommendedExpiry)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            }
                        }
                        .foregroundStyle(
                            (readout.action == .buy || readout.action == .sell)
                                ? ArcticGlassTheme.canvasTop.opacity(0.9)
                                : ArcticGlassTheme.textPrimary
                        )
                    }
                    .frame(minWidth: 92)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(
                                (readout.action == .buy || readout.action == .sell)
                                    ? actionColor
                                    : actionColor.opacity(0.18)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(actionColor.opacity(0.85), lineWidth: 1.1)
                    )
                }
                .buttonStyle(.plain)

                // CENTER: Pair Name, DEMO/REAL + Payout Badge, Plain-English Signal Explanation
                Button {
                    showDiagnosticsPopover = true
                } label: {
                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 5) {
                            Text(orchestrator.isDemoAccount ? "DEMO" : "REAL")
                                .font(.system(size: 9, weight: .heavy, design: .rounded))
                                .foregroundStyle(
                                    orchestrator.isDemoAccount
                                        ? ArcticGlassTheme.arcticAmber
                                        : ArcticGlassTheme.mintCall
                                )
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(
                                        (orchestrator.isDemoAccount
                                            ? ArcticGlassTheme.arcticAmber
                                            : ArcticGlassTheme.mintCall).opacity(0.18)
                                    )
                                )

                            Text(hudModel.activeSymbol == "—" ? "Active Chart" : hudModel.activeSymbol)
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                                .lineLimit(1)

                            if let diag = activeDiagnostics {
                                Text("\(Int(diag.turboPayoutPct))%")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(ArcticGlassTheme.mintCall)
                            }
                        }

                        Text(readout.subtitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            Circle()
                                .fill(bridgeController.isConnected ? ArcticGlassTheme.mintCall : ArcticGlassTheme.arcticAmber)
                                .frame(width: 6, height: 6)
                            Text(bridgeController.isConnected ? "Live • \(bridgeController.totalFramesCaptured)f" : "Connecting...")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.textSecondary)

                            if readout.isDemoPreview {
                                Text("PREVIEW")
                                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                                    .foregroundStyle(ArcticGlassTheme.arcticAmber)
                            } else if readout.isVerifiedEdge {
                                Text("VERIFIED")
                                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                                    .foregroundStyle(ArcticGlassTheme.mintCall)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // RIGHT: (i) Signal Info, Watchlist Quick Switch, PiP Toggle, Settings
                VStack(spacing: 4) {
                    HStack(spacing: 5) {
                        InfoTipButton(topic: .signalBanner, iconSize: 15)

                        Button {
                            if pipCoordinator.isPiPActive {
                                pipCoordinator.stopPiPWithoutDestroyingLayer()
                                pipToastMessage = nil
                            } else {
                                pipCoordinator.startPiPIfReady()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                                    if !pipCoordinator.isPiPActive {
                                        pipToastMessage = pipCoordinator.statusMessage
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: pipCoordinator.isPiPActive ? "pip.exit" : "pip.enter")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(pipCoordinator.isPiPActive ? ArcticGlassTheme.mintCall : ArcticGlassTheme.textPrimary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(ArcticGlassTheme.canvasTop.opacity(0.68)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Toggle Floating PiP HUD")

                        Button {
                            onOpenSettings()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(ArcticGlassTheme.canvasTop)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(ArcticGlassTheme.callMintCyanGradient))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open Settings")
                    }

                    HStack(spacing: 6) {
                        if orchestrator.scanMode == .watchlist,
                           let sig = orchestrator.latestConfirmedOrArmedSignal,
                           sig.bucket.symbol != orchestrator.activeChartSymbol
                        {
                            Button {
                                Task { await orchestrator.switchChartToAsset(symbol: sig.bucket.symbol) }
                            } label: {
                                Text("Go \(sig.displayName)")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(ArcticGlassTheme.mintCall)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                showDiagnosticsPopover = true
                            } label: {
                                Text("Details")
                                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(ArcticGlassTheme.arcticCyan)
                            }
                            .buttonStyle(.plain)

                            Text("•")
                                .font(.system(size: 9))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)

                            Button {
                                onOpenLogs()
                            } label: {
                                Text("Logs")
                                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 78, maxHeight: 94)
            .adaptiveHudChrome(
                thermalState: thermalState,
                cornerRadius: 18,
                tint: actionColor,
                dashedBorderColor: borderDash
            )
        }
    }

    @ViewBuilder
    private var activeAlertBanners: some View {
        VStack(spacing: 4) {
            if case .signalsDisabled(let reason) = orchestrator.healthState {
                bannerRow(
                    icon: "exclamationmark.octagon.fill",
                    text: "Signals Disabled: \(reason)",
                    color: ArcticGlassTheme.crimsonPut,
                    actionTitle: "Inspector",
                    action: onOpenInspector
                )
            } else if case .riskGuardBlind = orchestrator.healthState {
                bannerRow(
                    icon: "exclamationmark.triangle.fill",
                    text: "Order Telemetry Degraded — Anti-Martingale Breaker Offline (Half Size)",
                    color: ArcticGlassTheme.crimsonPut,
                    actionTitle: "Inspector",
                    action: onOpenInspector
                )
            }

            if let news = orchestrator.activeNewsBlackout {
                bannerRow(
                    icon: "newspaper.fill",
                    text: "Macro News Blackout: \(news.currency) \(news.title)",
                    color: ArcticGlassTheme.arcticAmber
                )
            }

            if let exp = orchestrator.activeExpiryValidation, !exp.isUIAligned {
                bannerRow(
                    icon: "clock.badge.exclamationmark",
                    text: "Expiry Drift (\(Int(exp.uiDriftSeconds ?? 0))s vs \(exp.effectiveHorizon.displayLabel))",
                    color: ArcticGlassTheme.arcticAmber
                )
            }

            switch orchestrator.riskState {
            case .cooldownLocked(let anchor), .dailyStopLocked(let anchor), .dailyProfitLocked(let anchor):
                bannerRow(
                    icon: "lock.fill",
                    text: "Anti-Tilt Locked (\(anchor.reason.rawValue)) — Alerts Muted",
                    color: ArcticGlassTheme.crimsonPut
                )
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func bannerRow(
        icon: String,
        text: String,
        color: Color,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
                .lineLimit(1)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(color))
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.20)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(color.opacity(0.65), lineWidth: 0.9))
    }
}

/// User-friendly Signal & Quant Diagnostics Sheet with `(i)` InfoTip buttons on every complex section.
public struct SignalDiagnosticCardSheet: View {
    public let diagnostics: PairLiveDiagnostics?
    public let readout: LiveSignalReadout
    public let signal: SignalCandidate?
    public let armingState: ArmingState
    public let riskState: SessionRiskState
    public let clockSyncStatus: ClockSyncStatus
    public let expiryValidation: ExpiryValidationResult?
    public let thermalState: ProcessInfo.ThermalState

    @Environment(\.dismiss) private var dismiss

    public init(
        diagnostics: PairLiveDiagnostics?,
        readout: LiveSignalReadout = .initial,
        signal: SignalCandidate?,
        armingState: ArmingState,
        riskState: SessionRiskState,
        clockSyncStatus: ClockSyncStatus,
        expiryValidation: ExpiryValidationResult?,
        thermalState: ProcessInfo.ThermalState
    ) {
        self.diagnostics = diagnostics
        self.readout = readout
        self.signal = signal
        self.armingState = armingState
        self.riskState = riskState
        self.clockSyncStatus = clockSyncStatus
        self.expiryValidation = expiryValidation
        self.thermalState = thermalState
    }

    private var readoutColor: Color {
        switch readout.action {
        case .buy: return ArcticGlassTheme.mintCall
        case .sell, .blocked: return ArcticGlassTheme.crimsonPut
        case .armingBuy, .armingSell: return ArcticGlassTheme.arcticAmber
        case .wait: return ArcticGlassTheme.arcticCyan
        }
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)
                ScrollView {
                    VStack(spacing: 12) {
                        // Top Plain-English Signal Callout Card
                        ArcticGlassCard(cornerRadius: 18, thermalState: thermalState, accentBorder: readoutColor) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(readout.headline)
                                        .font(.system(size: 18, weight: .black, design: .rounded))
                                        .foregroundStyle(readoutColor)
                                    Spacer()
                                    InfoTipButton(topic: .signalBanner)
                                }
                                Text(readout.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                HStack {
                                    kvPill("Expiry", readout.recommendedExpiry)
                                    if readout.confidencePct > 0 {
                                        kvPill("Confidence", "\(readout.confidencePct)%")
                                    }
                                    kvPill("Mode", readout.isVerifiedEdge ? "Verified Edge" : (readout.isDemoPreview ? "Demo Preview" : "Shadow"))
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
