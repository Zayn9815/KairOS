import SwiftUI
import WebKit

/// Primary Split-Deck execution workspace:
/// - Wrapped in `GeometryReader` with `.ignoresSafeArea(.keyboard, edges: .bottom)`.
/// - Pins a compact 76–88 pt Arctic Glass HUD bar above the single persistent Quotex `WKWebView`
///   so Quotex manual Buy/Sell buttons remain 100% unobstructed.
/// - Surfaces complete v1.3 diagnostic metadata (Regime, OU Half-Life, EWMA Pin-Risk, Toxic Radar,
///   Crowd-Trap Sentiment, Calibrated EV, Pair Live Health) on tap.
public struct SplitDeckView: View {
    @Bindable public var orchestrator: SignalOrchestrator
    public let bridgeController: QuotexBridgeController
    public let pipCoordinator: PiPHUDCoordinator
    public let thermalState: ProcessInfo.ThermalState
    public let onOpenInspector: () -> Void
    public let onOpenSettings: () -> Void

    @State private var showDiagnosticsPopover = false

    public init(
        orchestrator: SignalOrchestrator,
        bridgeController: QuotexBridgeController,
        pipCoordinator: PiPHUDCoordinator,
        thermalState: ProcessInfo.ThermalState,
        onOpenInspector: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.orchestrator = orchestrator
        self.bridgeController = bridgeController
        self.pipCoordinator = pipCoordinator
        self.thermalState = thermalState
        self.onOpenInspector = onOpenInspector
        self.onOpenSettings = onOpenSettings
    }

    private var activeDiagnostics: PairLiveDiagnostics? {
        orchestrator.diagnosticsBySymbol[orchestrator.activeChartSymbol]
    }

    private var activeScore: Double {
        if let cand = activeDiagnostics?.latestCandidate {
            return cand.setupQualityScore
        }
        if let toxic = activeDiagnostics?.toxicReading {
            return toxic.score
        }
        return bridgeController.isConnected ? 80 : 0
    }

    private var scoreMode: ScoreRingGaugeView.Mode {
        if activeDiagnostics?.latestCandidate == nil, activeDiagnostics?.toxicReading != nil {
            return .toxicRadar
        }
        return .setupQuality
    }

    public var body: some View {
        GeometryReader { _ in
            VStack(spacing: 0) {
                topHudBar
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                    .padding(.bottom, 5)

                activeAlertBanners

                PersistentWebViewContainer(webView: bridgeController.webView)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 6)
                    .padding(.bottom, 4)
            }
            .background(SapphireAtmosphereBackground(thermalState: thermalState))
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(isPresented: $showDiagnosticsPopover) {
            SignalDiagnosticCardSheet(
                diagnostics: activeDiagnostics,
                signal: orchestrator.latestConfirmedOrArmedSignal ?? activeDiagnostics?.latestCandidate,
                armingState: orchestrator.armingState,
                riskState: orchestrator.riskState,
                clockSyncStatus: orchestrator.clockSyncStatus,
                expiryValidation: orchestrator.activeExpiryValidation,
                thermalState: thermalState
            )
            .presentationDetents([.medium, .large])
        }
    }

    // MARK: - Compact 76–88 pt Arctic Glass HUD Bar

    private var topHudBar: some View {
        let hudModel = orchestrator.currentHUDRenderModel()
        let borderDash: Color? = orchestrator.isDemoAccount ? ArcticGlassTheme.arcticAmber : nil

        return AdaptiveHudContainer(thermalState: thermalState, spacing: 10) {
            HStack(spacing: 8) {
                // Left Cluster: ScoreRingGauge + "Now scanning: X" + Demo/Real badge
                Button {
                    showDiagnosticsPopover = true
                } label: {
                    HStack(spacing: 8) {
                        ScoreRingGaugeView(
                            score: activeScore,
                            mode: scoreMode,
                            diameter: 44,
                            lineWidth: 4.0
                        )

                        VStack(alignment: .leading, spacing: 2) {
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
                                                : ArcticGlassTheme.mintCall).opacity(0.16)
                                        )
                                    )

                                if hudModel.activeTickSource == .derivReference {
                                    Text("REF")
                                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                                        .foregroundStyle(ArcticGlassTheme.arcticAmber)
                                }

                                if let diag = activeDiagnostics {
                                    Text("\(Int(diag.turboPayoutPct))%")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(ArcticGlassTheme.mintCall)
                                }
                            }

                            Text(hudModel.scanningSummaryLabel)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                                .lineLimit(1)

                            if let regime = activeDiagnostics?.regime {
                                Text("\(regime.regime.rawValue.uppercased()) • HL \(regime.ouHalfLifeBars.map { String(format: "%.1fb", $0) } ?? "—")")
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                                    .lineLimit(1)
                            } else {
                                Text("Warmup \(activeDiagnostics?.barsCollectedM1 ?? 0)/200 • \(bridgeController.totalFramesCaptured)f")
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                // Center Cluster: Primary State Capsule + Tabular Countdown + Intrabar micro-badge
                stateCapsuleView

                // Right Cluster: Watchlist Quick-Switch (if needed), PiP Toggle, Settings/Inspector
                HStack(spacing: 6) {
                    if orchestrator.scanMode == .watchlist,
                       let sig = orchestrator.latestConfirmedOrArmedSignal,
                       sig.bucket.symbol != orchestrator.activeChartSymbol
                    {
                        Button {
                            Task { await orchestrator.switchChartToAsset(symbol: sig.bucket.symbol) }
                        } label: {
                            Image(systemName: "arrow.right.circle.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(ArcticGlassTheme.mintCall)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Switch chart to \(sig.displayName)")
                    }

                    Button {
                        if pipCoordinator.isPiPActive {
                            pipCoordinator.stopPiPWithoutDestroyingLayer()
                        } else {
                            pipCoordinator.startPiPIfReady()
                        }
                    } label: {
                        Image(systemName: pipCoordinator.isPiPActive ? "pip.exit" : "pip.enter")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(pipCoordinator.isPiPActive ? ArcticGlassTheme.mintCall : ArcticGlassTheme.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(ArcticGlassTheme.canvasTop.opacity(0.65)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Toggle Floating PiP HUD")

                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.canvasTop)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(ArcticGlassTheme.callMintCyanGradient))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open Settings")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 76, maxHeight: 86)
            .adaptiveHudChrome(
                thermalState: thermalState,
                cornerRadius: 18,
                tint: hudAccentTint,
                dashedBorderColor: borderDash
            )
        }
    }

    private var hudAccentTint: Color {
        switch orchestrator.armingState {
        case .confirmed(let sig, _):
            return sig.direction == .call ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut
        case .arming:
            return ArcticGlassTheme.arcticAmber
        default:
            return ArcticGlassTheme.canvasMid
        }
    }

    private var stateCapsuleView: some View {
        let (title, accent, intrabar): (String, Color, Bool) = {
            switch orchestrator.armingState {
            case .confirmed(let sig, _):
                return (
                    sig.direction == .call ? "CALL ▲" : "PUT ▼",
                    sig.direction == .call ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut,
                    sig.requiresIntrabarWarning
                )
            case .arming(let cand, _):
                return ("ARMING", ArcticGlassTheme.arcticAmber, cand.requiresIntrabarWarning)
            case .disciplineTelemetryOnly:
                return ("DISCIPLINE", ArcticGlassTheme.arcticCyan, false)
            case .aborted:
                return ("SKIPPED", ArcticGlassTheme.arcticAmber, false)
            case .scanning:
                return ("SCANNING", ArcticGlassTheme.chipCyan, false)
            }
        }()

        return Button {
            showDiagnosticsPopover = true
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .foregroundStyle(accent)
                    Text(String(format: "%02ds", orchestrator.candleCountdownSeconds))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                }
                if intrabar {
                    Text("Intrabar - can repaint")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(ArcticGlassTheme.arcticAmber)
                } else if let exp = orchestrator.activeExpiryValidation {
                    Text("Exp \(exp.effectiveHorizon.displayLabel)")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Capsule().fill(accent.opacity(0.16)))
            .overlay(Capsule().stroke(accent.opacity(0.65), lineWidth: 1.0))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Fail-Closed Health, News, Risk & Drift Banners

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
                    text: "High-Impact Macro News Blackout: \(news.currency) \(news.title)",
                    color: ArcticGlassTheme.arcticAmber
                )
            }

            if let exp = orchestrator.activeExpiryValidation, !exp.isUIAligned {
                bannerRow(
                    icon: "clock.badge.exclamationmark",
                    text: "UI Expiry Drift Warning (\(Int(exp.uiDriftSeconds ?? 0))s mismatch vs \(exp.effectiveHorizon.displayLabel))",
                    color: ArcticGlassTheme.arcticAmber
                )
            }

            switch orchestrator.riskState {
            case .cooldownLocked(let anchor), .dailyStopLocked(let anchor), .dailyProfitLocked(let anchor):
                bannerRow(
                    icon: "lock.fill",
                    text: "Risk Guard Locked (\(anchor.reason.rawValue)) — Alerts Muted",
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

/// Hosts the single `WKWebView` owned by `QuotexBridgeController` without re-creating it.
private struct PersistentWebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = .clear
        attach(webView, to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if webView.superview !== uiView {
            attach(webView, to: uiView)
        }
    }

    private func attach(_ wv: WKWebView, to container: UIView) {
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            wv.topAnchor.constraint(equalTo: container.topAnchor),
            wv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

/// Complete v1.3 Signal Card Diagnostic Metadata Sheet displaying every required indicator,
/// regime, Kalman/OU half-life, Toxic Radar, Crowd-Trap Shield, EV, and bucket health metric.
public struct SignalDiagnosticCardSheet: View {
    public let diagnostics: PairLiveDiagnostics?
    public let signal: SignalCandidate?
    public let armingState: ArmingState
    public let riskState: SessionRiskState
    public let clockSyncStatus: ClockSyncStatus
    public let expiryValidation: ExpiryValidationResult?
    public let thermalState: ProcessInfo.ThermalState

    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)
                ScrollView {
                    VStack(spacing: 12) {
                        if let diag = diagnostics {
                            ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text(diag.displayName)
                                            .font(.system(size: 18, weight: .bold, design: .rounded))
                                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                                        Text(diag.marketKind.displayLabel)
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                                        Spacer()
                                        Text(String(format: "%.5f", diag.lastPrice))
                                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(ArcticGlassTheme.mintCall)
                                    }
                                    Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))
                                    kvRow("Tick Source", diag.tickSource.rawValue)
                                    kvRow("Payout (Turbo / Std)", "\(Int(diag.turboPayoutPct))% / \(Int(diag.standardPayoutPct))%")
                                    kvRow("Direction", signal?.direction.rawValue.uppercased() ?? "NONE")
                                    kvRow("Effective Expiry", signal?.bucket.expiryHorizon.displayLabel ?? expiryValidation?.effectiveHorizon.displayLabel ?? "—")
                                    kvRow("Entry Mode", signal?.entryMode.shortLabel ?? "NEXT")
                                    kvRow("Setup Quality", signal.map { String(format: "%.0f / 100", $0.setupQualityScore) } ?? "—")
                                    kvRow("Calibrated EV", signal.map { String(format: "%+.2f%%", $0.expectedValue * 100.0) } ?? "—")
                                    kvRow(
                                        "Pair Live Health",
                                        signal.map { s in
                                            let wr = s.rollingBucketWinRate.map { String(format: "%.1f%%", $0 * 100.0) } ?? "—"
                                            return "\(wr) (N=\(s.rollingBucketSampleCount)) • \(s.promotionStatus.rawValue)"
                                        } ?? "Warmup: \(diag.barsCollectedM1) m1 / \(diag.barsCollectedM5) m5 bars"
                                    )
                                }
                            }

                            if let regime = diag.regime {
                                ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("Layer 0 — Regime, Kalman & OU Half-Life")
                                            .font(.system(size: 14, weight: .bold, design: .rounded))
                                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                                        kvRow("Regime", regime.regime.rawValue.uppercased())
                                        kvRow("Hurst H(2)", String(format: "%.3f", regime.hurstH2))
                                        kvRow("Lo-MacKinlay VR(4) / Z*(4)", String(format: "%.3f / %+.2f", regime.varianceRatio4, regime.zStar4))
                                        kvRow("CHOP(14)", String(format: "%.1f", regime.chop14))
                                        kvRow("EWMA Vol / P120", String(format: "%.5f (%.0f%%)", regime.ewmaVolatility, regime.ewmaVolPercentile120 * 100))
                                        kvRow("Pin-Risk Kill-Switch", regime.isPinRiskBlocked ? "BLOCKED" : "CLEAR")
                                        kvRow("Kalman Velocity / Z", String(format: "%+.6f / %+.2f", regime.kalmanVelocity, regime.kalmanInnovationZ))
                                        kvRow("OU Half-Life", regime.ouHalfLifeBars.map { String(format: "%.2f bars", $0) } ?? "N/A")
                                        kvRow("UTC Session", regime.session.rawValue)
                                    }
                                }
                            }

                            if diag.marketKind == .otc {
                                ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("OTC Defenses — Toxic Radar & Crowd-Trap Shield")
                                            .font(.system(size: 14, weight: .bold, design: .rounded))
                                            .foregroundStyle(ArcticGlassTheme.arcticAmber)
                                        if let toxic = diag.toxicReading {
                                            kvRow("Toxic Score", String(format: "%.0f / 100 (%@)", toxic.score, toxic.band.rawValue.uppercased()))
                                            kvRow("L5R Reversal Rate", String(format: "%.1f%%", toxic.l5rRate * 100))
                                            kvRow("Wick-to-Body Ratio", String(format: "%.2f", toxic.wickBodyRatio))
                                            kvRow("5-pt Payout Override", toxic.payoutCompressionOverrideActive ? "ACTIVE (AUTO-SKIP)" : "Clear")
                                        }
                                        if let crowd = diag.crowdTrapReading {
                                            kvRow("B-Book Safe Skew", String(format: "±%.1f%%", crowd.safeSkewThreshold * 100))
                                            kvRow("Retail CALL Share", crowd.crowdCallRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "Unavailable")
                                            kvRow("Crowd Herd Veto (>70%)", (crowd.isSentimentVetoedForCall || crowd.isSentimentVetoedForPut) ? "ACTIVE" : "Clear")
                                            kvRow(".000/.500 Pin Guard", crowd.isRoundNumberPinRisk ? "Sweep Reclaim Required" : "Clear")
                                        }
                                    }
                                }
                            }
                        } else {
                            ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                Text("Waiting for live ticks from the active Quotex chart...")
                                    .font(.system(size: 14))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Signal Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                }
            }
        }
        .preferredColorScheme(.dark)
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
