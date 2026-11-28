import Security
import SwiftUI

/// Friendly KairOS v2.1 Settings hub:
/// - Persists ALL preferences strictly via `MarketDataStore` (`AppMetaKey`, zero `UserDefaults`).
/// - Full-width Mode A / Mode B radio cards, Quick Scan Warmup (10/15/20 candles), Voice Readouts,
///   1-tap Load Back-Market History with live progress & Stop, Risk Guard copy aligned with
///   `SessionRiskGuard`, zero raw `.sqlite` filenames, and `palette.onAccentText.color` on accented CTAs.
@MainActor
public struct SettingsView: View {
    @Bindable public var container: KairosAppContainer
    public let onOpenInspector: () -> Void
    public let onOpenCrashLogs: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var config: ProtocolConfig = .default
    @State private var showResetDemoAlert = false
    @State private var isExportingBackup = false
    @State private var backupShareURLs: [URL] = []
    @State private var showShareSheet = false
    @State private var statusBanner: String?
    @State private var oandaAccountID: String = ""
    @State private var oandaToken: String = ""

    private var crashLogger: CrashAndErrorLogger { CrashAndErrorLogger.shared }
    private var themeManager: KairOSThemeManager { KairOSThemeManager.shared }
    private var palette: KairOSPalette { themeManager.currentPalette }

    public init(
        container: KairosAppContainer,
        onOpenInspector: @escaping () -> Void,
        onOpenCrashLogs: @escaping () -> Void = {}
    ) {
        self.container = container
        self.onOpenInspector = onOpenInspector
        self.onOpenCrashLogs = onOpenCrashLogs
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                SapphireAtmosphereBackground(thermalState: container.thermalMonitor.policy.state)

                ScrollView {
                    VStack(spacing: 14) {
                        if let statusBanner {
                            Text(statusBanner)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.bullish.color)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(palette.flatThermalSurface.color))
                        }

                        // Quick Help Hint
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(palette.accent.color)
                            Text("Tap any (i) icon for a plain-English summary and recommended setting.")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textSecondary.color)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        // MARK: - Core Signal, Staking, Theme, Audio & History Cards
                        v2EngineAndRiskCard
                        v2ThemePickerCard
                        v2AudioAndCuesCard
                        v2BridgeDiagnosticsCard

                        // MARK: - Preserved 6 Core Cards
                        scanningAndStrategyCard
                        alertsHapticsAndPiPCard
                        psychologyAndSandboxCard
                        diagnosticsLinkCard
                        signingAndBackupCard
                        optionalOandaCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
            }
            .navigationTitle("KairOS Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(palette.accent.color)
                        .fontWeight(.bold)
                }
            }
            .task {
                if let loaded = try? await container.protocolConfigStore.loadConfig() {
                    config = loaded
                }
                oandaAccountID = KeychainSecretHelper.read(key: "kairos.oanda.account_id") ?? ""
                oandaToken = KeychainSecretHelper.read(key: "kairos.oanda.token") ?? ""
            }
            .alert("Reset Demo Practice Account?", isPresented: $showResetDemoAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Reset Demo Account", role: .destructive) {
                    Task {
                        try? await container.orchestrator.resetDemoSandbox()
                        statusBanner = "Demo account reset (Real account & chart history untouched)"
                    }
                }
            } message: {
                Text("This clears only your Demo trade history, Demo balance, and Demo lockouts. Your Real trade history, calibration data, and chart history are never touched.")
            }
            .sheet(isPresented: $showShareSheet) {
                ActivityShareSheet(items: backupShareURLs)
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Card A: Staking Mode, Quick Scan Warmup, Min Payout & History Depth

    private var v2EngineAndRiskCard: some View {
        let minPayoutPct = Int((container.orchestrator.minPayoutRatio * 100.0).rounded())

        return ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Signals, Staking & Warmup", icon: "cpu.fill", color: palette.accent.color)

                // Full-width Radio Cards for Mode A vs Mode B (no clipped segmented labels)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Staking Mode")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textSecondary.color)

                    stakingModeRadioCard(
                        policy: .singleSniper,
                        title: "Mode A — Safe Flat Stake",
                        subtitle: "Same base stake every trade. Zero recovery multipliers, -5.0% daily stop."
                    )

                    stakingModeRadioCard(
                        policy: .oneStepRecovery,
                        title: "Mode B — 1-Step Recovery",
                        subtitle: "At most 1 capped recovery trade (≤2.30×) on a high-conviction setup; -6.0% daily stop."
                    )
                }

                Divider().overlay(palette.border.color)

                // Quick Scan Warmup (10 / 15 / 20 candles)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Quick Scan Warmup")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary.color)
                        Spacer()
                        Text("\(container.orchestrator.fastStartMinBars) candles")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.accent.color)
                    }
                    Picker(
                        "Quick Scan Warmup",
                        selection: Binding(
                            get: { container.orchestrator.fastStartMinBars },
                            set: { bars in
                                Task {
                                    await container.orchestrator.setFastStartMinBars(bars)
                                    statusBanner = "Quick Scan starts after \(bars) candles"
                                }
                            }
                        )
                    ) {
                        Text("10 candles").tag(10)
                        Text("15 candles").tag(15)
                        Text("20 candles").tag(20)
                    }
                    .pickerStyle(.segmented)
                    Text("Signals begin quickly at \(container.orchestrator.fastStartMinBars) candles (capped ≤78%) and upgrade automatically as more chart history loads.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textSecondary.color)
                }

                Divider().overlay(palette.border.color)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Minimum Payout Floor")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary.color)
                        Spacer()
                        Text("\(minPayoutPct)%")
                            .font(.system(size: 13, weight: .black, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.bullish.color)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(minPayoutPct) },
                            set: { newVal in
                                let pct = max(70.0, min(95.0, newVal.rounded()))
                                Task { await container.orchestrator.setMinPayoutRatio(pct / 100.0) }
                            }
                        ),
                        in: 70...95,
                        step: 1
                    )
                    .tint(palette.bullish.color)
                    Text("Default 80%. Pairs paying below this floor are skipped automatically.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textSecondary.color)
                }

                Divider().overlay(palette.border.color)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Back-Market History Depth")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary.color)
                        Spacer()
                        Text("\(container.orchestrator.historyTargetBars) candles")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.accent.color)
                    }
                    Picker(
                        "History Target",
                        selection: Binding(
                            get: { max(200, min(500, container.orchestrator.historyTargetBars)) },
                            set: { bars in
                                Task { await container.orchestrator.setHistoryTargetBars(bars) }
                            }
                        )
                    ) {
                        Text("200").tag(200)
                        Text("300").tag(300)
                        Text("400").tag(400)
                        Text("500").tag(500)
                    }
                    .pickerStyle(.segmented)
                }
            }
        }
    }

    private func stakingModeRadioCard(
        policy: RecoveryPolicy,
        title: String,
        subtitle: String
    ) -> some View {
        let isSelected = (container.orchestrator.recoveryPolicy == policy)
        return Button {
            Task {
                await container.orchestrator.setRecoveryPolicy(policy)
                statusBanner = "Staking set to \(title)"
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(isSelected ? palette.bullish.color : palette.textSecondary.color)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary.color)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(palette.flatThermalSurface.color))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isSelected ? palette.bullish.color : palette.border.color, lineWidth: isSelected ? 1.5 : 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Card B: 4 WCAG 2.1 AA Themes

    private var v2ThemePickerCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Appearance & Contrast Theme", icon: "paintpalette.fill", color: palette.accent.color)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(KairOSThemeID.allCases) { themeID in
                        let pal = themeID.palette
                        let isSelected = (themeManager.selectedThemeID == themeID)
                        Button {
                            themeManager.selectTheme(themeID, persistTo: container.marketDataStore)
                            statusBanner = "Theme switched to \(themeID.displayName)"
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 4) {
                                    Circle().fill(pal.canvasTop.color).frame(width: 12, height: 12)
                                        .overlay(Circle().stroke(pal.border.color, lineWidth: 0.7))
                                    Circle().fill(pal.accent.color).frame(width: 12, height: 12)
                                    Circle().fill(pal.bullish.color).frame(width: 12, height: 12)
                                    Circle().fill(pal.bearish.color).frame(width: 12, height: 12)
                                    Spacer()
                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 13))
                                            .foregroundStyle(pal.bullish.color)
                                    }
                                }
                                Text(themeID.displayName)
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .foregroundStyle(pal.textPrimary.color)
                                    .lineLimit(1)
                                Text(pal.usesBlur ? "Glass + Dark Scrim" : "Pure OLED • Zero Blur")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(pal.textSecondary.color)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(pal.flatThermalSurface.color))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(isSelected ? pal.accent.color : pal.border.color, lineWidth: isSelected ? 1.6 : 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Card C: Audio Cues, Voice Readouts & Haptics

    private var v2AudioAndCuesCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Sound Alerts, Voice & Haptics", icon: "waveform.circle.fill", color: palette.bullish.color)

                Toggle("Signal Sound Alerts", isOn: Binding(
                    get: { container.feedbackEngine.audioEnabled },
                    set: { enabled in
                        container.feedbackEngine.audioEnabled = enabled
                        Task { try? await container.marketDataStore.setMeta(.audioEnabled, value: enabled ? "1" : "0") }
                    }
                ))
                .font(.system(size: 13, weight: .semibold))
                .tint(palette.bullish.color)

                Toggle("Tactile Haptics", isOn: Binding(
                    get: { container.feedbackEngine.hapticsEnabled },
                    set: { enabled in
                        container.feedbackEngine.hapticsEnabled = enabled
                        Task { try? await container.marketDataStore.setMeta(.hapticsEnabled, value: enabled ? "1" : "0") }
                    }
                ))
                .font(.system(size: 13, weight: .semibold))
                .tint(palette.bullish.color)

                Toggle("Voice Readouts", isOn: Binding(
                    get: { container.orchestrator.voiceReadoutsEnabled },
                    set: { enabled in
                        Task { await container.orchestrator.setVoiceReadoutsEnabled(enabled) }
                    }
                ))
                .font(.system(size: 13, weight: .semibold))
                .tint(palette.bullish.color)

                Text("Preview Sound Cues")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary.color)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                    ForEach(AudioCue.allCases) { cue in
                        let col: Color = {
                            switch cue {
                            case .scannerLoop: return palette.accent.color
                            case .buyLock: return palette.bullish.color
                            case .sellLock: return palette.bearish.color
                            case .noSignal: return palette.neutral.color
                            case .safeMarginReached: return palette.warning.color
                            }
                        }()
                        hapticTestPill(cue.displayName, color: col) {
                            container.feedbackEngine.previewAudioCue(cue)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Card D: Instant History Loader & Connection Status

    private var v2BridgeDiagnosticsCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Chart History & Connection", icon: "antenna.radiowaves.left.and.right", color: palette.accent.color)

                diagRow("Quotex Feed", container.bridgeController.isConnected ? "Connected (\(container.bridgeController.totalFramesCaptured) frames)" : "Standby")
                diagRow("Active Chart Candles", "\(container.orchestrator.activeBarCount) / \(container.orchestrator.historyTargetBars)")
                if !container.orchestrator.historyProgressText.isEmpty {
                    diagRow("History Status", container.orchestrator.historyProgressText)
                }
                diagRow("Ping RTT", container.orchestrator.wsRttMs.map { String(format: "%.0f ms", $0) } ?? "—")
                diagRow("Tick Latency", container.orchestrator.tickLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—")
                diagRow("Clock Offset", container.orchestrator.serverClockOffsetMs.map { String(format: "%+.0f ms", $0) } ?? "—")

                HStack(spacing: 8) {
                    Button {
                        container.orchestrator.triggerManualHistoryLoad()
                        statusBanner = "Loading back-market history (\(container.orchestrator.historyTargetBars) candles)..."
                    } label: {
                        HStack(spacing: 6) {
                            if container.orchestrator.isLoadingHistory {
                                ProgressView()
                                    .scaleEffect(0.75)
                                    .tint(palette.onAccentText.color)
                            } else {
                                Image(systemName: "clock.arrow.circlepath")
                            }
                            Text(container.orchestrator.isLoadingHistory ? "Loading History..." : "Load Back-Market History")
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(palette.onAccentText.color)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity)
                        .background(Capsule().fill(palette.bullishAccentGradient))
                    }
                    .disabled(container.orchestrator.isLoadingHistory)
                    .buttonStyle(.plain)

                    if container.orchestrator.isLoadingHistory {
                        Button("Stop") {
                            container.orchestrator.stopHistoryLoad()
                            statusBanner = "History load stopped"
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(palette.onAccentText.color)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(palette.warning.color))
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func diagRow(_ key: String, _ value: String) -> some View {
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

    // MARK: - 1. Signals, Scanning & Strategy Controls

    private var scanningAndStrategyCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    sectionTitle("Scanning Behavior", icon: "dot.radiowaves.left.and.right", color: palette.accent.color)
                    Spacer()
                    InfoTipButton(topic: .scanMode)
                }

                Toggle("Auto-Scan on Candle Close", isOn: Binding(
                    get: { container.orchestrator.autoScanEnabled },
                    set: { enabled in
                        Task { await container.orchestrator.setAutoScanEnabled(enabled) }
                    }
                ))
                .font(.system(size: 13, weight: .semibold))
                .tint(palette.bullish.color)

                Divider().overlay(palette.border.color)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Scan Scope")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textSecondary.color)
                    Picker(
                        "Scan Mode",
                        selection: Binding(
                            get: { container.orchestrator.scanMode },
                            set: { mode in Task { await container.orchestrator.setScanMode(mode) } }
                        )
                    ) {
                        Text("Active Chart").tag(ScanMode.focus)
                        Text("Watchlist (Max 5)").tag(ScanMode.watchlist)
                    }
                    .pickerStyle(.segmented)
                }

                Divider().overlay(palette.border.color)

                Toggle(
                    isOn: Binding(
                        get: { config.enableExperimentalCurrentCandle },
                        set: { val in
                            config.enableExperimentalCurrentCandle = val
                            persistConfig()
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("Mid-Candle Signals (5m/30m/1h)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary.color)
                            InfoTipButton(topic: .currentCandleMode, iconSize: 14)
                        }
                        Text("1m excluded. Can shift before the candle finishes.")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary.color)
                    }
                }
                .tint(palette.warning.color)

                Toggle(
                    isOn: Binding(
                        get: { config.enableExperimentalMarketDataSubscriptions },
                        set: { val in
                            config.enableExperimentalMarketDataSubscriptions = val
                            persistConfig()
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("OTC Watchlist Subscriptions")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary.color)
                            InfoTipButton(topic: .otcSubscriptions, iconSize: 14)
                        }
                        Text("Experimental extra OTC stream for pinned pairs (recommended OFF).")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary.color)
                    }
                }
                .tint(palette.warning.color)

                Toggle(
                    isOn: Binding(
                        get: { config.enableExperimentalBackgroundRelay },
                        set: { val in
                            config.enableExperimentalBackgroundRelay = val
                            persistConfig()
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("Background Socket Relay")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary.color)
                            InfoTipButton(topic: .backgroundRelay, iconSize: 14)
                        }
                        Text("Optional 30m/1h background PiP feed; stops automatically when you return.")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary.color)
                    }
                }
                .tint(palette.warning.color)
            }
        }
    }

    // MARK: - 2. Floating PiP HUD

    private var alertsHapticsAndPiPCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle("Floating Picture-in-Picture HUD", icon: "pip.enter", color: palette.bullish.color)
                    Spacer()
                    InfoTipButton(topic: .pipHud)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Floating Mini Window (16:9)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.textPrimary.color)
                        Text("\(container.pipCoordinator.statusMessage) • \(container.thermalMonitor.policy.label)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.textSecondary.color)
                    }
                    Spacer()
                    Button(container.pipCoordinator.isPiPActive ? "Stop PiP" : "Start PiP") {
                        if container.pipCoordinator.isPiPActive {
                            container.pipCoordinator.stopPiPWithoutDestroyingLayer()
                        } else {
                            container.pipCoordinator.startPiPIfReady()
                        }
                    }
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(palette.bullishAccentGradient))
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 3. Anti-Tilt Safety Guard & Demo Sandbox

    private var psychologyAndSandboxCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle("Anti-Tilt Safety Rules", icon: "shield.lefthalf.filled", color: palette.accent.color)
                    Spacer()
                    InfoTipButton(topic: .antiTiltRisk)
                }

                Text("• Daily Loss Stop: -5.0% (Mode A) / -6.0% (Mode B)\n• Step-1 Recovery Cap: ≤ 2.30× base stake (Mode B only)\n• Cooldown Pauses: 10m (2 losses) • 15m (recovery fail) • 45m (3 losses or oversizing)\n• Daily Profit Lock: +6.0% gain\n• Profit Giveback Guard: locks if peak gain ≥ +4.0% drops by 40%")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary.color)

                Button {
                    showResetDemoAlert = true
                } label: {
                    Label("Reset Demo Practice Account", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(palette.bearish.color)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.bearish.color.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 4. Diagnostics, Protocol Inspector & Macro News

    private var diagnosticsLinkCard: some View {
        ArcticGlassCard(
            cornerRadius: 18,
            thermalState: container.thermalMonitor.policy.state,
            accentBorder: crashLogger.previousCrashReport != nil ? palette.bearish.color : palette.accent.color
        ) {
            VStack(spacing: 11) {
                Button {
                    onOpenCrashLogs()
                } label: {
                    HStack {
                        Label("Crash & Error Logs (\(crashLogger.entries.count) events)", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(crashLogger.previousCrashReport != nil ? palette.bearish.color : palette.textPrimary.color)
                        Spacer()
                        if crashLogger.previousCrashReport != nil {
                            Text("CRASH")
                                .font(.system(size: 9, weight: .heavy, design: .rounded))
                                .foregroundStyle(palette.onAccentText.color)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.bearish.color))
                        }
                        Image(systemName: "chevron.right")
                            .foregroundStyle(palette.textSecondary.color)
                    }
                }
                .buttonStyle(.plain)

                Divider().overlay(palette.border.color)

                Button {
                    onOpenInspector()
                } label: {
                    HStack {
                        Label("Protocol Inspector & Quotex Mirrors", systemImage: "waveform.and.magnifyingglass")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(palette.textPrimary.color)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(palette.textSecondary.color)
                    }
                }
                .buttonStyle(.plain)

                Divider().overlay(palette.border.color)

                Button {
                    Task {
                        await container.orchestrator.refreshMacroNewsNow()
                        statusBanner = "High-impact economic news calendar refreshed"
                    }
                } label: {
                    HStack {
                        Label("Refresh Economic News Calendar", systemImage: "newspaper.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.accent.color)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 5. 7-Day Signing Reminder & Safe Backup

    private var signingAndBackupCard: some View {
        let snap = container.signingReminderScheduler.snapshot
        let barColor: Color = snap.isExpired
            ? palette.bearish.color
            : (snap.isUrgent ? palette.warning.color : palette.bullish.color)

        return ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle("7-Day Signing & Backups", icon: "externaldrive.badge.checkmark", color: palette.bullish.color)
                    Spacer()
                    InfoTipButton(topic: .signingBackup)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            snap.isExpired
                                ? "7-Day Signing Expired"
                                : "\(snap.daysRemaining)d \(snap.hoursRemaining)h left in SideStore window"
                        )
                        .font(.system(size: 12, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(barColor)
                        Text(
                            container.signingReminderScheduler.isUsingInAppReminderFallback
                                ? (container.signingReminderScheduler.inAppReminderStatusMessage ?? "In-app signing reminders active inside LiveContainer.")
                                : "Reminders scheduled on Day 5 & Day 6."
                        )
                        .font(.system(size: 10))
                        .foregroundStyle(palette.textSecondary.color)
                    }
                    Spacer()
                    Button("Refreshed") {
                        Task {
                            await container.signingReminderScheduler.markRefreshedToday()
                            statusBanner = "7-day signing timer reset"
                        }
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(palette.onAccentText.color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(palette.bullishAccentGradient))
                    .buttonStyle(.plain)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.flatThermalSurface.color)
                        Capsule().fill(barColor).frame(width: max(4, proxy.size.width * snap.progressFraction))
                    }
                }
                .frame(height: 7)

                Button {
                    Task { await exportBackupNow() }
                } label: {
                    HStack {
                        if isExportingBackup {
                            ProgressView().tint(palette.onAccentText.color)
                        } else {
                            Image(systemName: "square.and.arrow.up.on.square.fill")
                        }
                        Text("Export Full App Backup")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .foregroundStyle(palette.onAccentText.color)
                    .background(RoundedRectangle(cornerRadius: 12).fill(palette.bullishAccentGradient))
                }
                .disabled(isExportingBackup)
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 6. Optional OANDA v20 Practice Spread Audit (Keychain)

    private var optionalOandaCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Optional OANDA Live Spread Audit", icon: "key.fill", color: palette.accent.color)
                TextField("OANDA Account ID (optional)", text: $oandaAccountID)
                    .font(.system(size: 12, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.flatThermalSurface.color))
                SecureField("OANDA v20 Practice Token (optional)", text: $oandaToken)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(palette.flatThermalSurface.color))
                Button("Save to Keychain") {
                    KeychainSecretHelper.save(key: "kairos.oanda.account_id", value: oandaAccountID)
                    KeychainSecretHelper.save(key: "kairos.oanda.token", value: oandaToken)
                    statusBanner = "Saved OANDA credentials securely to Keychain"
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(palette.accent.color)
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: String, icon: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(palette.textPrimary.color)
        }
    }

    private func hapticTestPill(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(Capsule().fill(color.opacity(0.15)))
            .overlay(Capsule().stroke(color.opacity(0.55), lineWidth: 0.9))
            .buttonStyle(.plain)
    }

    private func persistConfig() {
        let updated = config
        Task {
            try? await container.protocolConfigStore.saveConfig(updated)
            container.applyUpdatedProtocolConfig(updated)
            await container.orchestrator.reloadConfig(updated)
            statusBanner = "Settings saved"
        }
    }

    private func exportBackupNow() async {
        isExportingBackup = true
        defer { isExportingBackup = false }
        do {
            let result = try await container.backupExportService.exportFullBackupNow()
            backupShareURLs = [result.backupDirectoryURL]
            statusBanner = "Backup exported cleanly"
            showShareSheet = true
        } catch {
            statusBanner = "Backup failed: \(error.localizedDescription)"
            CrashAndErrorLogger.shared.log(.error, category: "Backup", "Export failed: \(error.localizedDescription)")
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private enum KeychainSecretHelper {
    static func save(key: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kairos.app.secrets",
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var insert = query
        insert[kSecValueData as String] = data
        SecItemAdd(insert as CFDictionary, nil)
    }

    static func read(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kairos.app.secrets",
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
