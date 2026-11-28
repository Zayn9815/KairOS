import Security
import SwiftUI

/// Redesigned KairOS v2 Settings hub:
/// - Prepends v2 controls (Recovery Policy Mode A/B, Min Payout 70–95%, History Target 200–500,
///   4 WCAG Themes, Audio/Haptics toggles + 5 synthesized cue tests, Bridge Diagnostics) persisted
///   strictly via `MarketDataStore` (`AppMetaKey`, zero `UserDefaults`).
/// - Preserves all 6 core cards (Scanning/Strategy, Alerts/Haptics/PiP, Anti-Tilt/Sandbox,
///   Crash/Protocol Diagnostics, 7-Day Signing/Backup, Optional OANDA Keychain).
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
                                .foregroundStyle(ArcticGlassTheme.mintCall)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(ArcticGlassTheme.flatThermalSurface))
                        }

                        // Quick Help Hint
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(ArcticGlassTheme.arcticCyan)
                            Text("Tap any (i) icon for a plain-English summary and recommended setting.")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        // MARK: - Prepended KairOS v2 Controls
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
            .navigationTitle("Kairos Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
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
            .alert("Reset Demo Sandbox?", isPresented: $showResetDemoAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Reset Demo Ledger", role: .destructive) {
                    Task {
                        try? await container.orchestrator.resetDemoSandbox()
                        statusBanner = "Demo ledger reset (Real & Shadow pools untouched)"
                    }
                }
            } message: {
                Text("This wipes ONLY ledger_demo.sqlite (Demo fills, Demo equity, and Demo RiskGuard lockouts). Your Real ledger, Shadow calibration history, and market candles are never touched.")
            }
            .sheet(isPresented: $showShareSheet) {
                ActivityShareSheet(items: backupShareURLs)
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - v2 Card A: Recovery Policy, Min Payout Floor & History Target

    private var v2EngineAndRiskCard: some View {
        let minPayoutPct = Int((container.orchestrator.minPayoutRatio * 100.0).rounded())

        return ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("KairOS v2 Engine & Recovery", icon: "cpu.fill", color: ArcticGlassTheme.arcticCyan)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Recovery Policy")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Picker(
                        "Recovery Policy",
                        selection: Binding(
                            get: { container.orchestrator.recoveryPolicy },
                            set: { policy in
                                Task {
                                    await container.orchestrator.setRecoveryPolicy(policy)
                                    statusBanner = "Policy set to \(policy == .singleSniper ? "Mode A (Single Sniper)" : "Mode B (1-Step Recovery)")"
                                }
                            }
                        )
                    ) {
                        Text("Mode A • Single Sniper").tag(RecoveryPolicy.singleSniper)
                        Text("Mode B • 1-Step Recovery").tag(RecoveryPolicy.oneStepRecovery)
                    }
                    .pickerStyle(.segmented)
                    Text(
                        container.orchestrator.recoveryPolicy == .singleSniper
                            ? "Flat fractional staking; zero recovery multipliers."
                            : "At most 1 gated Step-1 recovery (>=4F confluence + positive cycle EV); Step-2 hard tilt lockout."
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Minimum Payout Floor")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Spacer()
                        Text("\(minPayoutPct)%")
                            .font(.system(size: 13, weight: .black, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.mintCall)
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
                    .tint(ArcticGlassTheme.mintCall)
                    Text("Default 80%. Pairs below floor are vetoed; HUD pill turns amber (< floor) or crimson (< floor - 10%).")
                        .font(.system(size: 10.5))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Chart History Target Bars")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Spacer()
                        Text("\(container.orchestrator.historyTargetBars) bars")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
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

    // MARK: - v2 Card B: 4 WCAG 2.1 AA Themes

    private var v2ThemePickerCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("WCAG 2.1 AA Theme", icon: "paintpalette.fill", color: ArcticGlassTheme.violetAccent)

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
                                Text(pal.usesBlur ? "Glass + Scrim" : "True OLED • 0 Blur")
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

    // MARK: - v2 Card C: Synthesized Zero-Asset Audio & 5 Sound Test Buttons

    private var v2AudioAndCuesCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Synthesized Audio & Haptics", icon: "waveform.circle.fill", color: ArcticGlassTheme.mintCall)

                Toggle("Synthesized PCM WAV Cues", isOn: Binding(
                    get: { container.feedbackEngine.audioEnabled },
                    set: { enabled in
                        container.feedbackEngine.audioEnabled = enabled
                        Task { try? await container.marketDataStore.setMeta(.audioEnabled, value: enabled ? "1" : "0") }
                    }
                ))
                .font(.system(size: 13, weight: .semibold))
                .tint(ArcticGlassTheme.mintCall)

                Toggle("Tactile Haptics", isOn: Binding(
                    get: { container.feedbackEngine.hapticsEnabled },
                    set: { enabled in
                        container.feedbackEngine.hapticsEnabled = enabled
                        Task { try? await container.marketDataStore.setMeta(.hapticsEnabled, value: enabled ? "1" : "0") }
                    }
                ))
                .font(.system(size: 13, weight: .semibold))
                .tint(ArcticGlassTheme.mintCall)

                Text("5 Zero-Asset Sound Tests (44.1 kHz 16-bit WAV)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                    ForEach(AudioCue.allCases) { cue in
                        let col: Color = {
                            switch cue {
                            case .scannerLoop: return ArcticGlassTheme.arcticCyan
                            case .buyLock: return ArcticGlassTheme.mintCall
                            case .sellLock: return ArcticGlassTheme.crimsonPut
                            case .noSignal: return ArcticGlassTheme.neutralMuted
                            case .safeMarginReached: return ArcticGlassTheme.violetAccent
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

    // MARK: - v2 Card D: Bridge & Latency Diagnostics

    private var v2BridgeDiagnosticsCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Bridge & Clock Diagnostics", icon: "antenna.radiowaves.left.and.right", color: ArcticGlassTheme.arcticCyan)

                diagRow("WebSocket Sniffer", container.bridgeController.isConnected ? "Connected (\(container.bridgeController.totalFramesCaptured) frames)" : "Standby")
                diagRow("WS Ping RTT", container.orchestrator.wsRttMs.map { String(format: "%.0f ms", $0) } ?? "—")
                diagRow("Tick Latency", container.orchestrator.tickLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—")
                diagRow("Server Clock Offset", container.orchestrator.serverClockOffsetMs.map { String(format: "%+.0f ms", $0) } ?? "—")
                diagRow("Scrollback Status", container.orchestrator.scrollbackStatusMessage ?? "Idle")

                HStack(spacing: 8) {
                    Button("Auto-Scroll History") {
                        container.orchestrator.requestAutoScrollback()
                        statusBanner = "Auto-scrollback requested (\(container.orchestrator.historyTargetBars) bars)"
                    }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(ArcticGlassTheme.onAccentText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(ArcticGlassTheme.callMintCyanGradient))
                    .buttonStyle(.plain)

                    Button("Stop Scroll") {
                        container.orchestrator.stopAutoScrollback()
                    }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(ArcticGlassTheme.flatThermalSurface))
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func diagRow(_ key: String, _ value: String) -> some View {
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

    // MARK: - 1. Signals, Scanning & Strategy Controls

    private var scanningAndStrategyCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    sectionTitle("Signals & Scanning", icon: "dot.radiowaves.left.and.right", color: ArcticGlassTheme.arcticCyan)
                    Spacer()
                    InfoTipButton(topic: .scanMode)
                }

                Text("Anti-Repaint Lock Active: Demo warmup signals require 5-family orthogonal confluence; Real mode requires N≥200 + Holm-Bonferroni verified edge.")
                    .font(.system(size: 11))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Scan Mode")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                    Picker(
                        "Scan Mode",
                        selection: Binding(
                            get: { container.orchestrator.scanMode },
                            set: { mode in Task { await container.orchestrator.setScanMode(mode) } }
                        )
                    ) {
                        Text("Focus (Active Chart)").tag(ScanMode.focus)
                        Text("Pinned Watchlist (Max 5)").tag(ScanMode.watchlist)
                    }
                    .pickerStyle(.segmented)
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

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
                            Text("Intrabar Entry (CURRENT_CANDLE)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            InfoTipButton(topic: .currentCandleMode, iconSize: 14)
                        }
                        Text("5m/30m/1h only (1m blocked). Can repaint before candle close.")
                            .font(.system(size: 11))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                }
                .tint(ArcticGlassTheme.arcticAmber)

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
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            InfoTipButton(topic: .otcSubscriptions, iconSize: 14)
                        }
                        Text("Experimental market-data-only stream for pinned OTC pairs (recommended OFF).")
                            .font(.system(size: 11))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                }
                .tint(ArcticGlassTheme.arcticAmber)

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
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            InfoTipButton(topic: .backgroundRelay, iconSize: 14)
                        }
                        Text("Optional 30m/1h background PiP feed; auto-disconnects on foreground return.")
                            .font(.system(size: 11))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                }
                .tint(ArcticGlassTheme.arcticAmber)
            }
        }
    }

    // MARK: - 2. Alerts, Haptics, Voice & Floating PiP

    private var alertsHapticsAndPiPCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle("Alerts, Voice & Floating PiP", icon: "bell.badge.waveform.fill", color: ArcticGlassTheme.mintCall)
                    Spacer()
                    InfoTipButton(topic: .pipHud)
                }

                Toggle("Voice Signal Readouts", isOn: Binding(
                    get: { container.feedbackEngine.voiceReadoutsEnabled },
                    set: { container.feedbackEngine.voiceReadoutsEnabled = $0 }
                ))
                .font(.system(size: 13, weight: .medium))
                .tint(ArcticGlassTheme.mintCall)

                HStack(spacing: 8) {
                    hapticTestPill("Test BUY", color: ArcticGlassTheme.mintCall) {
                        container.feedbackEngine.testSignature("call")
                    }
                    hapticTestPill("Test SELL", color: ArcticGlassTheme.crimsonPut) {
                        container.feedbackEngine.testSignature("put")
                    }
                    hapticTestPill("Test TOXIC", color: ArcticGlassTheme.arcticAmber) {
                        container.feedbackEngine.testSignature("toxic")
                    }
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Floating PiP HUD (16:9)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("\(container.pipCoordinator.statusMessage) • \(container.thermalMonitor.policy.label)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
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
                    .foregroundStyle(ArcticGlassTheme.onAccentText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(ArcticGlassTheme.callMintCyanGradient))
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 3. Anti-Tilt Psychology & Demo Sandbox

    private var psychologyAndSandboxCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle("Anti-Tilt Psychology & Risk Guard", icon: "brain.head.profile", color: ArcticGlassTheme.violetAccent)
                    Spacer()
                    InfoTipButton(topic: .antiTiltRisk)
                }

                Text("• Stake cap ≤ 2.0% Quarter-Kelly\n• 2 losses or -2.5% DD → Caution ½ Size\n• 3 losses or >1.35× Martingale → 45m Lock\n• -5.0% DD or 10 trades → Daily Stop\n• +6.0% profit → Daily Profit Lock")
                    .font(.system(size: 11.5))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                Button {
                    showResetDemoAlert = true
                } label: {
                    Label("Reset Demo Sandbox (Demo Ledger Only)", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(ArcticGlassTheme.crimsonPut)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(ArcticGlassTheme.crimsonPut.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 4. Crash & Error Logs, Protocol Inspector & News Refresh

    private var diagnosticsLinkCard: some View {
        ArcticGlassCard(
            cornerRadius: 18,
            thermalState: container.thermalMonitor.policy.state,
            accentBorder: crashLogger.previousCrashReport != nil ? ArcticGlassTheme.crimsonPut : ArcticGlassTheme.arcticCyan
        ) {
            VStack(spacing: 11) {
                Button {
                    onOpenCrashLogs()
                } label: {
                    HStack {
                        Label("Crash & Error Logs (\(crashLogger.entries.count) events)", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(crashLogger.previousCrashReport != nil ? ArcticGlassTheme.crimsonPut : ArcticGlassTheme.textPrimary)
                        Spacer()
                        if crashLogger.previousCrashReport != nil {
                            Text("CRASH")
                                .font(.system(size: 9, weight: .heavy, design: .rounded))
                                .foregroundStyle(ArcticGlassTheme.onAccentText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(ArcticGlassTheme.crimsonPut))
                        }
                        Image(systemName: "chevron.right")
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                }
                .buttonStyle(.plain)

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                Button {
                    onOpenInspector()
                } label: {
                    HStack {
                        Label("Protocol Inspector & Quotex Mirrors", systemImage: "waveform.and.magnifyingglass")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                }
                .buttonStyle(.plain)

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                Button {
                    Task {
                        await container.orchestrator.refreshMacroNewsNow()
                        statusBanner = "ForexFactory high-impact calendar refreshed"
                    }
                } label: {
                    HStack {
                        Label("Refresh ForexFactory News Calendar", systemImage: "newspaper.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 5. 7-Day Signing Reminder & WAL-Safe Backup

    private var signingAndBackupCard: some View {
        let snap = container.signingReminderScheduler.snapshot
        let barColor: Color = snap.isExpired
            ? ArcticGlassTheme.crimsonPut
            : (snap.isUrgent ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)

        return ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle("7-Day Signing & Backups", icon: "externaldrive.badge.checkmark", color: ArcticGlassTheme.mintCall)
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
                        Text("Reminders on Day 5 & Day 6 (enable LiveContainer 'Fix Local Notifications').")
                            .font(.system(size: 10))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                    Spacer()
                    Button("Refreshed") {
                        Task {
                            await container.signingReminderScheduler.markRefreshedToday()
                            statusBanner = "7-day signing clock reset & alerts scheduled"
                        }
                    }
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(ArcticGlassTheme.callMintCyanGradient))
                    .buttonStyle(.plain)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(ArcticGlassTheme.canvasTop.opacity(0.8))
                        Capsule().fill(barColor).frame(width: max(4, proxy.size.width * snap.progressFraction))
                    }
                }
                .frame(height: 7)

                Button {
                    Task { await exportBackupNow() }
                } label: {
                    HStack {
                        if isExportingBackup {
                            ProgressView().tint(ArcticGlassTheme.canvasTop)
                        } else {
                            Image(systemName: "square.and.arrow.up.on.square.fill")
                        }
                        Text("Export Backup Now (All 4 Databases)")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                    .background(RoundedRectangle(cornerRadius: 12).fill(ArcticGlassTheme.callMintCyanGradient))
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
                sectionTitle("Optional OANDA v20 Token (Live Spread Audit)", icon: "key.fill", color: ArcticGlassTheme.arcticCyan)
                TextField("OANDA Account ID (optional)", text: $oandaAccountID)
                    .font(.system(size: 12, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(ArcticGlassTheme.canvasTop.opacity(0.7)))
                SecureField("OANDA v20 Practice Token (optional)", text: $oandaToken)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(ArcticGlassTheme.canvasTop.opacity(0.7)))
                Button("Save to Keychain") {
                    KeychainSecretHelper.save(key: "kairos.oanda.account_id", value: oandaAccountID)
                    KeychainSecretHelper.save(key: "kairos.oanda.token", value: oandaToken)
                    statusBanner = "Saved OANDA credentials to Keychain"
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(ArcticGlassTheme.arcticCyan)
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
                .foregroundStyle(ArcticGlassTheme.textPrimary)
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
            statusBanner = "WAL-safe backup saved to Documents/Backups"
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
            kSecAttrService as String: "com.kairos.signal.ios",
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    static func read(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kairos.signal.ios",
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data
        else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
