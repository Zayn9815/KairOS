import SwiftUI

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
/// - Hidden app-lifetime PiP `AVSampleBufferDisplayLayer` host (never destroyed).
/// - Single persistent Quotex `WKWebView` mounted behind all tabs (`SplitDeckView`).
/// - Full live `ScannerDashboardView`, `StrategyLabView`, `LedgerRiskView`, `SettingsView`,
///   and `ProtocolInspectorDrawer`.
public struct AppNavigationRoot: View {
    @Bindable public var container: KairosAppContainer

    @State private var selectedTab: KairosTab = .deck
    @State private var showSettings = false
    @State private var showProtocolInspector = false

    public init(container: KairosAppContainer) {
        self.container = container
    }

    public var body: some View {
        ZStack {
            // App-lifetime hidden PiP display layer host (keeps AVPictureInPictureController alive forever)
            HiddenPiPHostView(hostView: container.pipCoordinator.hostContainerView)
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
        .sheet(isPresented: $showSettings) {
            SettingsView(container: container) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showProtocolInspector = true
                }
            }
        }
        .sheet(isPresented: $showProtocolInspector) {
            ProtocolInspectorDrawer(
                protocolConfigStore: container.protocolConfigStore,
                marketDataStore: container.marketDataStore,
                thermalState: container.thermalMonitor.policy.state
            ) { updated in
                container.applyUpdatedProtocolConfig(updated)
                Task { await container.orchestrator.reloadConfig(updated) }
            }
        }
    }

    private var mainWorkspace: some View {
        VStack(spacing: 0) {
            ZStack {
                // Single persistent Split-Deck Quotex WKWebView always mounted behind non-Deck tabs
                SplitDeckView(
                    orchestrator: container.orchestrator,
                    bridgeController: container.bridgeController,
                    pipCoordinator: container.pipCoordinator,
                    thermalState: container.thermalMonitor.policy.state,
                    onOpenInspector: { showProtocolInspector = true },
                    onOpenSettings: { showSettings = true }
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

            frostedBottomDock
        }
    }

    private var nonDeckHeaderBar: some View {
        HStack(spacing: 8) {
            KairosWordmarkView(subtitle: selectedTab.rawValue.uppercased())
            Spacer()

            Button {
                showProtocolInspector = true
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
                showSettings = true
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

private struct HiddenPiPHostView: UIViewRepresentable {
    let hostView: UIView

    func makeUIView(context: Context) -> UIView {
        hostView
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
