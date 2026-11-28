import SwiftUI

/// Consolidated sheet router eliminating multi-sheet SwiftUI presentation collisions and 350ms races.
public enum ActiveHUDDrawer: String, Identifiable, Sendable {
    case confluenceBreakdown
    case radarAndAuditLog
    case settings
    case protocolInspector
    case crashLogs

    public var id: String { rawValue }
}

// MARK: - Drawer 1: Plain-English Signal Breakdown + Collapsed Advanced Quant Details

@MainActor
public struct ConfluenceMathDrawerView: View {
    @Bindable public var orchestrator: SignalOrchestrator
    public let thermalState: ProcessInfo.ThermalState
    public let onResetSignal: () -> Void
    public let onTriggerManualScan: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showAdvancedQuant: Bool = false

    public init(
        orchestrator: SignalOrchestrator,
        thermalState: ProcessInfo.ThermalState,
        onResetSignal: @escaping () -> Void,
        onTriggerManualScan: @escaping () -> Void
    ) {
        self.orchestrator = orchestrator
        self.thermalState = thermalState
        self.onResetSignal = onResetSignal
        self.onTriggerManualScan = onTriggerManualScan
    }

    private var palette: KairOSPalette { KairOSThemeManager.shared.currentPalette }

    private var activeDiagnostics: PairLiveDiagnostics? {
        orchestrator.diagnosticsBySymbol[orchestrator.activeChartSymbol]
    }

    private var activeLocked: LockedSignal? {
        if case .lockedSignal(let sig) = orchestrator.armingState,
           sig.symbol == orchestrator.activeChartSymbol
        {
            return sig
        }
        return nil
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)

                ScrollView {
                    VStack(spacing: 12) {
                        headerSummaryCard
                        plainEnglishChecklistCard
                        advancedQuantDisclosureCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Signal Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if activeLocked != nil {
                        Button("Dismiss") {
                            onResetSignal()
                            dismiss()
                        }
                        .foregroundStyle(palette.warning.color)
                        .fontWeight(.bold)
                    } else {
                        Button("Scan") {
                            onTriggerManualScan()
                        }
                        .foregroundStyle(palette.accent.color)
                        .fontWeight(.bold)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(palette.accent.color)
                        .fontWeight(.bold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var headerSummaryCard: some View {
        let tint: Color = {
            if let sig = activeLocked {
                return sig.direction == .call ? palette.bullish.color : palette.bearish.color
            }
            if case .blocked = orchestrator.armingState { return palette.bearish.color }
            return palette.accent.color
        }()

        return ArcticGlassCard(cornerRadius: 18, thermalState: thermalState, accentBorder: tint) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let sig = activeLocked {
                        Text(sig.direction == .call ? "BUY ▲ (CALL)" : "SELL ▼ (PUT)")
                            .font(.system(size: 18, weight: .black, design: .rounded))
                            .foregroundStyle(tint)
                    } else {
                        Text(stateHeadline)
                            .font(.system(size: 17, weight: .black, design: .rounded))
                            .foregroundStyle(tint)
                    }
                    Spacer()
                    InfoTipButton(topic: .signalBanner)
                }

                if let sig = activeLocked {
                    Text(sig.rationale.isEmpty ? "Locked trade setup for next candle" : sig.rationale)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textPrimary.color)

                    HStack(spacing: 8) {
                        kvPill("Confidence", "\(sig.confluencePct)%")
                        kvPill("Entry Zone", plainEnglishSafeMargin(sig.safeMargin))
                        kvPill("Expiry", sig.expiryHorizon.displayLabel)
                    }

                    HStack(spacing: 8) {
                        kvPill("Analysis", warmupTierLabel(sig.warmupTier))
                        kvPill("Countdown", orchestrator.formattedExpiryCountdown(for: sig))
                        kvPill("Payout", "\(Int((sig.payoutDecimal * 100.0).rounded()))%")
                    }
                } else {
                    Text(stateDetail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textSecondary.color)

                    HStack(spacing: 8) {
                        kvPill("History", "\(orchestrator.activeBarCount) bars")
                        kvPill("Timeframe", timeframeSelectionLabel)
                        kvPill("Min Payout", "\(Int((orchestrator.minPayoutRatio * 100.0).rounded()))%")
                    }
                }
            }
        }
    }

    /// Plain-English 5-row checkmark checklist at the top of the drawer.
    private var plainEnglishChecklistCard: some View {
        let items: [ConfirmationItem] = activeLocked?.confirmations
            ?? orchestrator.lastConfluenceEvaluation?.alignedItems
            ?? []
        let familiesPresent = Set(items.map(\.family))
        let isSafetyClear: Bool = {
            if orchestrator.healthState != .healthy { return false }
            if orchestrator.activeNewsBlackout != nil { return false }
            if case .blocked = orchestrator.armingState { return false }
            if let eval = orchestrator.lastConfluenceEvaluation,
               case .hardVeto = eval.noSignalReason
            {
                return false
            }
            return true
        }()

        let rows: [(title: String, detail: String, passed: Bool)] = [
            (
                "Trend Direction",
                detailForFamilies([.macroStructure], in: items, fallback: "Checks overall chart trend alignment"),
                familiesPresent.contains(.macroStructure)
            ),
            (
                "Key Price Level",
                detailForFamilies([.dynamicSRPsychology, .quantVolatility], in: items, fallback: "Checks support, resistance & band extremes"),
                familiesPresent.contains(.dynamicSRPsychology) || familiesPresent.contains(.quantVolatility)
            ),
            (
                "Momentum & Exhaustion",
                detailForFamilies([.htfMomentum], in: items, fallback: "Checks higher-timeframe momentum agreement"),
                familiesPresent.contains(.htfMomentum)
            ),
            (
                "Candle Confirmation",
                detailForFamilies([.microExhaustion, .quantVolatility], in: items, fallback: "Checks closing candle rejection or breakout"),
                familiesPresent.contains(.microExhaustion) || familiesPresent.contains(.quantVolatility)
            ),
            (
                "Market Safety Checks",
                isSafetyClear ? "Payout, spread, news & anti-chop filters passed" : "A safety filter or risk rule is active",
                isSafetyClear
            ),
        ]

        let passedCount = rows.filter(\.passed).count

        return ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Setup Checklist")
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.accent.color)
                    Spacer()
                    Text("\(passedCount) / 5 Passed")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(passedCount >= 3 ? palette.bullish.color : palette.textSecondary.color)
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: row.passed ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(row.passed ? palette.bullish.color : palette.textSecondary.color.opacity(0.6))
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title)
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .foregroundStyle(palette.textPrimary.color)
                            Text(row.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textSecondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    /// Collapsed-by-default DisclosureGroup containing all institutional quant telemetry (Hurst, VR, CHOP, OU, EV, L5R, RTT).
    private var advancedQuantDisclosureCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
            DisclosureGroup(isExpanded: $showAdvancedQuant) {
                VStack(alignment: .leading, spacing: 10) {
                    Divider().overlay(palette.border.color)

                    if let sig = activeLocked {
                        Text("Statistical Calibration")
                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                            .foregroundStyle(palette.accent.color)
                        kvRow(
                            "Est. Win Rate",
                            sig.isDemoWarmupUncalibrated
                                ? "Warmup (N=\(sig.sampleCount)/30)"
                                : String(format: "%.1f%%", sig.estimatedWinRate * 100.0)
                        )
                        kvRow("Calibrated EV", String(format: "%+.2f%%", sig.expectedValue * 100.0))
                        kvRow("Effective / Strong Families", "\(sig.effectiveConfirmations)F / \(sig.strongConfirmations)S")
                    }

                    if let diag = activeDiagnostics {
                        Text("Feed & Latency")
                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                            .foregroundStyle(palette.accent.color)
                        kvRow("Pair", "\(diag.displayName) (\(diag.marketKind.displayLabel))")
                        kvRow("Last Price", String(format: "%.5f", diag.lastPrice))
                        kvRow("Tick Source", diag.tickSource.rawValue)
                        kvRow("History Loaded", "\(diag.barsCollectedM1) (1m) • \(diag.barsCollectedM5) (5m) / \(orchestrator.historyTargetBars)")
                        if let lat = orchestrator.tickLatencyMs {
                            kvRow("Tick Latency", String(format: "%.0f ms", lat))
                        }
                        if let rtt = orchestrator.wsRttMs {
                            kvRow("WS Ping RTT", String(format: "%.0f ms", rtt))
                        }
                        if let offset = orchestrator.serverClockOffsetMs {
                            kvRow("Server Clock Offset", String(format: "%+.0f ms", offset))
                        }

                        if let regime = diag.regime {
                            Divider().overlay(palette.border.color)
                            HStack {
                                Text("Regime, Kalman & OU Half-Life")
                                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(palette.accent.color)
                                Spacer()
                                InfoTipButton(topic: .regimeAndOU, iconSize: 13)
                            }
                            kvRow("Regime", regime.regime.rawValue.uppercased())
                            kvRow("Warmup Tier", regime.warmupTier.rawValue.uppercased())
                            kvRow("Hurst H(2)", String(format: "%.3f", regime.hurstH2))
                            kvRow("Lo-MacKinlay VR(4) / Z*(4)", String(format: "%.3f / %+.2f", regime.varianceRatio4, regime.zStar4))
                            kvRow("CHOP(14)", String(format: "%.1f", regime.chop14))
                            kvRow("Pin-Risk Kill-Switch", regime.isPinRiskBlocked ? "BLOCKED (FLAT)" : "CLEAR")
                            kvRow("OU Half-Life", regime.ouHalfLifeBars.map { String(format: "%.2f bars", $0) } ?? "N/A")
                            kvRow("UTC Session", regime.session.rawValue)
                        }

                        if diag.marketKind == .otc {
                            Divider().overlay(palette.border.color)
                            Text("OTC Shields")
                                .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                .foregroundStyle(palette.warning.color)
                            if let toxic = diag.toxicReading {
                                kvRow("Toxic Score", String(format: "%.0f / 100 (%@)", toxic.score, toxic.band.rawValue.uppercased()))
                                kvRow("Last-5s Reversals (L5R)", String(format: "%.1f%%", toxic.l5rRate * 100.0))
                                kvRow("Wick-to-Body Ratio", String(format: "%.2f", toxic.wickBodyRatio))
                                kvRow("5-pt Payout Drop Guard", toxic.payoutCompressionOverrideActive ? "ACTIVE" : "Clear")
                            }
                            if let crowd = diag.crowdTrapReading {
                                kvRow("Retail CALL Herd", crowd.crowdCallRatio.map { String(format: "%.0f%%", $0 * 100.0) } ?? "Waiting")
                                kvRow("Crowd Herd Veto (>70%)", (crowd.isSentimentVetoedForCall || crowd.isSentimentVetoedForPut) ? "ACTIVE" : "Clear")
                                kvRow("Round-Number Pin Guard", crowd.isRoundNumberPinRisk ? "Sweep Reclaim Required" : "Clear")
                            }
                        }
                    } else {
                        Text("Waiting for live quotes from your open Quotex chart...")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary.color)
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "function")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(palette.accent.color)
                    Text("Advanced Quant Details")
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary.color)
                    Spacer()
                }
            }
            .tint(palette.accent.color)
        }
    }

    private func detailForFamilies(
        _ families: [ConfirmationFamily],
        in items: [ConfirmationItem],
        fallback: String
    ) -> String {
        let matched = items.filter { families.contains($0.family) }
        if matched.isEmpty { return fallback }
        return matched.map(\.label).joined(separator: " • ")
    }

    private func plainEnglishSafeMargin(_ state: SafeMarginState) -> String {
        switch state {
        case .optimal: return "Good Entry Zone"
        case .marginal: return "Wait for Pullback"
        case .doNotChase: return "Too Late — Skip"
        case .deepPullbackCaution: return "Deep Pullback"
        case .closingSoon, .cutoffLocked, .expiredWaitNext: return "Closing Soon"
        case .invalidated: return "Setup Broken"
        }
    }

    private func warmupTierLabel(_ tier: WarmupTier) -> String {
        switch tier {
        case .cold: return "Warming Up"
        case .fastStart: return "Quick Scan"
        case .standard: return "Standard"
        case .fullQuant: return "Full Analysis"
        }
    }

    private var stateHeadline: String {
        switch orchestrator.armingState {
        case .noSignalFound: return "WAIT — NO SETUP"
        case .blocked, .disciplineTelemetryOnly: return "PAUSED — SAFETY GUARD"
        case .loadingHistory, .autoScrolling: return "LOADING HISTORY"
        case .manualScrollRequired: return "MORE HISTORY NEEDED"
        case .scanningPhase: return "SCANNING CHART"
        case .idle: return "READY TO SCAN"
        default: return "SCANNING"
        }
    }

    private var stateDetail: String {
        switch orchestrator.armingState {
        case .noSignalFound(let reason): return reason.displayLabel
        case .blocked(let reason): return reason.displayLabel
        case .disciplineTelemetryOnly(let reason): return reason
        case .manualScrollRequired(let l, let t): return "Tap Load History or drag chart left (\(l)/\(t) bars)."
        default: return "Waiting for at least 3 independent setup checks to agree."
        }
    }

    private var timeframeSelectionLabel: String {
        switch orchestrator.scanTimeframeSelection {
        case .auto: return "Auto"
        case .manual(let tf): return tf.displayLabel
        }
    }

    private func kvPill(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.textSecondary.color)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.textPrimary.color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(palette.flatThermalSurface.color))
    }

    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textSecondary.color)
            Spacer()
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.textPrimary.color)
        }
    }
}

// MARK: - Drawer 2: Multi-Pair Session Radar (Bound Directly to `orchestrator.radarEntries`) + Audit Log

@MainActor
public struct RadarAndAuditDrawerView: View {
    public enum Segment: String, CaseIterable, Identifiable {
        case radar = "Pair Radar"
        case audit = "Trade Log"
        public var id: String { rawValue }
    }

    @Bindable public var container: KairosAppContainer
    public let onSelectTab: (KairosTab) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedSegment: Segment = .radar
    @State private var activeFillCount: Int = 0
    @State private var shadowSignalCount: Int = 0

    public init(
        container: KairosAppContainer,
        onSelectTab: @escaping (KairosTab) -> Void
    ) {
        self.container = container
        self.onSelectTab = onSelectTab
    }

    private var palette: KairOSPalette { KairOSThemeManager.shared.currentPalette }
    private var orchestrator: SignalOrchestrator { container.orchestrator }
    private var thermalState: ProcessInfo.ThermalState { container.thermalMonitor.policy.state }

    /// Primary binding to `orchestrator.radarEntries` with instant fallback if catalog hasn't scored yet.
    private var displayedRadarEntries: [PairRadarEntry] {
        if !orchestrator.radarEntries.isEmpty {
            return orchestrator.radarEntries
        }
        return orchestrator.instrumentsBySymbol.values
            .filter(\.isOpen)
            .sorted { $0.turboPayoutPct > $1.turboPayoutPct }
            .map { inst in
                PairRadarEntry(
                    symbol: inst.symbol,
                    displayName: inst.displayName,
                    marketKind: inst.marketKind,
                    freshnessTier: .payoutOnlyUnscanned,
                    isOpen: inst.isOpen,
                    payoutPct: inst.turboPayoutPct,
                    pairQualityScore: nil,
                    qualityBand: .unscanned,
                    rankScore: inst.turboPayoutPct
                )
            }
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: thermalState)

                VStack(spacing: 10) {
                    Picker("Drawer Section", selection: $selectedSegment) {
                        ForEach(Segment.allCases) { seg in
                            Text(seg.rawValue).tag(seg)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    ScrollView {
                        VStack(spacing: 10) {
                            if selectedSegment == .radar {
                                radarContent
                            } else {
                                auditLogContent
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                    }
                }
            }
            .navigationTitle(selectedSegment.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(palette.accent.color)
                        .fontWeight(.bold)
                }
            }
            .task {
                await loadAuditCounts()
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var radarContent: some View {
        let scoredCount = displayedRadarEntries.filter { $0.pairQualityScore != nil }.count
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pair Quality Radar")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary.color)
                    Text("\(scoredCount) scored • \(displayedRadarEntries.count) open pairs • Min \(Int((orchestrator.minPayoutRatio * 100.0).rounded()))%")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary.color)
                }
                Spacer()
                Button("Full Scanner") {
                    dismiss()
                    onSelectTab(.scanner)
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(palette.onAccentText.color)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(palette.accent.color))
                .buttonStyle(.plain)
            }
        }

        if displayedRadarEntries.isEmpty {
            ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                Text("Open Quotex on the Deck to load live and OTC pairs into the Pair Radar.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary.color)
            }
        } else {
            ForEach(displayedRadarEntries.prefix(30)) { entry in
                let isActive = entry.symbol == orchestrator.activeChartSymbol
                let payoutCol = payoutColor(for: entry.payoutPct)
                let (badgeLabel, badgeColor) = qualityBadge(for: entry.pairQualityScore)

                ArcticGlassCard(
                    cornerRadius: 15,
                    thermalState: thermalState,
                    accentBorder: isActive ? palette.accent.color : nil
                ) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(entry.displayName)
                                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(palette.textPrimary.color)
                                Text(entry.marketKind.displayLabel)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(entry.marketKind == .otc ? palette.warning.color : palette.bullish.color)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(palette.flatThermalSurface.color))
                                if isActive {
                                    Text("ON CHART")
                                        .font(.system(size: 8.5, weight: .black, design: .monospaced))
                                        .foregroundStyle(palette.accent.color)
                                }
                            }

                            HStack(spacing: 8) {
                                Text(badgeLabel)
                                    .font(.system(size: 9.5, weight: .black, design: .rounded))
                                    .foregroundStyle(badgeColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(badgeColor.opacity(0.16)))

                                if let score = entry.pairQualityScore {
                                    Text("Score \(score)")
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.textPrimary.color)
                                }

                                Text("\(Int(entry.payoutPct.rounded()))%")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(payoutCol)

                                if entry.barsLoaded > 0 {
                                    Text("\(entry.barsLoaded) bars")
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.textSecondary.color)
                                }
                            }
                        }

                        Spacer()

                        Button {
                            Task {
                                await orchestrator.switchChartToAsset(symbol: entry.symbol)
                                dismiss()
                            }
                        } label: {
                            Text(isActive ? "Active" : "Switch")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(isActive ? palette.textSecondary.color : palette.onAccentText.color)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .background(
                                    Capsule().fill(isActive ? palette.flatThermalSurface.color : palette.bullish.color)
                                )
                        }
                        .disabled(isActive)
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Plain-English Pair Quality bands: Best Pair (75–100), Watch (50–74), Avoid (< 50).
    private func qualityBadge(for score: Int?) -> (String, Color) {
        guard let score else {
            return ("Tap to Scan", palette.textSecondary.color)
        }
        if score >= 75 {
            return ("Best Pair", palette.bullish.color)
        }
        if score >= 50 {
            return ("Watch", palette.warning.color)
        }
        return ("Avoid", palette.bearish.color)
    }

    @ViewBuilder
    private var auditLogContent: some View {
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(orchestrator.isDemoAccount ? "Demo Session Summary" : "Real Session Summary")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary.color)
                    Spacer()
                    Button("Open Ledger") {
                        dismiss()
                        onSelectTab(.ledger)
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(palette.accent.color))
                    .buttonStyle(.plain)
                }

                auditRow(
                    "Account Balance",
                    String(format: "$%.2f", orchestrator.isDemoAccount ? orchestrator.demoBalance : orchestrator.liveBalance)
                )
                auditRow("Staking Mode", orchestrator.recoveryPolicy == .singleSniper ? "Mode A • Safe Flat Stake" : "Mode B • 1-Step Recovery")
                auditRow("Safety Guard", riskStateSummary)
                auditRow("Recorded Trades", "\(activeFillCount)")
                auditRow("Tracked Signals", "\(shadowSignalCount)")
            }
        }

        let evaluatedDiagnostics = orchestrator.diagnosticsBySymbol.values
            .filter { $0.latestCandidate != nil }
            .sorted { $0.updatedAt > $1.updatedAt }

        if evaluatedDiagnostics.isEmpty {
            ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                Text("Auto-verified win/loss signal results appear here as locked signals finish.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary.color)
            }
        } else {
            ForEach(evaluatedDiagnostics, id: \.symbol) { diag in
                if let cand = diag.latestCandidate {
                    ArcticGlassCard(cornerRadius: 14, thermalState: thermalState) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(cand.direction == .call ? "BUY ▲" : "SELL ▼")
                                        .font(.system(size: 10.5, weight: .black, design: .rounded))
                                        .foregroundStyle(cand.direction == .call ? palette.bullish.color : palette.bearish.color)
                                    Text(diag.displayName)
                                        .font(.system(size: 12.5, weight: .bold))
                                        .foregroundStyle(palette.textPrimary.color)
                                    Text(cand.bucket.expiryHorizon.displayLabel)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.textSecondary.color)
                                }
                                Text(
                                    String(
                                        format: "Win %.0f%% (N=%d) • Payout %d%%",
                                        (cand.rollingBucketWinRate ?? cand.calibratedWinProb) * 100.0,
                                        cand.rollingBucketSampleCount,
                                        Int((cand.payoutDecimal * 100.0).rounded())
                                    )
                                )
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.textSecondary.color)
                            }
                            Spacer()
                            Text(cand.isShadowOnly ? "TRACKING" : "ACTIVE")
                                .font(.system(size: 9, weight: .heavy, design: .monospaced))
                                .foregroundStyle(cand.isShadowOnly ? palette.warning.color : palette.bullish.color)
                        }
                    }
                }
            }
        }
    }

    private var riskStateSummary: String {
        switch orchestrator.riskState {
        case .active(let frac):
            return String(format: "Active (%.1f%% stake)", frac * 100.0)
        case .cautionHalfSize(let frac, _):
            return String(format: "Caution Half-Size (%.1f%%)", frac * 100.0)
        case .recoveryStep1Active(let frac, let mult, _, let sym):
            return String(format: "1-Step Recovery %.2fx (%.1f%% • %@)", mult, frac * 100.0, sym)
        case .cooldownLocked:
            return "Cooldown Pause Active"
        case .dailyStopLocked:
            return "Daily Loss Limit Reached"
        case .dailyProfitLocked:
            return "Daily Profit Goal Locked"
        }
    }

    private func payoutColor(for payoutPct: Double) -> Color {
        let minPct = orchestrator.minPayoutRatio * 100.0
        if payoutPct < minPct - 10.0 {
            return palette.bearish.color
        } else if payoutPct < minPct {
            return palette.warning.color
        }
        return palette.bullish.color
    }

    private func auditRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 12))
                .foregroundStyle(palette.textSecondary.color)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.textPrimary.color)
        }
    }

    private func loadAuditCounts() async {
        if orchestrator.isDemoAccount {
            activeFillCount = (try? await container.demoLedgerStore.totalFillCount()) ?? 0
        } else {
            activeFillCount = (try? await container.realLedgerStore.totalFillCount()) ?? 0
        }
        shadowSignalCount = (try? await container.shadowSignalStore.totalSignalCount()) ?? 0
    }
}
