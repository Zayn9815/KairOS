import Security
import SwiftUI

/// Complete, user-friendly Settings hub for Kairos:
/// - Scanning & Strategy controls (Focus/Watchlist, Verified TIME slots, experimental toggles)
/// - Alerts, Haptics (with live Test buttons), Voice Readouts, PiP HUD & Thermal status
/// - Anti-Tilt Psychology summary, isolated "Reset Demo Sandbox", optional OANDA v20 Keychain token
/// - 7-Day SideStore/LiveContainer Signing Countdown, WAL-Safe "Export Backup Now" + Share Sheet,
///   and Protocol Inspector launcher.
public struct SettingsView: View {
    @Bindable public var container: KairosAppContainer
    public let onOpenInspector: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var config: ProtocolConfig = .default
    @State private var showResetDemoAlert = false
    @State private var isExportingBackup = false
    @State private var backupShareURLs: [URL] = []
    @State private var showShareSheet = false
    @State private var statusBanner: String?
    @State private var oandaAccountID: String = ""
    @State private var oandaToken: String = ""

    public init(container: KairosAppContainer, onOpenInspector: @escaping () -> Void) {
        self.container = container
        self.onOpenInspector = onOpenInspector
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

                        scanningAndStrategyCard
                        alertsHapticsAndPiPCard
                        psychologyAndSandboxCard
                        signingAndBackupCard
                        optionalOandaCard
                        diagnosticsLinkCard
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
                        .fontWeight(.semibold)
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

    // MARK: - 1. Scanning & Strategy Controls

    private var scanningAndStrategyCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Scanning & Execution Mode", icon: "dot.radiowaves.left.and.right", color: ArcticGlassTheme.arcticCyan)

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
                        Text("Experimental Intrabar Entry (CURRENT_CANDLE)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("5m/30m/1h only (1m blocked). First 20% window, 3s debounce, can repaint, starts shadowOnly.")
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
                        Text("Experimental OTC Watchlist Subscriptions")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("Market-data-only frames (off by default; enable only if Day-1 Spike confirms zero session eviction).")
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
                        Text("Experimental Background Socket Relay")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("Dials 500ms after backgrounding for 30m/1h PiP monitoring; disconnects on foreground return.")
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
                sectionTitle("Alerts, Haptics, Voice & PiP HUD", icon: "bell.badge.waveform.fill", color: ArcticGlassTheme.mintCall)

                Toggle("Distinct Tactile Haptics (CALL / PUT / TOXIC)", isOn: Binding(
                    get: { container.feedbackEngine.hapticsEnabled },
                    set: { container.feedbackEngine.hapticsEnabled = $0 }
                ))
                .font(.system(size: 13, weight: .medium))
                .tint(ArcticGlassTheme.mintCall)

                Toggle("Concise Voice Readouts (AVSpeech)", isOn: Binding(
                    get: { container.feedbackEngine.voiceReadoutsEnabled },
                    set: { container.feedbackEngine.voiceReadoutsEnabled = $0 }
                ))
                .font(.system(size: 13, weight: .medium))
                .tint(ArcticGlassTheme.mintCall)

                HStack(spacing: 8) {
                    hapticTestPill("Test CALL", color: ArcticGlassTheme.mintCall) {
                        container.feedbackEngine.testSignature("call")
                    }
                    hapticTestPill("Test PUT", color: ArcticGlassTheme.crimsonPut) {
                        container.feedbackEngine.testSignature("put")
                    }
                    hapticTestPill("Test TOXIC", color: ArcticGlassTheme.arcticAmber) {
                        container.feedbackEngine.testSignature("toxic")
                    }
                }

                Divider().overlay(ArcticGlassTheme.textSecondary.opacity(0.2))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Floating PiP HUD (480×270 16:9)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("\(container.pipCoordinator.statusMessage) • Thermal: \(container.thermalMonitor.policy.label)")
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
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Anti-Tilt Psychology & Risk Guard", icon: "brain.head.profile", color: ArcticGlassTheme.violetAccent)
                Text("• Quarter-Kelly cap ≤ 2.0% (0% if win prob ≤ breakeven)\n• 2 losses or -2.5% DD -> Caution Half-Size & +4.0% EV floor\n• 3 losses or >1.35x stake increase after loss -> 45m Cooldown Lock\n• -5.0% DD or 10 trades -> Daily Stop until 00:00 UTC\n• +6.0% profit or 40% giveback from ≥+4.0% -> Daily Profit Lock")
                    .font(.system(size: 11))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                Button {
                    showResetDemoAlert = true
                } label: {
                    Label("Reset Demo Sandbox (ledger_demo.sqlite only)", systemImage: "arrow.counterclockwise")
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

    // MARK: - 4. 7-Day Signing Reminder & WAL-Safe Backup

    private var signingAndBackupCard: some View {
        let snap = container.signingReminderScheduler.snapshot
        let barColor: Color = snap.isExpired
            ? ArcticGlassTheme.crimsonPut
            : (snap.isUrgent ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)

        return ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Signing Reminder & WAL-Safe Backups", icon: "externaldrive.badge.checkmark", color: ArcticGlassTheme.mintCall)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            snap.isExpired
                                ? "7-Day Signing Expired"
                                : "\(snap.daysRemaining)d \(snap.hoursRemaining)h left in 7-day SideStore window"
                        )
                        .font(.system(size: 12, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(barColor)
                        Text("Alerts scheduled at Day 5 (48h) & Day 6 (24h). Enable LiveContainer \"Fix Local Notifications\".")
                            .font(.system(size: 10))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                    Spacer()
                    Button("Refreshed Today") {
                        Task {
                            await container.signingReminderScheduler.markRefreshedToday()
                            statusBanner = "7-day signing clock reset & Day 5/6 alerts scheduled"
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
                        Text("Export Backup Now (All 4 SQLite Pools + JSON)")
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

    // MARK: - 5. Optional OANDA v20 Practice Spread Audit (Keychain)

    private var optionalOandaCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Optional OANDA v20 Practice Token (Live Audit)", icon: "key.fill", color: ArcticGlassTheme.arcticCyan)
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

    // MARK: - 6. Protocol Inspector & News Refresh

    private var diagnosticsLinkCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalMonitor.policy.state) {
            VStack(spacing: 10) {
                Button {
                    dismiss()
                    onOpenInspector()
                } label: {
                    HStack {
                        Label("Protocol Inspector, Mirrors & Day-1 Spike", systemImage: "waveform.and.magnifyingglass")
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
                        Label("Refresh ForexFactory Macro News Calendar", systemImage: "newspaper.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                        Spacer()
                    }
                }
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
            statusBanner = "Settings saved to market_candles.sqlite"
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
