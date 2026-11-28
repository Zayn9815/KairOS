import SwiftUI
import UIKit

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

/// Complete 4-tab Kairos root shell:
/// - Persisted `FirstRunDisclosureView` gate.
/// - Window-deferred hidden PiP `UIView` host (zero AVKit overhead until user taps Start PiP).
/// - Single persistent Quotex `WKWebView` mounted behind all tabs (`SplitDeckView`) with strict
///   tick-update isolation to prevent UIKit `UpdateCycle` crashes inside LiveContainer.
/// - 1-tap Crash & Error Log viewer banner whenever a previous crash report was captured.
@MainActor
public struct AppNavigationRoot: View {
    @Bindable public var container: KairosAppContainer

    @State private var selectedTab: KairosTab = .deck
    @State private var activeDrawer: ActiveHUDDrawer?
    @State private var pendingDrawer: ActiveHUDDrawer?

    private var crashLogger: CrashAndErrorLogger { CrashAndErrorLogger.shared }

    public init(container: KairosAppContainer) {
        self.container = container
    }

    public var body: some View {
        ZStack {
            // Plain lightweight hidden UIView mounted on the live UIWindow for lazy PiP attachment.
            PiPDisplayHostRepresentable(pipCoordinator: container.pipCoordinator)
                .frame(width: 48, height: 27)
                .allowsHitTesting(false)
                .opacity(0.01)

            if container.isBootstrapping {
                SapphireAtmosphereBackground(thermalState: container.thermalMonitor.policy.state)
                VStack(spacing: 14) {
                    KairosWordmarkView(subtitle: "INITIALIZING")
                    ProgressView()
                        .tint(ArcticGlassTheme.arcticCyan)
                }
            } else if !container.hasAcceptedDisclosure {
                FirstRunDisclosureView(thermalState: container.thermalMonitor.policy.state) {
                    await container.acceptFirstRunDisclosure()
                }
            } else {
                mainWorkspace
            }
        }
        .sheet(item: $activeDrawer, onDismiss: {
            if let next = pendingDrawer {
                pendingDrawer = nil
                activeDrawer = next
            }
        }) { drawer in
            drawerContent(for: drawer)
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationDragIndicator(.visible)
        }
    }

    private func openDrawer(_ drawer: ActiveHUDDrawer) {
        if activeDrawer == nil {
            activeDrawer = drawer
        } else if activeDrawer != drawer {
            pendingDrawer = drawer
            activeDrawer = nil
        }
    }

    @ViewBuilder
    private func drawerContent(for drawer: ActiveHUDDrawer) -> some View {
        switch drawer {
        case .confluenceBreakdown:
            ConfluenceMathDrawerView(
                orchestrator: container.orchestrator,
                thermalState: container.thermalMonitor.policy.state,
                onResetSignal: {
                    Task { await container.orchestrator.resetLockedSignal() }
                },
                onTriggerManualScan: {
                    Task { await container.orchestrator.triggerManualScan() }
                }
            )
        case .radarAndAuditLog:
            RadarAndAuditDrawerView(
                container: container,
                onSelectTab: { tab in
                    selectedTab = tab
                }
            )
        case .settings:
            SettingsView(
                container: container,
                onOpenInspector: {
                    openDrawer(.protocolInspector)
                },
                onOpenCrashLogs: {
                    openDrawer(.crashLogs)
                }
            )
        case .protocolInspector:
            ProtocolInspectorDrawer(
                protocolConfigStore: container.protocolConfigStore,
                marketDataStore: container.marketDataStore,
                thermalState: container.thermalMonitor.policy.state
            ) { updated in
                container.applyUpdatedProtocolConfig(updated)
                Task { await container.orchestrator.reloadConfig(updated) }
            }
        case .crashLogs:
            CrashLogViewerView(thermalState: container.thermalMonitor.policy.state)
        }
    }

    private var mainWorkspace: some View {
        GeometryReader { _ in
            VStack(spacing: 0) {
                if crashLogger.hasUnreadCrashReport {
                    crashAlertBanner
                }

                ZStack {
                    // Single persistent Split-Deck Quotex WKWebView always mounted behind non-Deck tabs
                    SplitDeckView(
                        orchestrator: container.orchestrator,
                        bridgeController: container.bridgeController,
                        pipCoordinator: container.pipCoordinator,
                        marketDataStore: container.marketDataStore,
                        thermalPolicy: container.thermalMonitor.policy,
                        onOpenDrawer: { drawer in openDrawer(drawer) },
                        onSelectTab: { tab in selectedTab = tab }
                    )
                    .opacity(selectedTab == .deck ? 1.0 : 0.0)
                    .allowsHitTesting(selectedTab == .deck)

                    if selectedTab != .deck {
                        ZStack {
                            SapphireAtmosphereBackground(thermalState: container.thermalMonitor.policy.state)
                            VStack(spacing: 0) {
                                nonDeckHeaderBar

                                switch selectedTab {
                                case .scanner:
                                    ScannerDashboardView(
                                        orchestrator: container.orchestrator,
                                        marketDataStore: container.marketDataStore,
                                        thermalMonitor: container.thermalMonitor,
                                        intrabarMasterEnabled: container.activeProtocolConfig.enableExperimentalCurrentCandle
                                    )
                                case .lab:
                                    StrategyLabView(
                                        walkForwardEngine: container.walkForwardEngine,
                                        shadowSignalStore: container.shadowSignalStore,
                                        backupExportService: container.backupExportService,
                                        orchestrator: container.orchestrator,
                                        activeConfig: container.activeProtocolConfig,
                                        thermalMonitor: container.thermalMonitor
                                    )
                                case .ledger:
                                    LedgerRiskView(
                                        orchestrator: container.orchestrator,
                                        shadowSignalStore: container.shadowSignalStore,
                                        realLedgerStore: container.realLedgerStore,
                                        demoLedgerStore: container.demoLedgerStore,
                                        thermalState: container.thermalMonitor.policy.state
                                    )
                                case .deck:
                                    EmptyView()
                                }
                            }
                        }
                    }
                }

                if selectedTab != .deck {
                    frostedBottomDock
                }
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    private var crashAlertBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(ArcticGlassTheme.crimsonPut)
            Text("Crash report captured from previous session")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
                .lineLimit(1)
            Spacer()
            Button("View Log") {
                openDrawer(.crashLogs)
            }
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(ArcticGlassTheme.onAccentText)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(ArcticGlassTheme.crimsonPut))
            .buttonStyle(.plain)

            Button {
                crashLogger.markCrashReportRead()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ArcticGlassTheme.crimsonPut.opacity(0.24))
    }

    private var nonDeckHeaderBar: some View {
        HStack(spacing: 8) {
            KairosWordmarkView(subtitle: selectedTab.rawValue.uppercased())
            Spacer()

            Button {
                openDrawer(.crashLogs)
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(
                        crashLogger.previousCrashReport != nil
                            ? ArcticGlassTheme.crimsonPut
                            : ArcticGlassTheme.arcticAmber
                    )
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(ArcticGlassTheme.flatThermalSurface))
                    .overlay(Circle().stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 0.9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Crash and Error Logs")

            Button {
                openDrawer(.protocolInspector)
            } label: {
                Image(systemName: "waveform.and.magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ArcticGlassTheme.arcticCyan)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(ArcticGlassTheme.flatThermalSurface))
                    .overlay(Circle().stroke(ArcticGlassTheme.specularHairlineGradient, lineWidth: 0.9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Protocol Inspector")

            Button {
                openDrawer(.settings)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Settings")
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
        .padding(.horizontal, 14)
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
}

/// Creates a lightweight plain `UIView` strictly inside `makeUIView` (once `UIWindowScene` exists)
/// and registers it with `PiPHUDCoordinator` without eagerly allocating `AVKit` controllers.
private struct PiPDisplayHostRepresentable: UIViewRepresentable {
    let pipCoordinator: PiPHUDCoordinator

    func makeUIView(context: Context) -> UIView {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 48, height: 27))
        host.backgroundColor = .clear
        host.isUserInteractionEnabled = false
        pipCoordinator.attachDisplayLayer(to: host)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        pipCoordinator.attachDisplayLayer(to: uiView)
    }
}
