import SwiftUI

public enum HUDDockPosition: String, Sendable, Equatable {
    case top
    case bottom
}

/// Pass-through floating HUD overlay mounted over `IsolatedQuotexWebViewHost` in `SplitDeckView`.
///
/// Layout & Hit-Testing Invariants:
/// - ZERO background fill, ZERO `.contentShape`, and ZERO gestures on the root `VStack`,
///   guaranteeing `78%–86%` unobstructed Quotex chart visibility and full pass-through touch delivery.
/// - `AdaptiveHudContainer` / `.adaptiveHudChrome` attach strictly to the individual Control Bar pill
///   (`52pt` bar / `48pt` orb) and `SignalDecisionCardView` pill.
/// - Dock top/bottom position persists strictly via `MarketDataStore` (`AppMetaKey.hudDockPosition`).
@MainActor
public struct FloatingHUDOverlayView: View {
    @Bindable public var orchestrator: SignalOrchestrator
    @Bindable public var bridgeController: QuotexBridgeController
    @Bindable public var pipCoordinator: PiPHUDCoordinator
    public let marketDataStore: MarketDataStore
    public let thermalPolicy: ThermalPolicy
    public let onOpenDrawer: (ActiveHUDDrawer) -> Void
    public let onSelectTab: (KairosTab) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dockPosition: HUDDockPosition = .top
    @State private var isOrbCollapsed: Bool = false
    @State private var autoScanEnabled: Bool = true
    @State private var pipToastMessage: String?
    @State private var didLoadDockPosition: Bool = false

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

    private var palette: KairOSPalette { KairOSThemeManager.shared.currentPalette }

    private var activeInstrument: InstrumentInfo? {
        orchestrator.instrumentsBySymbol[orchestrator.activeChartSymbol]
    }

    private var activeDiagnostics: PairLiveDiagnostics? {
        orchestrator.diagnosticsBySymbol[orchestrator.activeChartSymbol]
    }

    private var currentPayoutPct: Double {
        activeDiagnostics?.turboPayoutPct
            ?? activeInstrument?.turboPayoutPct
            ?? 0.0
    }

    private var payoutPillColor: Color {
        let minPct = orchestrator.minPayoutRatio * 100.0
        guard currentPayoutPct > 0 else { return palette.textSecondary.color }
        if currentPayoutPct < minPct - 10.0 {
            return palette.bearish.color
        } else if currentPayoutPct < minPct {
            return palette.warning.color
        }
        return palette.bullish.color
    }

    private var marketKindBadge: MarketKind {
        activeInstrument?.marketKind
            ?? activeDiagnostics?.marketKind
            ?? (orchestrator.activeChartSymbol.lowercased().contains("_otc") ? .otc : .live)
    }

    private var timeframeMenuLabel: String {
        switch orchestrator.scanTimeframeSelection {
        case .auto: return "Auto"
        case .manual(let tf): return tf.displayLabel
        }
    }

    public var body: some View {
        VStack(spacing: 6) {
            if dockPosition == .top {
                dockableControlCluster
                if !isOrbCollapsed {
                    decisionCardCluster
                    compactAlertStrip
                }
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)
                if !isOrbCollapsed {
                    compactAlertStrip
                    decisionCardCluster
                }
                dockableControlCluster
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .task {
            guard !didLoadDockPosition else { return }
            didLoadDockPosition = true
            if let raw = try? await marketDataStore.getMeta(.hudDockPosition),
               let saved = HUDDockPosition(rawValue: raw)
            {
                dockPosition = saved
            }
        }
    }

    // MARK: - Dockable Control Bar (52pt Pill / 48pt Orb, Long-Press Top/Bottom Flip)

    @ViewBuilder
    private var dockableControlCluster: some View {
        if isOrbCollapsed {
            HStack {
                Spacer(minLength: 0)
                collapsedOrbButton
            }
        } else {
            controlBarPill
        }
    }

    private var collapsedOrbButton: some View {
        let tint: Color = {
            if let locked = orchestrator.lockedSignal, locked.symbol == orchestrator.activeChartSymbol {
                return locked.direction == .call ? palette.bullish.color : palette.bearish.color
            }
            return palette.accent.color
        }()

        return AdaptiveHudContainer(thermalState: thermalPolicy.state, spacing: 0) {
            Button {
                withAnimation(KairOSMotion.dockFlip(reduceMotion: reduceMotion)) {
                    isOrbCollapsed = false
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.webViewScrim.color)
                    VStack(spacing: 1) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(tint)
                        Text(String(format: "%02ds", orchestrator.candleCountdownSeconds))
                            .font(.system(size: 9, weight: .black, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.textPrimary.color)
                    }
                }
                .frame(width: 48, height: 48)
                .adaptiveHudChrome(
                    thermalState: thermalPolicy.state,
                    cornerRadius: 24,
                    tint: tint,
                    dashedBorderColor: orchestrator.isDemoAccount ? palette.warning.color : nil
                )
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    flipDockPosition()
                }
            )
            .accessibilityLabel("Expand KairOS HUD Orb (Long-press to flip top or bottom)")
        }
    }

    private var controlBarPill: some View {
        let tint = bridgeController.isConnected ? palette.accent.color : palette.warning.color

        return AdaptiveHudContainer(thermalState: thermalPolicy.state, spacing: 6) {
            HStack(spacing: 6) {
                // 1. Manual Scan Trigger (>= 44x44pt)
                Button {
                    Task { await orchestrator.triggerManualScan() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 12, weight: .bold))
                        Text("Scan")
                            .font(.system(size: 11.5, weight: .black, design: .rounded))
                    }
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Capsule().fill(palette.bullishAccentGradient))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Manual Scan Active Chart")

                // 2. Auto-Scan Toggle (>= 44x44pt hit area)
                Button {
                    autoScanEnabled.toggle()
                    let targetMode: ScanMode = autoScanEnabled ? .focus : .watchlist
                    Task { await orchestrator.setScanMode(targetMode) }
                } label: {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(autoScanEnabled ? palette.bullish.color : palette.neutral.color)
                            .frame(width: 6, height: 6)
                        Text(autoScanEnabled ? "AUTO" : "MAN")
                            .font(.system(size: 10, weight: .heavy, design: .monospaced))
                            .foregroundStyle(autoScanEnabled ? palette.bullish.color : palette.textSecondary.color)
                    }
                    .padding(.horizontal, 7)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Toggle Auto Scan")

                // 3. Timeframe / Expiry Menu (Auto | 5s | 30s | 1m | 2m | 3m | 5m)
                Menu {
                    Button("Auto (Synced)") {
                        Task { await orchestrator.setScanTimeframeSelection(.auto) }
                    }
                    Divider()
                    ForEach([Timeframe.s5, .s30, .m1, .m2, .m3, .m5], id: \.self) { tf in
                        Button(tf.isUltraShortManualOnly ? "\(tf.displayLabel) (Manual Spot)" : tf.displayLabel) {
                            Task { await orchestrator.setScanTimeframeSelection(.manual(tf)) }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(timeframeMenuLabel)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundStyle(palette.textPrimary.color)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.flatThermalSurface.color.opacity(0.9))
                            .padding(.vertical, 8)
                    )
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Select Scan Timeframe")

                // 4. LIVE / OTC Badge + Payout % Pill
                VStack(alignment: .leading, spacing: 1) {
                    Text(marketKindBadge.displayLabel)
                        .font(.system(size: 8.5, weight: .black, design: .monospaced))
                        .foregroundStyle(marketKindBadge == .otc ? palette.warning.color : palette.bullish.color)
                    Text(currentPayoutPct > 0 ? "\(Int(currentPayoutPct.rounded()))%" : "—%")
                        .font(.system(size: 11, weight: .black, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(payoutPillColor)
                }
                .padding(.horizontal, 4)

                Spacer(minLength: 2)

                // 5. Drawer 2 (Radar & Audit) Button (>= 44x44pt)
                Button {
                    onOpenDrawer(.radarAndAuditLog)
                } label: {
                    Image(systemName: "scope")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.accent.color)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Multi-Pair Radar and Audit Log")

                // 6. Workspace Menu (Tabs + PiP + Orb Collapse + Dock Flip) + Drawer 3 Settings
                Menu {
                    Button {
                        onOpenDrawer(.settings)
                    } label: {
                        Label("Settings & Themes", systemImage: "slider.horizontal.3")
                    }
                    Button {
                        onOpenDrawer(.confluenceBreakdown)
                    } label: {
                        Label("Confluence & Math", systemImage: "waveform.path.ecg")
                    }
                    Button {
                        togglePiP()
                    } label: {
                        Label(
                            pipCoordinator.isPiPActive ? "Stop Floating PiP" : "Start Floating PiP",
                            systemImage: pipCoordinator.isPiPActive ? "pip.exit" : "pip.enter"
                        )
                    }
                    Divider()
                    Button {
                        onSelectTab(.scanner)
                    } label: {
                        Label("Scanner Tab", systemImage: KairosTab.scanner.systemImage)
                    }
                    Button {
                        onSelectTab(.lab)
                    } label: {
                        Label("Strategy Lab Tab", systemImage: KairosTab.lab.systemImage)
                    }
                    Button {
                        onSelectTab(.ledger)
                    } label: {
                        Label("Ledger & Risk Tab", systemImage: KairosTab.ledger.systemImage)
                    }
                    Divider()
                    Button {
                        flipDockPosition()
                    } label: {
                        Label(
                            dockPosition == .top ? "Move HUD to Bottom" : "Move HUD to Top",
                            systemImage: dockPosition == .top ? "arrow.down.to.line" : "arrow.up.to.line"
                        )
                    }
                    Button {
                        withAnimation(KairOSMotion.dockFlip(reduceMotion: reduceMotion)) {
                            isOrbCollapsed = true
                        }
                    } label: {
                        Label("Collapse to 48pt Orb", systemImage: "circle.dashed")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(palette.textPrimary.color)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("KairOS Menu and Settings")
            }
            .padding(.horizontal, 6)
            .frame(height: 52)
            .background(
                Capsule().fill(palette.webViewScrim.color)
            )
            .adaptiveHudChrome(
                thermalState: thermalPolicy.state,
                cornerRadius: 26,
                tint: tint,
                dashedBorderColor: orchestrator.isDemoAccount ? palette.warning.color : nil
            )
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                    flipDockPosition()
                }
            )
        }
    }

    // MARK: - Decision Card & Compact Alerts

    private var decisionCardCluster: some View {
        SignalDecisionCardView(
            orchestrator: orchestrator,
            thermalPolicy: thermalPolicy,
            onTapBreakdown: { onOpenDrawer(.confluenceBreakdown) },
            onResetSignal: {
                Task { await orchestrator.resetLockedSignal() }
            },
            onTriggerAutoScroll: {
                orchestrator.requestAutoScrollback()
            }
        )
    }

    @ViewBuilder
    private var compactAlertStrip: some View {
        VStack(spacing: 4) {
            if let pipToastMessage {
                compactBanner(
                    icon: "pip.enter",
                    text: pipToastMessage,
                    color: palette.warning.color,
                    actionTitle: "Hide",
                    action: { self.pipToastMessage = nil }
                )
            }

            if case .signalsDisabled(let reason) = orchestrator.healthState {
                compactBanner(
                    icon: "exclamationmark.octagon.fill",
                    text: "Signals Disabled: \(reason)",
                    color: palette.bearish.color,
                    actionTitle: "Inspector",
                    action: { onOpenDrawer(.protocolInspector) }
                )
            } else if case .riskGuardBlind = orchestrator.healthState {
                compactBanner(
                    icon: "exclamationmark.triangle.fill",
                    text: "Order Telemetry Degraded • Half Size",
                    color: palette.bearish.color,
                    actionTitle: "Inspector",
                    action: { onOpenDrawer(.protocolInspector) }
                )
            }

            if let news = orchestrator.activeNewsBlackout {
                compactBanner(
                    icon: "newspaper.fill",
                    text: "News Blackout: \(news.currency) \(news.title)",
                    color: palette.warning.color
                )
            }

            if let exp = orchestrator.activeExpiryValidation, !exp.isUIAligned {
                compactBanner(
                    icon: "clock.badge.exclamationmark",
                    text: "Expiry Drift (\(Int(exp.uiDriftSeconds ?? 0))s vs \(exp.effectiveHorizon.displayLabel))",
                    color: palette.warning.color
                )
            }

            switch orchestrator.riskState {
            case .cooldownLocked(let anchor), .dailyStopLocked(let anchor), .dailyProfitLocked(let anchor):
                compactBanner(
                    icon: "lock.fill",
                    text: "Anti-Tilt Locked (\(anchor.reason.rawValue))",
                    color: palette.bearish.color
                )
            default:
                EmptyView()
            }
        }
    }

    private func compactBanner(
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
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.textPrimary.color)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(color))
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.webViewScrim.color))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(color.opacity(0.70), lineWidth: 0.9))
    }

    // MARK: - Actions

    private func flipDockPosition() {
        let next: HUDDockPosition = (dockPosition == .top) ? .bottom : .top
        withAnimation(KairOSMotion.dockFlip(reduceMotion: reduceMotion)) {
            dockPosition = next
        }
        Task {
            try? await marketDataStore.setMeta(.hudDockPosition, value: next.rawValue)
        }
    }

    private func togglePiP() {
        if pipCoordinator.isPiPActive {
            pipCoordinator.stopPiPWithoutDestroyingLayer()
            pipToastMessage = nil
        } else {
            pipCoordinator.startPiPIfReady()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 650_000_000)
                if !pipCoordinator.isPiPActive {
                    pipToastMessage = pipCoordinator.statusMessage
                }
            }
        }
    }
}
