import SwiftUI

/// Full user-friendly Live/OTC Signal Scanner & Selected-Pair Manager:
/// - Searchable Live/OTC instrument picker populated from passive `instruments/list`.
/// - Focus Mode (1 active chart pair, zero outbound) vs. Pinned Watchlist (up to 5 pairs).
/// - Per-pair cards with live payout %, tick source badge, Toxic Radar / Quality ring,
///   native SwiftUI `Canvas` sparkline (thermal-aware), multi-select Enabled Timeframes
///   (`1m`, `5m`, `30m`, `1h`), per-timeframe `NEXT / CUR` selectors (`CUR` blocked on `1m`
///   with inline `"Blocked: 30s lockout"` hint), on-demand Chart modal, and full Diagnostics.
public struct ScannerDashboardView: View {
    public enum MarketFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case live = "Live"
        case otc = "OTC"
        public var id: String { rawValue }
    }

    @Bindable public var orchestrator: SignalOrchestrator
    public let marketDataStore: MarketDataStore
    public let thermalMonitor: ThermalBudgetMonitor
    public let intrabarMasterEnabled: Bool

    @State private var searchText = ""
    @State private var marketFilter: MarketFilter = .all
    @State private var chartTarget: InstrumentInfo?
    @State private var diagnosticSymbol: String?

    public init(
        orchestrator: SignalOrchestrator,
        marketDataStore: MarketDataStore,
        thermalMonitor: ThermalBudgetMonitor,
        intrabarMasterEnabled: Bool
    ) {
        self.orchestrator = orchestrator
        self.marketDataStore = marketDataStore
        self.thermalMonitor = thermalMonitor
        self.intrabarMasterEnabled = intrabarMasterEnabled
    }

    private var filteredInstruments: [InstrumentInfo] {
        orchestrator.instrumentsBySymbol.values
            .filter { inst in
                switch marketFilter {
                case .all: break
                case .live: if inst.marketKind != .live { return false }
                case .otc: if inst.marketKind != .otc { return false }
                }
                if !searchText.isEmpty {
                    let q = searchText.lowercased()
                    return inst.displayName.lowercased().contains(q)
                        || inst.symbol.lowercased().contains(q)
                }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.isOpen != rhs.isOpen { return lhs.isOpen && !rhs.isOpen }
                if lhs.turboPayoutPct != rhs.turboPayoutPct { return lhs.turboPayoutPct > rhs.turboPayoutPct }
                return lhs.displayName < rhs.displayName
            }
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                scanModeAndFilterBar
                activeScanningSection
                allInstrumentsSection
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
        .sheet(item: $chartTarget) { inst in
            ChartModalView(
                symbol: inst.symbol,
                displayName: inst.displayName,
                marketKind: inst.marketKind,
                marketDataStore: marketDataStore,
                thermalState: thermalMonitor.policy.state
            )
        }
        .sheet(isPresented: Binding(
            get: { diagnosticSymbol != nil },
            set: { if !$0 { diagnosticSymbol = nil } }
        )) {
            let sym = diagnosticSymbol ?? orchestrator.activeChartSymbol
            let diag = orchestrator.diagnosticsBySymbol[sym]
            SignalDiagnosticCardSheet(
                diagnostics: diag,
                lockedSignal: orchestrator.lockedSignal,
                signal: diag?.latestCandidate,
                armingState: orchestrator.armingState,
                riskState: orchestrator.riskState,
                clockSyncStatus: orchestrator.clockSyncStatus,
                expiryValidation: orchestrator.activeExpiryValidation,
                thermalState: thermalMonitor.policy.state
            )
        }
    }

    // MARK: - Top Controls: Search, Live/OTC Filter & Focus/Watchlist Mode

    private var scannerCalloutState: (badge: String, headline: String, subtitle: String, color: Color, isFilled: Bool) {
        if let sig = orchestrator.lockedSignal, sig.symbol == orchestrator.activeChartSymbol {
            let isCall = sig.direction == .call
            return (
                isCall ? "CALL ▲" : "PUT ▼",
                "\(sig.displayName) • \(sig.confluencePct)% \(sig.tier.displayLabel)",
                sig.isDemoWarmupUncalibrated
                    ? "DEMO WARMUP (N=\(sig.sampleCount)/30) • \(sig.safeMargin.badgeLabel)"
                    : String(format: "EV %+.1f%% • %@ • %@", sig.expectedValue * 100.0, sig.expiryHorizon.displayLabel, sig.safeMargin.badgeLabel),
                isCall ? ArcticGlassTheme.mintCall : ArcticGlassTheme.crimsonPut,
                true
            )
        }
        switch orchestrator.armingState {
        case .blocked(let reason):
            return ("BLOCKED", "Signal Blocked", reason.displayLabel, ArcticGlassTheme.crimsonPut, false)
        case .noSignalFound(let reason):
            return ("WAIT", "NO SIGNAL FOUND", reason.displayLabel, ArcticGlassTheme.chipCyan, false)
        case .manualScrollRequired(let loaded, let target):
            return ("SCROLL", "Load Chart History (\(loaded)/\(target))", "Drag chart left on Deck to load deeper bars", ArcticGlassTheme.arcticAmber, false)
        case .loadingHistory(let loaded, let target):
            return ("LOAD", "Loading History (\(loaded)/\(target))", "Hydrating closed candles for 5-family confluence", ArcticGlassTheme.chipCyan, false)
        case .disciplineTelemetryOnly(let reason):
            return ("SHADOW", "Discipline Mode", reason, ArcticGlassTheme.chipCyan, false)
        default:
            return (
                "SCAN",
                orchestrator.activeChartSymbol.isEmpty ? "Open Quotex Chart" : "Scanning \(orchestrator.activeChartSymbol)",
                "Evaluating 5-family orthogonal confluence on closed bars",
                ArcticGlassTheme.chipCyan,
                false
            )
        }
    }

    private var scanModeAndFilterBar: some View {
        let callout = scannerCalloutState

        return ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state) {
            VStack(spacing: 10) {
                // Live Signal Callout Strip right inside Scanner
                HStack(spacing: 8) {
                    Text(callout.badge)
                        .font(.system(size: 11, weight: .black, design: .rounded))
                        .foregroundStyle(callout.isFilled ? ArcticGlassTheme.onAccentText : callout.color)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(callout.isFilled ? callout.color : callout.color.opacity(0.18))
                        )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(callout.headline)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text(callout.subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    InfoTipButton(topic: .signalBanner)
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.18))

                HStack(spacing: 8) {
                    Picker(
                        "Scan Mode",
                        selection: Binding(
                            get: { orchestrator.scanMode },
                            set: { newMode in Task { await orchestrator.setScanMode(newMode) } }
                        )
                    ) {
                        Text("Focus (1 Pair)").tag(ScanMode.focus)
                        Text("Watchlist (Max 5)").tag(ScanMode.watchlist)
                    }
                    .pickerStyle(.segmented)

                    InfoTipButton(topic: .scanMode)
                }

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                        TextField("Search pairs (EUR/USD, OTC, XAU)...", text: $searchText)
                            .font(.system(size: 13))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(ArcticGlassTheme.canvasTop.opacity(0.7)))

                    HStack(spacing: 4) {
                        ForEach(MarketFilter.allCases) { f in
                            let selected = marketFilter == f
                            Button {
                                marketFilter = f
                            } label: {
                                Text(f.rawValue)
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundStyle(selected ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 7)
                                    .background(
                                        Capsule().fill(selected ? ArcticGlassTheme.chipCyan : ArcticGlassTheme.canvasTop.opacity(0.6))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack {
                    let cap = thermalMonitor.policy.maxActivePairsCap
                    Text(
                        orchestrator.scanMode == .focus
                            ? "Focus Mode: Passive • Scans active Quotex chart"
                            : "Watchlist: \(orchestrator.selectedPairs.count)/5 pinned • Cap: \(cap)"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Spacer()
                    Text(thermalMonitor.policy.label)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.mintCall)
                }
            }
        }
    }

    // MARK: - Active Focus / Pinned Watchlist Cards

    private var activeScanningSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(orchestrator.scanMode == .focus ? "Active Chart Pair" : "Pinned Watchlist (\(orchestrator.selectedPairs.count)/5)")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                InfoTipButton(topic: .currentCandleMode, iconSize: 14)
                Spacer()
                if orchestrator.scanMode == .watchlist && orchestrator.selectedPairs.count > 1 {
                    Text("Use arrows to reorder")
                        .font(.system(size: 10))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            }

            if orchestrator.scanMode == .focus {
                if let diag = orchestrator.diagnosticsBySymbol[orchestrator.activeChartSymbol] {
                    let config = orchestrator.selectedPairs.first(where: { $0.symbol == diag.symbol })
                        ?? SelectedPairConfig(
                            symbol: diag.symbol,
                            displayName: diag.displayName,
                            marketKind: diag.marketKind
                        )
                    selectedPairCard(config: config, diagnostics: diag, index: nil)
                } else {
                    ArcticGlassCard(cornerRadius: 16, thermalState: thermalMonitor.policy.state) {
                        HStack(spacing: 10) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.system(size: 22))
                                .foregroundStyle(ArcticGlassTheme.arcticCyan)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Listening passively to Quotex chart")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                Text("Open any pair on the Deck tab and Kairos automatically locks on, builds candles, and scores live regimes.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                        }
                    }
                }
            } else {
                if orchestrator.selectedPairs.isEmpty {
                    ArcticGlassCard(cornerRadius: 16, thermalState: thermalMonitor.policy.state) {
                        Text("Tap \"Scan\" on up to 5 instruments below to pin them to your Watchlist.")
                            .font(.system(size: 12))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                } else {
                    ForEach(Array(orchestrator.selectedPairs.enumerated()), id: \.element.id) { idx, pair in
                        selectedPairCard(
                            config: pair,
                            diagnostics: orchestrator.diagnosticsBySymbol[pair.symbol],
                            index: idx
                        )
                    }
                }
            }
        }
    }

    private func selectedPairCard(
        config: SelectedPairConfig,
        diagnostics: PairLiveDiagnostics?,
        index: Int?
    ) -> some View {
        let inst = orchestrator.instrumentsBySymbol[config.symbol]
        let payoutTurbo = Int((diagnostics?.turboPayoutPct ?? inst?.turboPayoutPct ?? 0).rounded())
        let payoutStd = Int((diagnostics?.standardPayoutPct ?? inst?.standardPayoutPct ?? 0).rounded())
        let ringScore = diagnostics?.latestCandidate?.setupQualityScore
            ?? diagnostics?.toxicReading?.score
            ?? 0
        let ringMode: ScoreRingGaugeView.Mode = (diagnostics?.latestCandidate == nil && diagnostics?.toxicReading != nil)
            ? .toxicRadar : .setupQuality

        return ArcticGlassCard(cornerRadius: 18, thermalState: thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ScoreRingGaugeView(score: ringScore, mode: ringMode, diameter: 42, lineWidth: 4.0)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(config.displayName)
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            Text(config.marketKind.displayLabel)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(config.marketKind == .otc ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(ArcticGlassTheme.canvasTop.opacity(0.75)))
                        }

                        HStack(spacing: 8) {
                            Text("Payout \(payoutTurbo)% / \(payoutStd)%")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.mintCall)

                            let srcLabel = diagnostics?.tickSource == .derivReference ? "reference-priced" : (diagnostics?.tickSource.rawValue ?? "sniffer")
                            Text(srcLabel)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(diagnostics?.tickSource == .derivReference ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.arcticCyan)
                        }
                    }

                    Spacer()

                    if thermalMonitor.policy.allowSparklines, let closes = diagnostics?.recentCloses, closes.count >= 2 {
                        SparklineCanvasView(values: closes)
                            .frame(width: 66, height: 28)
                    }
                }

                // Multi-select Enabled Timeframes chips (1m, 5m, 30m, 1h)
                HStack(spacing: 6) {
                    Text("TF:")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    ForEach(Timeframe.allCases, id: \.self) { tf in
                        let isOn = config.enabledTimeframes.contains(tf)
                        Button {
                            var updated = config.enabledTimeframes
                            if isOn {
                                if updated.count > 1 { updated.remove(tf) }
                            } else {
                                updated.insert(tf)
                            }
                            Task { await orchestrator.updatePairTimeframes(symbol: config.symbol, timeframes: updated) }
                        } label: {
                            Text(tf.displayLabel)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(isOn ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(isOn ? ArcticGlassTheme.chipCyan : ArcticGlassTheme.canvasTop.opacity(0.65))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Per-timeframe EntryMode controls (NEXT vs CUR; CUR hard-blocked on 1m)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(config.enabledTimeframes.sorted(), id: \.self) { tf in
                        let activeMode = config.entryMode(for: tf, intrabarMasterEnabled: intrabarMasterEnabled)
                        HStack(spacing: 8) {
                            Text("\(tf.displayLabel) Entry")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                                .frame(width: 64, alignment: .leading)

                            if tf == .m1 {
                                Text("NEXT")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ArcticGlassTheme.mintCall)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(ArcticGlassTheme.mintCall.opacity(0.16)))
                                Text("CUR blocked: 30s lockout")
                                    .font(.system(size: 10))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary.opacity(0.75))
                            } else {
                                ForEach(EntryMode.allCases, id: \.self) { mode in
                                    let disabled = (mode == .currentCandle && !intrabarMasterEnabled)
                                    let isSelected = activeMode == mode
                                    Button {
                                        guard !disabled else { return }
                                        Task { await orchestrator.updatePairEntryMode(symbol: config.symbol, timeframe: tf, mode: mode) }
                                    } label: {
                                        Text(mode.shortLabel)
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(
                                                disabled
                                                    ? ArcticGlassTheme.textSecondary.opacity(0.4)
                                                    : (isSelected ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textPrimary)
                                            )
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(
                                                Capsule().fill(
                                                    isSelected
                                                        ? (mode == .currentCandle ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)
                                                        : ArcticGlassTheme.canvasTop.opacity(0.6)
                                                )
                                            )
                                    }
                                    .disabled(disabled)
                                    .buttonStyle(.plain)
                                }
                                if !intrabarMasterEnabled {
                                    Text("(Enable CUR in Settings)")
                                        .font(.system(size: 9))
                                        .foregroundStyle(ArcticGlassTheme.textSecondary.opacity(0.7))
                                }
                            }
                            Spacer()
                        }
                    }
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                // Action footer: Chart Modal, Diagnostics, Reorder, Remove
                HStack(spacing: 10) {
                    Button {
                        chartTarget = inst ?? InstrumentInfo(
                            numericID: 0,
                            symbol: config.symbol,
                            displayName: config.displayName,
                            marketKind: config.marketKind,
                            isOpen: true,
                            standardPayoutPct: Double(payoutStd),
                            turboPayoutPct: Double(payoutTurbo),
                            updatedAt: Date().timeIntervalSince1970
                        )
                    } label: {
                        Label("Chart", systemImage: "chart.xyaxis.line")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                    }
                    .buttonStyle(.plain)

                    Button {
                        diagnosticSymbol = config.symbol
                    } label: {
                        Label("Math & Regime", systemImage: "waveform.path.ecg")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if let index {
                        if index > 0 {
                            Button {
                                Task { await orchestrator.reorderSelectedPairs(fromOffsets: IndexSet(integer: index), toOffset: index - 1) }
                            } label: {
                                Image(systemName: "arrow.up.circle")
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        if index < orchestrator.selectedPairs.count - 1 {
                            Button {
                                Task { await orchestrator.reorderSelectedPairs(fromOffsets: IndexSet(integer: index), toOffset: index + 2) }
                            } label: {
                                Image(systemName: "arrow.down.circle")
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        if let inst {
                            Button {
                                Task { await orchestrator.toggleScanPair(instrument: inst) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(ArcticGlassTheme.crimsonPut)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Searchable All Instruments Picker (from Passive instruments/list)

    private var allInstrumentsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("All Quotex Instruments (\(filteredInstruments.count))")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                Spacer()
                Text("Live & OTC")
                    .font(.system(size: 11))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }

            if filteredInstruments.isEmpty {
                ArcticGlassCard(cornerRadius: 16, thermalState: thermalMonitor.policy.state) {
                    Text("Open Quotex on the Deck tab to automatically populate the full Live & OTC instrument list.")
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(filteredInstruments.prefix(60)) { inst in
                        let isSelected = orchestrator.selectedPairs.contains(where: { $0.symbol == inst.symbol })
                        ArcticGlassCard(cornerRadius: 14, thermalState: thermalMonitor.policy.state) {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(inst.displayName)
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                                        Text(inst.marketKind.displayLabel)
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .foregroundStyle(inst.marketKind == .otc ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)
                                    }
                                    Text("Turbo \(Int(inst.turboPayoutPct))% • Std \(Int(inst.standardPayoutPct))% • \(inst.isOpen ? "Open" : "Closed")")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                                }
                                Spacer()
                                Button {
                                    Task { await orchestrator.toggleScanPair(instrument: inst) }
                                } label: {
                                    Text(isSelected ? "Scanning" : "Scan this pair")
                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                        .foregroundStyle(isSelected ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.arcticCyan)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            Capsule().fill(
                                                isSelected ? ArcticGlassTheme.mintCall : ArcticGlassTheme.canvasTop.opacity(0.75)
                                            )
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Battery-friendly native SwiftUI `Canvas` sparkline (zero WebView overhead).
@MainActor
private struct SparklineCanvasView: View {
    let values: [Double]

    var body: some View {
        let risingColor = ArcticGlassTheme.mintCall
        let fallingColor = ArcticGlassTheme.crimsonPut

        Canvas { context, size in
            guard values.count >= 2,
                  let minV = values.min(),
                  let maxV = values.max()
            else { return }
            let span = max(maxV - minV, 1e-12)
            var path = Path()
            for (idx, val) in values.enumerated() {
                let x = size.width * CGFloat(idx) / CGFloat(values.count - 1)
                let y = size.height * (1.0 - CGFloat((val - minV) / span))
                if idx == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            let rising = (values.last ?? 0) >= (values.first ?? 0)
            context.stroke(
                path,
                with: .color(rising ? risingColor : fallingColor),
                lineWidth: 1.8
            )
        }
    }
}
