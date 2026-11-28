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

// MARK: - Drawer 1: Confluence & Math Breakdown

@MainActor
public struct ConfluenceMathDrawerView: View {
    @Bindable public var orchestrator: SignalOrchestrator
    public let thermalState: ProcessInfo.ThermalState
    public let onResetSignal: () -> Void
    public let onTriggerManualScan: () -> Void

    @Environment(\.dismiss) private var dismiss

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
                        orthogonalConfirmationsCard
                        if let diag = activeDiagnostics {
                            marketTelemetryCard(diag)
                            if let regime = diag.regime {
                                quantRegimeCard(regime)
                            }
                            if diag.marketKind == .otc {
                                otcShieldsCard(diag)
                            }
                        } else {
                            ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
                                Text("Waiting for live ticks from your open Quotex chart...")
                                    .font(.system(size: 13))
                                    .foregroundStyle(palette.textSecondary.color)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Confluence & Math")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if activeLocked != nil {
                        Button("Reset") {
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
                        Text(sig.direction == .call ? "LOCKED CALL ▲" : "LOCKED PUT ▼")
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
                    Text(sig.rationale.isEmpty ? "Locked anti-repaint setup" : sig.rationale)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textPrimary.color)

                    HStack(spacing: 8) {
                        kvPill("Confluence", "\(sig.confluencePct)% (\(sig.tier.displayLabel))")
                        kvPill("Safe-Margin", sig.safeMargin.badgeLabel)
                        kvPill("Expiry", sig.expiryHorizon.displayLabel)
                    }

                    HStack(spacing: 8) {
                        kvPill(
                            "Est. Win",
                            sig.isDemoWarmupUncalibrated
                                ? "Warmup \(sig.sampleCount)/30"
                                : String(format: "%.1f%%", sig.estimatedWinRate * 100.0)
                        )
                        kvPill("Calibrated EV", String(format: "%+.2f%%", sig.expectedValue * 100.0))
                        kvPill("Payout", "\(Int((sig.payoutDecimal * 100.0).rounded()))%")
                    }
                } else {
                    Text(stateDetail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textSecondary.color)

                    HStack(spacing: 8) {
                        kvPill("Timeframe", timeframeSelectionLabel)
                        kvPill("Policy", orchestrator.recoveryPolicy == .singleSniper ? "Mode A Sniper" : "Mode B 1-Step")
                        kvPill("Min Payout", "\(Int((orchestrator.minPayoutRatio * 100.0).rounded()))%")
                    }
                }
            }
        }
    }

    private var orthogonalConfirmationsCard: some View {
        let items: [ConfirmationItem] = activeLocked?.confirmations
            ?? orchestrator.lastConfluenceEvaluation?.alignedItems
            ?? []
        let effCount = activeLocked?.effectiveConfirmations
            ?? orchestrator.lastConfluenceEvaluation?.effectiveConfirmations
            ?? 0
        let strongCount = activeLocked?.strongConfirmations
            ?? orchestrator.lastConfluenceEvaluation?.strongConfirmations
            ?? 0

        return ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("5-Family Orthogonal Confluence")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.accent.color)
                    Spacer()
                    Text("\(effCount) Aligned • \(strongCount) Strong")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(effCount >= 3 ? palette.bullish.color : palette.textSecondary.color)
                }

                if items.isEmpty {
                    Text("Minimum 3 independent confirmation families (F1–F5) with zero opposing strong vetoes are required to lock a signal.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary.color)
                } else {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.bullish.color)
                            Text(item.label)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textPrimary.color)
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    private func marketTelemetryCard(_ diag: PairLiveDiagnostics) -> some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(diag.displayName)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary.color)
                    Text(diag.marketKind.displayLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(diag.marketKind == .otc ? palette.warning.color : palette.bullish.color)
                    Spacer()
                    Text(String(format: "%.5f", diag.lastPrice))
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.bullish.color)
                }
                Divider().overlay(palette.border.color)
                kvRow("Tick Source", diag.tickSource.rawValue)
                kvRow("Payout (Turbo / Std)", "\(Int(diag.turboPayoutPct.rounded()))% / \(Int(diag.standardPayoutPct.rounded()))%")
                kvRow("Loaded History", "\(diag.barsCollectedM1) (1m) • \(diag.barsCollectedM5) (5m) / Target \(orchestrator.historyTargetBars)")
                if let lat = orchestrator.tickLatencyMs {
                    kvRow("Tick Latency", String(format: "%.0f ms", lat))
                }
                if let rtt = orchestrator.wsRttMs {
                    kvRow("WS Ping RTT", String(format: "%.0f ms", rtt))
                }
                if let offset = orchestrator.serverClockOffsetMs {
                    kvRow("Server Clock Offset", String(format: "%+.0f ms", offset))
                }
            }
        }
    }

    private func quantRegimeCard(_ regime: RegimeSnapshot) -> some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Quant Regime, Kalman & OU Half-Life")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.accent.color)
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
                        .foregroundStyle(palette.textSecondary.color)
                    InfoTipButton(topic: .pinRisk, iconSize: 13)
                    Spacer()
                    Text(regime.isPinRiskBlocked ? "BLOCKED (FLAT)" : "CLEAR")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(regime.isPinRiskBlocked ? palette.bearish.color : palette.bullish.color)
                }
                kvRow("OU Half-Life", regime.ouHalfLifeBars.map { String(format: "%.2f bars", $0) } ?? "N/A")
                kvRow("UTC Session", regime.session.rawValue)
            }
        }
    }

    private func otcShieldsCard(_ diag: PairLiveDiagnostics) -> some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("OTC Toxic Radar & Crowd-Trap Shield")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.warning.color)
                    Spacer()
                    InfoTipButton(topic: .toxicRadar)
                    InfoTipButton(topic: .crowdTrap)
                }
                if let toxic = diag.toxicReading {
                    kvRow("Toxic Score", String(format: "%.0f / 100 (%@)", toxic.score, toxic.band.rawValue.uppercased()))
                    kvRow("Last-5s Reversals (L5R)", String(format: "%.1f%%", toxic.l5rRate * 100.0))
                    kvRow("Wick-to-Body Ratio", String(format: "%.2f", toxic.wickBodyRatio))
                    kvRow("5-pt Payout Drop Guard", toxic.payoutCompressionOverrideActive ? "ACTIVE (AUTO-SKIP)" : "Clear")
                } else {
                    Text("Toxic Radar activates once 25 closed candles are built.")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary.color)
                }
                if let crowd = diag.crowdTrapReading {
                    kvRow("Retail CALL Herd", crowd.crowdCallRatio.map { String(format: "%.0f%%", $0 * 100.0) } ?? "Waiting for depth")
                    kvRow("Crowd Herd Veto (>70%)", (crowd.isSentimentVetoedForCall || crowd.isSentimentVetoedForPut) ? "ACTIVE" : "Clear")
                    kvRow(".000/.500 Round Pin Guard", crowd.isRoundNumberPinRisk ? "Sweep Reclaim Required" : "Clear")
                }
            }
        }
    }

    private var stateHeadline: String {
        switch orchestrator.armingState {
        case .noSignalFound: return "NO SIGNAL FOUND"
        case .blocked: return "SIGNAL BLOCKED"
        case .loadingHistory(let l, let t): return "LOADING HISTORY (\(l)/\(t))"
        case .autoScrolling(let a): return "AUTO-SCROLLING (#\(a))"
        case .manualScrollRequired(let l, let t): return "MANUAL SCROLL (\(l)/\(t))"
        case .scanningPhase(let p): return p.displayLabel.uppercased()
        case .disciplineTelemetryOnly: return "DISCIPLINE MODE"
        case .idle: return "READY TO SCAN"
        default: return "SCANNING"
        }
    }

    private var stateDetail: String {
        switch orchestrator.armingState {
        case .noSignalFound(let reason): return reason.displayLabel
        case .blocked(let reason): return reason.displayLabel
        case .disciplineTelemetryOnly(let reason): return reason
        case .manualScrollRequired(let l, let t): return "Drag chart left to load \(max(0, t - l)) more closed candles."
        default: return "Awaiting closed-bar 5-family orthogonal confluence lock."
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
                .font(.system(size: 12))
                .foregroundStyle(palette.textSecondary.color)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.textPrimary.color)
        }
    }
}

// MARK: - Drawer 2: Multi-Pair Session Radar + Auto-Verified Win/Loss Audit Log

@MainActor
public struct RadarAndAuditDrawerView: View {
    public enum Segment: String, CaseIterable, Identifiable {
        case radar = "Session Radar"
        case audit = "Audit Log"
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

    private var rankedInstruments: [InstrumentInfo] {
        let minPct = orchestrator.minPayoutRatio * 100.0
        return orchestrator.instrumentsBySymbol.values
            .filter(\.isOpen)
            .sorted { lhs, rhs in
                let lhsHasDiag = orchestrator.diagnosticsBySymbol[lhs.symbol] != nil
                let rhsHasDiag = orchestrator.diagnosticsBySymbol[rhs.symbol] != nil
                if lhsHasDiag != rhsHasDiag { return lhsHasDiag }
                let lhsMeets = lhs.turboPayoutPct >= minPct
                let rhsMeets = rhs.turboPayoutPct >= minPct
                if lhsMeets != rhsMeets { return lhsMeets }
                if lhs.turboPayoutPct != rhs.turboPayoutPct { return lhs.turboPayoutPct > rhs.turboPayoutPct }
                return lhs.displayName < rhs.displayName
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
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Multi-Pair Session Radar")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary.color)
                    Text("\(orchestrator.radarEntries.count) scored • \(rankedInstruments.count) open pairs • Floor \(Int((orchestrator.minPayoutRatio * 100.0).rounded()))%")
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

        if rankedInstruments.isEmpty {
            ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                Text("Open Quotex on the Deck to populate live & OTC payout feeds for the Multi-Pair Session Radar.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary.color)
            }
        } else {
            ForEach(rankedInstruments.prefix(25)) { inst in
                let diag = orchestrator.diagnosticsBySymbol[inst.symbol]
                let isActive = inst.symbol == orchestrator.activeChartSymbol
                let payoutCol = payoutColor(for: inst.turboPayoutPct)

                ArcticGlassCard(
                    cornerRadius: 15,
                    thermalState: thermalState,
                    accentBorder: isActive ? palette.accent.color : nil
                ) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(inst.displayName)
                                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(palette.textPrimary.color)
                                Text(inst.marketKind.displayLabel)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(inst.marketKind == .otc ? palette.warning.color : palette.bullish.color)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(palette.flatThermalSurface.color))
                                if isActive {
                                    Text("ACTIVE")
                                        .font(.system(size: 8.5, weight: .black, design: .monospaced))
                                        .foregroundStyle(palette.accent.color)
                                }
                            }

                            HStack(spacing: 8) {
                                Text("Payout \(Int(inst.turboPayoutPct.rounded()))%")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(payoutCol)

                                if let diag {
                                    Text("\(diag.barsCollectedM1) bars")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.textSecondary.color)
                                    if let regime = diag.regime {
                                        Text(regime.regime.rawValue.uppercased())
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.accent.color)
                                    }
                                    if let toxic = diag.toxicReading {
                                        Text("Toxic \(Int(toxic.score.rounded()))")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(toxic.score >= 65 ? palette.bearish.color : palette.textSecondary.color)
                                    }
                                } else {
                                    Text("Catalog")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.textSecondary.color)
                                }
                            }
                        }

                        Spacer()

                        Button {
                            Task {
                                await orchestrator.switchChartToAsset(symbol: inst.symbol)
                                dismiss()
                            }
                        } label: {
                            Text(isActive ? "On Chart" : "Open")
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

    @ViewBuilder
    private var auditLogContent: some View {
        ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(orchestrator.isDemoAccount ? "Demo Audit Summary" : "Real Audit Summary")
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
                auditRow("Recovery Policy", orchestrator.recoveryPolicy == .singleSniper ? "Mode A • Single Sniper" : "Mode B • 1-Step Recovery")
                auditRow("Risk Guard State", riskStateSummary)
                auditRow("Recorded Passive Fills", "\(activeFillCount)")
                auditRow("Shadow Signals Graded", "\(shadowSignalCount)")
            }
        }

        let evaluatedDiagnostics = orchestrator.diagnosticsBySymbol.values
            .filter { $0.latestCandidate != nil }
            .sorted { $0.updatedAt > $1.updatedAt }

        if evaluatedDiagnostics.isEmpty {
            ArcticGlassCard(cornerRadius: 16, thermalState: thermalState) {
                Text("Auto-verified win/loss shadow outcomes appear here as locked signals reach expiry.")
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
                                    Text(cand.direction == .call ? "CALL ▲" : "PUT ▼")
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
                                        format: "Win %.0f%% (N=%d) • EV %+.2f%% • Payout %d%%",
                                        (cand.rollingBucketWinRate ?? cand.calibratedWinProb) * 100.0,
                                        cand.rollingBucketSampleCount,
                                        cand.expectedValue * 100.0,
                                        Int((cand.payoutDecimal * 100.0).rounded())
                                    )
                                )
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.textSecondary.color)
                            }
                            Spacer()
                            Text(cand.isShadowOnly ? "SHADOW" : "LIVE")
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
            return String(format: "Step-1 Recovery %.2fx (%.1f%% • %@)", mult, frac * 100.0, sym)
        case .cooldownLocked(let anchor):
            return "Cooldown (\(anchor.reason.rawValue))"
        case .dailyStopLocked(let anchor):
            return "Daily Stop (\(anchor.reason.rawValue))"
        case .dailyProfitLocked(let anchor):
            return "Profit Lock (\(anchor.reason.rawValue))"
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
