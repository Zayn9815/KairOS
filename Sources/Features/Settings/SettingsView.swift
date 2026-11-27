import Security
import SwiftUI

/// Redesigned, user-friendly Settings hub for Kairos:
/// - Plain-English `(i)` InfoTip icons next to every complex trading, quant, protocol, and PiP setting.
/// - Dedicated "Show Live BUY/SELL Preview on Demo" toggle (Demo-only; Real always stays behind N>=200 + Holm).
/// - Crash & Error Logs launcher with unread crash badge, Protocol Inspector, WAL-safe Backups & 7-day Signing Timer.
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

    // MARK: - 1. Signals, Scanning & Strategy Controls

    private var scanningAndStrategyCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    sectionTitle("Signals & Scanning", icon: "dot.radiowaves.left.and.right", color: ArcticGlassTheme.arcticCyan)
                    Spacer()
                    InfoTipButton(topic: .scanMode)
                }

                // Demo Live Signal Preview Toggle
                HStack(alignment: .top, spacing: 8) {
                    Toggle(
                        isOn: Binding(
                            get: { container.orchestrator.showDemoLiveSignalPreview },
                            set: { val in
                                Task { await container.orchestrator.setDemoLiveSignalPreview(val) }
                            }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text("Show Live BUY / SELL Preview on Demo")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(ArcticGlassTheme.textPrimary)
                                InfoTipButton(topic: .demoPreviewSignals, iconSize: 14)
                            }
                            Text("Shows live BUY ▲ / SELL ▼ calls on Demo immediately (Real mode stays behind N≥200 + Holm).")
                                .font(.system(size: 11))
                                .foregroundStyle(ArcticGlassTheme.textSecondary)
                        }
                    }
                    .tint(ArcticGlassTheme.mintCall)
                }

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
                    sectionTitle("Alerts, Haptics, Voice & PiP", icon: "bell.badge.waveform.fill", color: ArcticGlassTheme.mintCall)
                    Spacer()
                    InfoTipButton(topic: .pipHud)
                }

                Toggle("Distinct Haptics (BUY / SELL / TOXIC)", isOn: Binding(
                    get: { container.feedbackEngine.hapticsEnabled },
                    set: { container.feedbackEngine.hapticsEnabled = $0 }
                ))
                .font(.system(size: 13, weight: .medium))
                .tint(ArcticGlassTheme.mintCall)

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
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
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
                    dismiss()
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
                                .foregroundStyle(ArcticGlassTheme.canvasTop)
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
                    dismiss()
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
