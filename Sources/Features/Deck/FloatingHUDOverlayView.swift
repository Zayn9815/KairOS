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
/// - Compact `48pt` 5-control bar (`>= 44x44pt` hit targets, 375pt iPhone-safe) + ONE `24pt`
///   priority alert slot (`Signals Disabled > Risk Lock > News Blackout > Expiry Drift > PiP Toast`).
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

    private var historyPillLabel: String {
        if orchestrator.isLoadingHistory {
            return "Loading"
        }
        if orchestrator.activeBarCount >= 200 {
            return "200+"
        }
        if orchestrator.activeBarCount > 0 {
            return "\(orchestrator.activeBarCount)"
        }
        return "History"
    }

    private var historyPillColor: Color {
        if orchestrator.isLoadingHistory {
            return palette.warning.color
        }
        if orchestrator.activeBarCount >= 200 {
            return palette.bullish.color
        }
        if orchestrator.activeBarCount >= orchestrator.fastStartMinBars {
            return palette.accent.color
        }
        return palette.textSecondary.color
    }

    public var body: some View {
        VStack(spacing: 5) {
            if dockPosition == .top {
                dockableControlCluster
                if !isOrbCollapsed {
                    decisionCardCluster
                    singlePriorityAlertSlot
                }
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)
                if !isOrbCollapsed {
                    singlePriorityAlertSlot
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

    // MARK: - Compact 48pt 5-Control Bar / 48pt Orb (Zero Bar-Wide Long-Press)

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
                        .fill(palette.usesBlur ? palette.webViewScrim.color : Color.black)
                    VStack(spacing: 1) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(tint)
                        Text(orchestrator.formattedExpiryCountdown(for: orchestrator.lockedSignal))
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
            .accessibilityLabel("Expand KairOS HUD")
        }
    }

    private var controlBarPill: some View {
        let tint = bridgeController.isConnected ? palette.accent.color : palette.warning.color
        let barBackground: Color = palette.usesBlur ? palette.webViewScrim.color : Color.black

        return AdaptiveHudContainer(thermalState: thermalPolicy.state, spacing: 4) {
            HStack(spacing: 4) {
                // 1. 1-Tap Scan CTA (>= 44x44pt)
                Button {
                    Task { await orchestrator.triggerManualScan() }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 11, weight: .bold))
                        Text("Scan")
                            .font(.system(size: 11, weight: .black, design: .rounded))
                    }
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 9)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(
                        Capsule()
                            .fill(palette.bullishAccentGradient)
                            .padding(.vertical, 5)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Scan Active Chart")

                // 2. 1-Tap History Pill (History / Loading / 200+) (>= 44x44pt)
                Button {
                    if orchestrator.isLoadingHistory {
                        orchestrator.stopHistoryLoad()
                    } else {
                        orchestrator.triggerManualHistoryLoad()
                    }
                } label: {
                    HStack(spacing: 3) {
                        if orchestrator.isLoadingHistory {
                            ProgressView()
                                .scaleEffect(0.65)
                                .tint(palette.warning.color)
                        } else {
                            Image(systemName: orchestrator.activeBarCount >= 200 ? "checkmark.circle.fill" : "clock.arrow.circlepath")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(historyPillColor)
                        }
                        Text(historyPillLabel)
                            .font(.system(size: 10, weight: .heavy, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(historyPillColor)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(orchestrator.isLoadingHistory ? "Stop Loading Chart History" : "Load Chart History")

                // 3. Timeframe Menu (Auto + timeframes with 5s/30s tagged Manual Only) (>= 44x44pt)
                Menu {
                    Button {
                        Task { await orchestrator.setScanTimeframeSelection(.auto) }
                    } label: {
                        Label("Auto (Chart Synced)", systemImage: orchestrator.scanTimeframeSelection == .auto ? "checkmark" : "sparkles")
                    }
                    Divider()
                    ForEach([Timeframe.s5, .s30, .m1, .m2, .m3, .m5], id: \.self) { tf in
                        Button {
                            Task { await orchestrator.setScanTimeframeSelection(.manual(tf)) }
                        } label: {
                            let label = tf.isUltraShortManualOnly ? "\(tf.displayLabel) (Manual Only)" : tf.displayLabel
                            if case .manual(let current) = orchestrator.scanTimeframeSelection, current == tf {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text(timeframeMenuLabel)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(palette.textPrimary.color)
                    .padding(.horizontal, 7)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(palette.flatThermalSurface.color.opacity(0.92))
                            .padding(.vertical, 8)
                    )
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Select Scan Timeframe")

                // 4. LIVE / OTC + Payout % Pill
                VStack(alignment: .leading, spacing: 0) {
                    Text(marketKindBadge.displayLabel)
                        .font(.system(size: 8, weight: .black, design: .monospaced))
                        .foregroundStyle(marketKindBadge == .otc ? palette.warning.color : palette.bullish.color)
                    Text(currentPayoutPct > 0 ? "\(Int(currentPayoutPct.rounded()))%" : "—%")
                        .font(.system(size: 10.5, weight: .black, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(payoutPillColor)
                }
                .padding(.horizontal, 3)

                Spacer(minLength: 0)

                // 5a. Pair Radar Button (>= 44x44pt)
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
                .accessibilityLabel("Open Pair Radar")

                // 5b. Overflow Menu (Auto-Scan, Scan Scope, Settings, Details, PiP, Dock, Orb) (>= 44x44pt)
                Menu {
                    Button {
                        let next = !orchestrator.autoScanEnabled
                        Task { await orchestrator.setAutoScanEnabled(next) }
                    } label: {
                        Label(
                            orchestrator.autoScanEnabled ? "Auto-Scan: ON" : "Auto-Scan: OFF",
                            systemImage: orchestrator.autoScanEnabled ? "checkmark.circle.fill" : "pause.circle"
                        )
                    }

                    Menu("Scan Scope: \(orchestrator.scanMode == .focus ? "Active Chart" : "Watchlist")") {
                        Button {
                            Task { await orchestrator.setScanMode(.focus) }
                        } label: {
                            Label("Active Chart", systemImage: orchestrator.scanMode == .focus ? "checkmark" : "scope")
                        }
                        Button {
                            Task { await orchestrator.setScanMode(.watchlist) }
                        } label: {
                            Label("Watchlist (Up to 5 Pairs)", systemImage: orchestrator.scanMode == .watchlist ? "checkmark" : "list.bullet")
                        }
                    }

                    Divider()

                    Button {
                        onOpenDrawer(.confluenceBreakdown)
                    } label: {
                        Label("Signal Details", systemImage: "waveform.path.ecg")
                    }
                    Button {
                        onOpenDrawer(.settings)
                    } label: {
                        Label("Settings & Themes", systemImage: "slider.horizontal.3")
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
                        Label("Minimize to Orb", systemImage: "circle.dashed")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.textPrimary.color)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More HUD Options")
            }
            .padding(.horizontal, 5)
            .frame(height: 48)
            .background(
                Capsule().fill(barBackground)
            )
            .adaptiveHudChrome(
                thermalState: thermalPolicy.state,
                cornerRadius: 24,
                tint: tint,
                dashedBorderColor: orchestrator.isDemoAccount ? palette.warning.color : nil
            )
        }
    }

    // MARK: - Decision Card & Single 24pt Priority Alert Slot

    private var decisionCardCluster: some View {
        SignalDecisionCardView(
            orchestrator: orchestrator,
            thermalPolicy: thermalPolicy,
            onTapBreakdown: { onOpenDrawer(.confluenceBreakdown) },
            onResetSignal: {
                Task { await orchestrator.resetLockedSignal() }
            },
            onTriggerAutoScroll: {
                orchestrator.triggerManualHistoryLoad()
            }
        )
    }

    /// Strict single 24pt priority banner slot preserving 78%–86% unobstructed chart height:
    /// Priority: Signals Disabled > Risk Lock > News Blackout > Expiry Drift > PiP Toast.
    @ViewBuilder
    private var singlePriorityAlertSlot: some View {
        if case .signalsDisabled(let reason) = orchestrator.healthState {
            compactPriorityBanner(
                icon: "exclamationmark.octagon.fill",
                text: "Signals Paused: \(reason)",
                color: palette.bearish.color,
                actionTitle: "Check",
                action: { onOpenDrawer(.protocolInspector) }
            )
        } else if case .riskGuardBlind = orchestrator.healthState {
            compactPriorityBanner(
                icon: "exclamationmark.triangle.fill",
                text: "Order Feed Delayed • Half Size Active",
                color: palette.bearish.color,
                actionTitle: "Check",
                action: { onOpenDrawer(.protocolInspector) }
            )
        } else if let riskBannerText = activeRiskLockBannerText {
            compactPriorityBanner(
                icon: "lock.fill",
                text: riskBannerText,
                color: palette.bearish.color
            )
        } else if let news = orchestrator.activeNewsBlackout {
            compactPriorityBanner(
                icon: "newspaper.fill",
                text: "News Pause: \(news.currency) \(news.title)",
                color: palette.warning.color
            )
        } else if let exp = orchestrator.activeExpiryValidation, !exp.isUIAligned {
            compactPriorityBanner(
                icon: "clock.badge.exclamationmark",
                text: "Match Expiry on Chart (\(exp.effectiveHorizon.displayLabel))",
                color: palette.warning.color
            )
        } else if let pipToastMessage {
            compactPriorityBanner(
                icon: "pip.enter",
                text: pipToastMessage,
                color: palette.warning.color,
                actionTitle: "Hide",
                action: { self.pipToastMessage = nil }
            )
        }
    }

    private var activeRiskLockBannerText: String? {
        switch orchestrator.riskState {
        case .cooldownLocked:
            return "Safety Pause Active — Cooldown"
        case .dailyStopLocked:
            return "Daily Loss Limit Reached — Paused"
        case .dailyProfitLocked:
            return "Daily Profit Goal Locked — Done for Today"
        default:
            return nil
        }
    }

    private func compactPriorityBanner(
        icon: String,
        text: String,
        color: Color,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.textPrimary.color)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(color))
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(palette.usesBlur ? palette.webViewScrim.color : Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 10.0 / 255.0))
        )
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.70), lineWidth: 0.9))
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
