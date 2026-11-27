import SwiftUI
import WebKit

public enum KairosTab: String, CaseIterable, Identifiable {
    case deck = "Deck"
    case scanner = "Scanner"
    case lab = "Lab"
    case ledger = "Ledger"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .deck: return "rectangle.split.1x2.fill"
        case .scanner: return "dot.radiowaves.left.and.right"
        case .lab: return "flask.fill"
        case .ledger: return "chart.line.uptrend.xyaxis"
        }
    }
}

/// Root navigation shell:
/// 1. Gates initial launch behind persisted `FirstRunDisclosureView`.
/// 2. Hosts a single persistent passive `SpikeWebViewHost` behind all 4 tabs so WebKit
///    never freezes when switching tabs or opening `ProtocolInspectorDrawer`.
/// 3. Renders the 4-tab Arctic Glass & Sapphire dock (Deck, Scanner, Lab, Ledger).
public struct AppNavigationRoot: View {
    @Bindable public var container: KairosAppContainer

    @State private var selectedTab: KairosTab = .deck
    @State private var showProtocolInspector = false
    @State private var webViewReloadToken = UUID()
    @State private var snifferConnected = false
    @State private var lastObservedEventTag: String = "Idle"

    public init(container: KairosAppContainer) {
        self.container = container
    }

    public var body: some View {
        ZStack {
            if container.isBootstrapping {
                SapphireAtmosphereBackground(thermalState: container.thermalState)
                VStack(spacing: 14) {
                    KairosWordmarkView(subtitle: "INITIALIZING")
                    ProgressView()
                        .tint(ArcticGlassTheme.arcticCyan)
                }
            } else if !container.hasAcceptedDisclosure {
                FirstRunDisclosureView(thermalState: container.thermalState) {
                    await container.acceptFirstRunDisclosure()
                }
            } else {
                mainTabbedWorkspace
            }
        }
        .sheet(isPresented: $showProtocolInspector) {
            ProtocolInspectorDrawer(
                protocolConfigStore: container.protocolConfigStore,
                marketDataStore: container.marketDataStore,
                thermalState: container.thermalState
            ) { updated in
                container.applyUpdatedProtocolConfig(updated)
                webViewReloadToken = UUID()
            }
        }
    }

    // MARK: - Main Workspace (Single Persistent WebView Behind Tabs)

    private var mainTabbedWorkspace: some View {
        GeometryReader { _ in
            VStack(spacing: 0) {
                ZStack {
                    // Single persistent Quotex WKWebView mounted at all times so WebKit never freezes.
                    VStack(spacing: 0) {
                        deckHudBar
                            .padding(.horizontal, 10)
                            .padding(.top, 6)
                            .padding(.bottom, 6)

                        SpikeWebViewHost(
                            url: container.lastActiveChartURL,
                            reloadToken: webViewReloadToken,
                            protocolConfigStore: container.protocolConfigStore
                        ) { eventTag, isSnifferLive in
                            lastObservedEventTag = eventTag
                            snifferConnected = isSnifferLive
                            container.observedFrameCount += 1
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                    .background(SapphireAtmosphereBackground(thermalState: container.thermalState))
                    .opacity(selectedTab == .deck ? 1.0 : 0.0)
                    .allowsHitTesting(selectedTab == .deck)

                    // Non-Deck Tabs overlay above the persistent WebView
                    if selectedTab != .deck {
                        ZStack {
                            SapphireAtmosphereBackground(thermalState: container.thermalState)
                            VStack(spacing: 0) {
                                nonDeckHeaderBar
                                ScrollView {
                                    VStack(spacing: 12) {
                                        switch selectedTab {
                                        case .scanner:
                                            scannerSlice1Panel
                                        case .lab:
                                            labSlice1Panel
                                        case .ledger:
                                            ledgerSlice1Panel
                                        case .deck:
                                            EmptyView()
                                        }
                                        signingCountdownCard
                                        fourPoolHealthCard
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.top, 8)
                                    .padding(.bottom, 24)
                                }
                            }
                        }
                    }
                }

                frostedBottomDock
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    // MARK: - Deck Compact 80 pt Arctic Glass HUD Bar

    private var deckHudBar: some View {
        AdaptiveHudContainer(thermalState: container.thermalState, spacing: 10) {
            HStack(spacing: 10) {
                ScoreRingGaugeView(
                    score: snifferConnected ? 100 : 0,
                    mode: .setupQuality,
                    diameter: 44,
                    lineWidth: 4.0
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        KairosWordmarkView()
                        Text("DEMO SPIKE")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.arcticAmber)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(ArcticGlassTheme.arcticAmber.opacity(0.16)))
                    }

                    HStack(spacing: 6) {
                        Circle()
                            .fill(snifferConnected ? ArcticGlassTheme.mintCall : ArcticGlassTheme.arcticAmber)
                            .frame(width: 7, height: 7)
                        Text("Sniffer: \(lastObservedEventTag)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                            .lineLimit(1)
                        Text("(\(container.observedFrameCount))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.arcticCyan)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    webViewReloadToken = UUID()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(ArcticGlassTheme.canvasTop.opacity(0.65)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reload Quotex WebView")

                Button {
                    showProtocolInspector = true
                } label: {
                    Image(systemName: "waveform.and.magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.canvasTop)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(ArcticGlassTheme.callMintCyanGradient))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Protocol Inspector")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 76, maxHeight: 84)
            .adaptiveHudChrome(
                thermalState: container.thermalState,
                cornerRadius: 18,
                tint: ArcticGlassTheme.canvasMid,
                dashedBorderColor: ArcticGlassTheme.arcticAmber
            )
        }
    }

    // MARK: - Non-Deck Header & Bottom Dock

    private var nonDeckHeaderBar: some View {
        HStack {
            KairosWordmarkView(subtitle: selectedTab.rawValue.uppercased())
            Spacer()
            Button {
                showProtocolInspector = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Inspector")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(ArcticGlassTheme.textPrimary)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Capsule().fill(ArcticGlassTheme.flatThermalSurface))
                .overlay(Capsule().stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var frostedBottomDock: some View {
        HStack(spacing: 6) {
            ForEach(KairosTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 17, weight: .semibold))
                        Text(tab.rawValue)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundStyle(isSelected ? ArcticGlassTheme.chipCyan : ArcticGlassTheme.textSecondary)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(ArcticGlassTheme.chipCyan.opacity(0.14))
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(ArcticGlassTheme.canvasTop.opacity(0.95))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ArcticGlassTheme.specularHairlineGradient)
                .frame(height: 0.75)
        }
    }

    // MARK: - Slice 1 Tab Panels & Housekeeping Cards

    private var scannerSlice1Panel: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Selected-Pair Scanner (Focus Mode)")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    Text("Slice 2")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                }
                Text("Focus Mode is active by default (zero outbound frames). Complete the Day-1 Protocol Spike (a)–(g) in the Inspector drawer before enabling Watchlist or market-data subscriptions in Slice 2.")
                    .font(.system(size: 12))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)

                let slots = container.activeProtocolConfig.verifiedExpirySlots
                    .sorted()
                    .map(\.displayLabel)
                    .joined(separator: " • ")
                Text("Verified TIME slots: \(slots)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ArcticGlassTheme.mintCall)
            }
        }
    }

    private var labSlice1Panel: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Purged Walk-Forward Strategy Lab")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    Text("Slice 4")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                }
                Text("Lock-free GRDB snapshot pool (`market_candles.sqlite`) and 60d/90d/365d candle retention pruner are live. Walk-Forward + 10k Stationary Block Bootstrap arrive in Slice 4.")
                    .font(.system(size: 12))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
    }

    private var ledgerSlice1Panel: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalState) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Shadow Calibration & Isolated Ledgers")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    Text("Slice 4")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                }
                Text("Account-agnostic `shadow_signals.sqlite` (4-loss quarantine + pooled Holm–Bonferroni) and phantom-typed `ledger_real.sqlite` / `ledger_demo.sqlite` are initialized and isolated.")
                    .font(.system(size: 12))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
    }

    private var signingCountdownCard: some View {
        let snap = container.signingReminderScheduler.snapshot
        let barColor: Color = snap.isExpired
            ? ArcticGlassTheme.crimsonPut
            : (snap.isUrgent ? ArcticGlassTheme.arcticAmber : ArcticGlassTheme.mintCall)

        return ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalState) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("7-Day SideStore / LiveContainer Signing")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text(
                            snap.isExpired
                                ? "Signing window expired — refresh in SideStore now"
                                : "\(snap.daysRemaining)d \(snap.hoursRemaining)h remaining (alerts at Day 5 & Day 6)"
                        )
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(barColor)
                    }
                    Spacer()
                    Button("Refreshed Today") {
                        Task {
                            await container.signingReminderScheduler.markRefreshedToday()
                        }
                    }
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(ArcticGlassTheme.callMintCyanGradient))
                    .buttonStyle(.plain)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(ArcticGlassTheme.canvasTop.opacity(0.8))
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(4, proxy.size.width * snap.progressFraction))
                    }
                }
                .frame(height: 8)

                Text("Requires LiveContainer's \"Fix Local Notifications\" toggle to deliver Day 5 / Day 6 alerts.")
                    .font(.system(size: 11))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
    }

    private var fourPoolHealthCard: some View {
        ArcticGlassCard(cornerRadius: 18, thermalState: container.thermalState) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("4-Pool SQLite WAL Status")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Spacer()
                    Text("com.kairos.signal.ios")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.arcticCyan)
                }
                poolRow(name: "market_candles.sqlite", detail: "Pool 1 • Candles, Payouts, Config, Meta")
                poolRow(name: "shadow_signals.sqlite", detail: "Pool 2 • Account-Agnostic Grading & Holm")
                poolRow(name: "ledger_real.sqlite", detail: "Pool 3 • RealMode (CHECK is_demo = 0)")
                poolRow(name: "ledger_demo.sqlite", detail: "Pool 4 • DemoMode (CHECK is_demo = 1)")
            }
        }
    }

    private func poolRow(name: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(ArcticGlassTheme.mintCall)
                .frame(width: 7, height: 7)
            Text(name)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
            Spacer()
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Strictly Passive Day-1 Spike WKWebView Host (Replaced by QuotexBridgeController in Slice 2)

private struct SpikeWebViewHost: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    let protocolConfigStore: ProtocolConfigStore
    let onFrameObserved: @MainActor (String, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            protocolConfigStore: protocolConfigStore,
            onFrameObserved: onFrameObserved
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let userContentController = WKUserContentController()
        let weakProxy = WeakScriptMessageProxy(target: context.coordinator)
        userContentController.add(weakProxy, contentWorld: .page, name: "qxTelemetry")

        if let scriptURL = Bundle.main.url(forResource: "WebSocketSniffer", withExtension: "js"),
           let source = try? String(contentsOf: scriptURL, encoding: .utf8)
        {
            let userScript = WKUserScript(
                source: source,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
            userContentController.addUserScript(userScript)
        }

        let config = WKWebViewConfiguration()
        config.userContentController = userContentController
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 5.0 / 255.0, green: 15.0 / 255.0, blue: 32.0 / 255.0, alpha: 1.0)
        webView.scrollView.backgroundColor = webView.backgroundColor

        context.coordinator.lastLoadedURL = url
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken || context.coordinator.lastLoadedURL != url {
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.lastLoadedURL = url
            webView.load(URLRequest(url: url))
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: "qxTelemetry",
            contentWorld: .page
        )
        webView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let protocolConfigStore: ProtocolConfigStore
        let onFrameObserved: @MainActor (String, Bool) -> Void
        var lastLoadedURL: URL?
        var lastReloadToken: UUID?

        init(
            protocolConfigStore: ProtocolConfigStore,
            onFrameObserved: @MainActor @escaping (String, Bool) -> Void
        ) {
            self.protocolConfigStore = protocolConfigStore
            self.onFrameObserved = onFrameObserved
        }

        func handleTelemetryMessage(_ body: Any) {
            guard let dict = body as? [String: Any] else { return }

            let kindRaw = dict["kind"] as? String ?? "unknown"
            let kind = CapturedFrameKind(rawValue: kindRaw) ?? .unknown
            let eventTag = dict["eventTag"] as? String ?? (dict["state"] as? String ?? kindRaw)
            let socketId = dict["socketId"] as? Int
            let url = dict["url"] as? String ?? ""
            let byteLength = dict["byteLength"] as? Int ?? 0
            let truncated = dict["truncated"] as? Bool ?? false
            let monotonicSec = dict["monotonicSec"] as? Double ?? ProcessInfo.processInfo.systemUptime

            let payloadPreview: String
            if let text = dict["payload"] as? String {
                payloadPreview = text
            } else if let b64 = dict["base64"] as? String {
                payloadPreview = "[binary base64] \(b64.prefix(256))"
            } else if let state = dict["state"] as? String {
                let code = dict["code"] as? Int ?? 0
                payloadPreview = "state=\(state) code=\(code) url=\(url)"
            } else {
                payloadPreview = String(describing: dict)
            }

            let frame = CapturedRawFrame(
                kind: kind,
                eventTag: eventTag,
                socketId: socketId,
                url: url,
                payloadPreview: payloadPreview,
                byteLength: byteLength,
                truncated: truncated,
                monotonicSec: monotonicSec
            )

            let isLive = (kind != .lifecycle) || (dict["state"] as? String != "close")
            onFrameObserved(eventTag, isLive)

            let store = protocolConfigStore
            Task {
                await store.appendCapturedFrame(frame)
            }
        }

        // Jetsam recovery: auto-reload last active URL if WebContent process terminates.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if let target = lastLoadedURL {
                webView.load(URLRequest(url: target))
            } else {
                webView.reload()
            }
        }
    }

    @MainActor
    final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?

        init(target: Coordinator) {
            self.target = target
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.handleTelemetryMessage(message.body)
        }
    }
}
