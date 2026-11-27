import Foundation
import Observation
import SwiftUI

/// Root `@MainActor` dependency container bootstrapping all 4 physically isolated SQLite
/// WAL pools, persistence actors, protocol diagnostics, and 7-day signing reminders.
@MainActor
@Observable
public final class KairosAppContainer {
    public let paths: RuntimeContainerPaths
    public let pools: DatabasePools
    public let marketDataStore: MarketDataStore
    public let shadowSignalStore: ShadowSignalStore
    public let realLedgerStore: LedgerStore<RealMode>
    public let demoLedgerStore: LedgerStore<DemoMode>
    public let protocolConfigStore: ProtocolConfigStore
    public let signingReminderScheduler: SigningReminderScheduler

    public var hasAcceptedDisclosure: Bool = false
    public var isBootstrapping: Bool = true
    public var activeProtocolConfig: ProtocolConfig = .default
    public var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    public var observedFrameCount: Int = 0
    public var prunedCandlesOnLaunch: Int = 0
    public var lastActiveChartURL: URL

    private var thermalObserver: (any NSObjectProtocol)?

    public init(paths: RuntimeContainerPaths) throws {
        self.paths = paths
        let openedPools = try DatabaseBootstrap.openAll(paths: paths)
        self.pools = openedPools

        let marketStore = MarketDataStore(dbPool: openedPools.marketPool)
        self.marketDataStore = marketStore
        self.shadowSignalStore = ShadowSignalStore(dbPool: openedPools.shadowPool)
        self.realLedgerStore = LedgerStore<RealMode>(dbPool: openedPools.ledgerRealPool)
        self.demoLedgerStore = LedgerStore<DemoMode>(dbPool: openedPools.ledgerDemoPool)
        self.protocolConfigStore = ProtocolConfigStore(marketDataStore: marketStore)
        self.signingReminderScheduler = SigningReminderScheduler(marketDataStore: marketStore)
        self.lastActiveChartURL = ProtocolConfig.default.activeMirrorURL

        self.thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.thermalState = ProcessInfo.processInfo.thermalState
            }
        }
    }

    /// Runs launch-time initialization off the main thread: disclosure check, protocol config,
    /// daily candle retention pruner, and 7-day signing reminder bootstrap.
    public func performLaunchTasks() async {
        defer { isBootstrapping = false }

        do {
            let acceptedVersion = try await marketDataStore.getMeta(.disclosureAcceptedVersion)
            self.hasAcceptedDisclosure = (acceptedVersion == FirstRunDisclosureView.currentDisclosureVersion)

            let config = try await protocolConfigStore.loadConfig()
            self.activeProtocolConfig = config
            self.lastActiveChartURL = config.activeMirrorURL

            let pruned = try await marketDataStore.pruneExpiredCandles()
            self.prunedCandlesOnLaunch = pruned
        } catch {
            self.hasAcceptedDisclosure = false
        }

        await signingReminderScheduler.bootstrap()
    }

    public func acceptFirstRunDisclosure() async {
        do {
            try await marketDataStore.setMeta(
                .disclosureAcceptedVersion,
                value: FirstRunDisclosureView.currentDisclosureVersion
            )
            try await marketDataStore.setMeta(
                .disclosureAcceptedAt,
                value: String(Date().timeIntervalSince1970)
            )
            self.hasAcceptedDisclosure = true
        } catch {
            // Keep gate active if SQLite write failed.
            self.hasAcceptedDisclosure = false
        }
    }

    public func applyUpdatedProtocolConfig(_ config: ProtocolConfig) {
        self.activeProtocolConfig = config
        self.lastActiveChartURL = config.activeMirrorURL
    }

    public func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .active {
            thermalState = ProcessInfo.processInfo.thermalState
            signingReminderScheduler.refreshCountdown()
        }
    }
}

@main
public struct KairosApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var container: KairosAppContainer?
    @State private var bootstrapErrorMessage: String?

    public init() {
        do {
            let paths = try RuntimeContainerPaths.liveContainerDefault()
            let built = try KairosAppContainer(paths: paths)
            _container = State(initialValue: built)
            _bootstrapErrorMessage = State(initialValue: nil)
        } catch {
            _container = State(initialValue: nil)
            _bootstrapErrorMessage = State(initialValue: error.localizedDescription)
        }
    }

    public var body: some Scene {
        WindowGroup {
            Group {
                if let container {
                    AppNavigationRoot(container: container)
                        .task {
                            await container.performLaunchTasks()
                        }
                        .onChange(of: scenePhase) { _, newPhase in
                            container.handleScenePhaseChange(newPhase)
                        }
                } else {
                    BootstrapFailureRecoveryView(
                        message: bootstrapErrorMessage ?? "Unknown SQLite container initialization error."
                    )
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

private struct BootstrapFailureRecoveryView: View {
    let message: String

    var body: some View {
        ZStack {
            SapphireAtmosphereBackground()
            ArcticGlassCard(cornerRadius: 20, accentBorder: ArcticGlassTheme.crimsonPut) {
                VStack(alignment: .leading, spacing: 12) {
                    KairosWordmarkView(subtitle: "BOOTSTRAP ERROR")
                    Text("Unable to open Kairos SQLite pools")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Text(message)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(ArcticGlassTheme.crimsonPut)
                    Text("Verify LiveContainer storage permissions and ensure Library/Application Support/Database/ is writable.")
                        .font(.system(size: 12))
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
            }
            .padding(24)
        }
    }
}
