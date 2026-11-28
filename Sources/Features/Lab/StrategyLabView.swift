import SwiftUI

/// Purged & Embargoed Walk-Forward Strategy Lab + Politis-Romano Stationary Block Bootstrap UI.
public struct StrategyLabView: View {
    public let walkForwardEngine: WalkForwardEngine
    public let shadowSignalStore: ShadowSignalStore
    public let backupExportService: BackupExportService
    public let orchestrator: SignalOrchestrator
    public let activeConfig: ProtocolConfig
    public let thermalMonitor: ThermalBudgetMonitor

    @State private var selectedStrategy: StrategyID = .otcExhaustion1m5m
    @State private var selectedMarket: MarketKind = .otc
    @State private var selectedTimeframe: Timeframe = .m5
    @State private var selectedHorizon: ExpiryHorizon = .s300
    @State private var selectedEntryMode: EntryMode = .nextCandle
    @State private var isRunning = false
    @State private var outcome: WalkForwardOutcome?
    @State private var errorMessage: String?
    @State private var exportedCSVURL: URL?

    public init(
        walkForwardEngine: WalkForwardEngine,
        shadowSignalStore: ShadowSignalStore,
        backupExportService: BackupExportService,
        orchestrator: SignalOrchestrator,
        activeConfig: ProtocolConfig,
        thermalMonitor: ThermalBudgetMonitor
    ) {
        self.walkForwardEngine = walkForwardEngine
        self.shadowSignalStore = shadowSignalStore
        self.backupExportService = backupExportService
        self.orchestrator = orchestrator
        self.activeConfig = activeConfig
        self.thermalMonitor = thermalMonitor
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                skippedGatesBanner
                configurationCard
                runActionButton

                if let errorMessage {
                    ArcticGlassCard(cornerRadius: 16, thermalState: thermalMonitor.policy.state, accentBorder: ArcticGlassTheme.crimsonPut) {
                        Text(errorMessage)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(ArcticGlassTheme.crimsonPut)
                    }
                }

                if let outcome {
                    outcomeSection(outcome)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
    }

    private var skippedGatesBanner: some View {
        ArcticGlassCard(cornerRadius: 14, thermalState: thermalMonitor.policy.state, accentBorder: ArcticGlassTheme.arcticAmber) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(ArcticGlassTheme.arcticAmber)
                Text("Gates skipped in replay: ForexFactory news blackout, Deriv/OANDA anomaly veto, OTC crowd sentiment.")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)
            }
        }
    }

    private var configurationCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Pooled Walk-Forward Strategy Lab")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    InfoTipButton(topic: .walkForwardLab)
                }

                Picker("Market", selection: $selectedMarket) {
                    Text("Live").tag(MarketKind.live)
                    Text("OTC").tag(MarketKind.otc)
                }
                .pickerStyle(.segmented)
                .onChange(of: selectedMarket) { _, newMarket in
                    selectedStrategy = (newMarket == .otc) ? .otcExhaustion1m5m : .liveMeanReversion1m5m
                }

                HStack {
                    Text("Strategy")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Spacer()
                    Picker("Strategy", selection: $selectedStrategy) {
                        ForEach(availableStrategies, id: \.self) { strat in
                            Text(strategyLabel(strat)).tag(strat)
                        }
                    }
                    .tint(ArcticGlassTheme.arcticCyan)
                }

                HStack {
                    Text("Signal Timeframe")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Spacer()
                    Picker("Timeframe", selection: $selectedTimeframe) {
                        ForEach(Timeframe.allCases, id: \.self) { tf in
                            Text(tf.displayLabel).tag(tf)
                        }
                    }
                    .tint(ArcticGlassTheme.arcticCyan)
                }

                HStack {
                    Text("Desired Expiry")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Spacer()
                    Picker("Expiry", selection: $selectedHorizon) {
                        ForEach(ExpiryHorizon.allCases, id: \.self) { h in
                            Text(h.displayLabel).tag(h)
                        }
                    }
                    .tint(ArcticGlassTheme.arcticCyan)
                }

                let resolved = selectedHorizon.resolved(against: activeConfig.verifiedExpirySlots)
                if resolved != selectedHorizon {
                    Text("Unverified slot \(selectedHorizon.displayLabel) -> graded on nearest verified slot \(resolved.displayLabel)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.arcticAmber)
                }

                HStack {
                    HStack(spacing: 4) {
                        Text("Entry Mode")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                        InfoTipButton(topic: .currentCandleMode, iconSize: 13)
                    }
                    Spacer()
                    Picker("Entry Mode", selection: $selectedEntryMode) {
                        Text("NEXT_CANDLE").tag(EntryMode.nextCandle)
                        if EntryMode.currentCandle.isAllowed(for: selectedTimeframe) {
                            Text("CURRENT_CANDLE").tag(EntryMode.currentCandle)
                        }
                    }
                    .tint(ArcticGlassTheme.arcticCyan)
                }

                Text("Bootstrap Paths: \(thermalMonitor.policy.bootstrapPathBudget) (\(thermalMonitor.policy.label))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
    }

    private var availableStrategies: [StrategyID] {
        switch selectedMarket {
        case .live:
            return [.liveMeanReversion1m5m, .liveTrendPullback1m5m, .liveStructural30m1h]
        case .otc:
            return [.otcExhaustion1m5m, .otcDriftContinuation1m5m]
        }
    }

    private var runActionButton: some View {
        let thermalBlocked = thermalMonitor.policy.bootstrapPathBudget == 0
        return Button {
            Task { await executeWalkForward() }
        } label: {
            HStack(spacing: 8) {
                if isRunning {
                    ProgressView().tint(ArcticGlassTheme.canvasTop)
                } else {
                    Image(systemName: "play.fill")
                }
                Text(thermalBlocked ? "Paused (Thermal State Serious/Critical)" : "Run Purged Walk-Forward & Bootstrap")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .foregroundStyle(thermalBlocked ? ArcticGlassTheme.textSecondary : ArcticGlassTheme.canvasTop)
            .background(
                RoundedRectangle(cornerRadius: 15)
                    .fill(
                        thermalBlocked
                            ? AnyShapeStyle(ArcticGlassTheme.flatThermalSurface)
                            : AnyShapeStyle(ArcticGlassTheme.callMintCyanGradient)
                    )
            )
        }
        .disabled(isRunning || thermalBlocked)
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func outcomeSection(_ outcome: WalkForwardOutcome) -> some View {
        switch outcome {
        case .insufficientData(let reason, let count):
            ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state, accentBorder: ArcticGlassTheme.arcticAmber) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "hourglass.badge.plus")
                            .foregroundStyle(ArcticGlassTheme.arcticAmber)
                        Text("Insufficient Data (Promotion Blocked)")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.arcticAmber)
                    }
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Text("OOS Trades Evaluated: \(count) / 200 minimum required across pooled selected symbols.")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            }

        case .completed(let report):
            VStack(spacing: 12) {
                if report.usedSyntheticPayouts {
                    ArcticGlassCard(cornerRadius: 14, thermalState: thermalMonitor.policy.state, accentBorder: ArcticGlassTheme.arcticAmber) {
                        Text("Simulated Payout Assumption — Pending Live Payout Capture")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(ArcticGlassTheme.arcticAmber)
                    }
                }

                ArcticGlassCard(
                    cornerRadius: 18,
                    thermalState: thermalMonitor.policy.state,
                    accentBorder: report.passesDemoPromotionGate ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(report.passesDemoPromotionGate ? "DEMO PROMOTION PASSED" : "PROMOTION GATE FAILED")
                                .font(.system(size: 14, weight: .heavy, design: .rounded))
                                .foregroundStyle(report.passesDemoPromotionGate ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut)
                            Spacer()
                            Text("N = \(report.oosTradeCount)")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                        }
                        metricRow("OOS Win Rate", String(format: "%.2f%%", report.oosWinRate * 100))
                        metricRow("Wilson 95% Lower", String(format: "%.2f%%", report.wilsonLower95 * 100))
                        metricRow("Positive Fold Ratio", String(format: "%.0f%%", report.positiveFoldRatio * 100))
                        metricRow("Effective Expiry", report.effectiveExpiryHorizon.displayLabel)
                    }
                }

                // Tap-Lag Stress Matrix
                ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tap-Lag EV Stress Grid")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        ForEach(report.evByTapLag.keys.sorted(), id: \.self) { lag in
                            let ev = report.evByTapLag[lag] ?? 0
                            metricRow(
                                String(format: "+%.1fs Tap Lag", lag),
                                String(format: "%+.2f%%", ev * 100),
                                valueColor: ev >= 0.02 ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut
                            )
                        }
                    }
                }

                // Payout Tier Stress Matrix
                ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Payout Stress Matrix")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        ForEach(report.evByPayoutTier.keys.sorted(), id: \.self) { tier in
                            let ev = report.evByPayoutTier[tier] ?? 0
                            metricRow(
                                "\(Int((tier * 100).rounded()))% Payout",
                                String(format: "%+.2f%%", ev * 100),
                                valueColor: ev >= 0.02 ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut
                            )
                        }
                    }
                }

                // Stationary Block Bootstrap Risk Metrics
                ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Stationary Block Bootstrap (250-Trade Paths)")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        metricRow("P50 Max Drawdown", String(format: "%.1f%%", report.bootstrapP50MDD * 100))
                        metricRow(
                            "P95 Max Drawdown (<= 25%)",
                            String(format: "%.1f%%", report.bootstrapP95MDD * 100),
                            valueColor: report.bootstrapP95MDD <= 0.25 ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut
                        )
                        metricRow("P99 Max Drawdown", String(format: "%.1f%%", report.bootstrapP99MDD * 100))
                        metricRow("P99 Max Losing Streak", "\(report.bootstrapP99LossStreak) losses")
                        metricRow("P(DD >= 20%)", String(format: "%.1f%%", report.probabilityDD20Pct * 100))
                    }
                }

                Button {
                    Task {
                        if let url = try? await backupExportService.exportStrategyLabCSV(report: report) {
                            exportedCSVURL = url
                        }
                    }
                } label: {
                    Label(
                        exportedCSVURL == nil ? "Export CSV to Documents/Exports" : "Saved: \(exportedCSVURL!.lastPathComponent)",
                        systemImage: "square.and.arrow.up"
                    )
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(ArcticGlassTheme.arcticCyan)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(ArcticGlassTheme.flatThermalSurface))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func metricRow(_ label: String, _ value: String, valueColor: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor ?? ArcticGlassTheme.textPrimary)
        }
    }

    private func executeWalkForward() async {
        isRunning = true
        errorMessage = nil
        exportedCSVURL = nil
        defer { isRunning = false }

        let symbols: [String] = {
            let matchingSelected = orchestrator.selectedPairs
                .filter { $0.marketKind == selectedMarket }
                .map(\.symbol)
            if !matchingSelected.isEmpty { return matchingSelected }
            if !orchestrator.activeChartSymbol.isEmpty { return [orchestrator.activeChartSymbol] }
            return Array(orchestrator.instrumentsBySymbol.values.filter { $0.marketKind == selectedMarket }.prefix(5).map(\.symbol))
        }()

        let effectiveHorizon = selectedHorizon.resolved(against: activeConfig.verifiedExpirySlots)
        let effectiveEntry: EntryMode = selectedEntryMode.isAllowed(for: selectedTimeframe) ? selectedEntryMode : .nextCandle
        let pooled = PooledStrategyKey(
            strategyID: selectedStrategy,
            marketKind: selectedMarket,
            expiryHorizon: effectiveHorizon,
            entryMode: effectiveEntry
        )
        let cfg = WalkForwardConfig(
            pooledKey: pooled,
            symbols: symbols,
            signalTimeframe: selectedTimeframe,
            bootstrapPaths: max(1000, thermalMonitor.policy.bootstrapPathBudget)
        )

        do {
            let result = try await walkForwardEngine.run(
                config: cfg,
                verifiedExpirySlots: activeConfig.verifiedExpirySlots
            )
            self.outcome = result
            if case .completed(let report) = result, report.passesDemoPromotionGate {
                try? await shadowSignalStore.markLabPromotionPassed(
                    for: pooled,
                    labOOSWinRate: report.oosWinRate,
                    labOOSTrades: report.oosTradeCount
                )
            }
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    private func strategyLabel(_ id: StrategyID) -> String {
        switch id {
        case .liveMeanReversion1m5m: return "Live Mean-Rev (1m/5m)"
        case .liveTrendPullback1m5m: return "Live Trend-Pullback (1m/5m)"
        case .liveStructural30m1h: return "Live SMC Structural (30m/1h)"
        case .otcExhaustion1m5m: return "OTC Exhaustion Fade (1m/5m)"
        case .otcDriftContinuation1m5m: return "OTC Drift Continuation (1m/5m)"
        case .s1QuantMeanReversion: return "S1 Quant Mean-Reversion"
        case .s2DynamicSRRejection: return "S2 Dynamic S/R Rejection"
        case .s3HTFMomentumPullback: return "S3 HTF Momentum Pullback"
        case .s4SqueezeBreakout: return "S4 Squeeze Breakout"
        case .s5OTCRoundExhaustion: return "S5 OTC Round Exhaustion"
        case .s6MicrostructureSpot: return "S6 Microstructure Spot (5s/30s)"
        }
    }
}
