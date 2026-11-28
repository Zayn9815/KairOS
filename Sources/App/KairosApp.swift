import Foundation
import Observation
import SwiftUI

/// Root `@MainActor` dependency container wiring all 4 physically isolated SQLite WAL pools,
/// passive Quotex bridge/parser/clock/feeds, Layer 0–4 SignalOrchestrator, Strategy Lab,
/// Anti-Tilt RiskGuards, PiP HUD, Audio/Haptics, Thermal Monitor, Signing Reminders & Backups.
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
    public let backupExportService: BackupExportService

    public let frameParser: QuotexFrameParser
    public let healthMonitor: TelemetryHealthMonitor
    public let clockSync: ServerClockSync
    public let socketActor: QuotexSocketActor
    public let historyPaginator: DeepHistoryPaginator
    public let externalFeeds: ExternalFeedsClient
    public let bridgeController: QuotexBridgeController

    public let thermalMonitor: ThermalBudgetMonitor
    public let audioCoordinator: AudioLifecycleCoordinator
    public let synthesizedAudioEngine: SynthesizedAudioEngine
    public let feedbackEngine: AlertFeedbackEngine
    public let pipCoordinator: PiPHUDCoordinator
    public let walkForwardEngine: WalkForwardEngine
    public let orchestrator: SignalOrchestrator

    public var hasAcceptedDisclosure: Bool = false
    public var isBootstrapping: Bool = true
    public var activeProtocolConfig: ProtocolConfig = .default
    public var prunedCandlesOnLaunch: Int = 0

    public init(paths: RuntimeContainerPaths) throws {
        self.paths = paths
        CrashAndErrorLogger.shared.install(paths: paths)
        let openedPools = try DatabaseBootstrap.openAll(paths: paths)
        self.pools = openedPools

        let marketStore = MarketDataStore(dbPool: openedPools.marketPool)
        let shadowStore = ShadowSignalStore(dbPool: openedPools.shadowPool)
        let realLedger = LedgerStore<RealMode>(dbPool: openedPools.ledgerRealPool)
        let demoLedger = LedgerStore<DemoMode>(dbPool: openedPools.ledgerDemoPool)
        let cfgStore = ProtocolConfigStore(marketDataStore: marketStore)
        let signingScheduler = SigningReminderScheduler(marketDataStore: marketStore)
        let backupSvc = BackupExportService(pools: openedPools, protocolConfigStore: cfgStore)

        let parser = QuotexFrameParser(config: .default)
        let health = TelemetryHealthMonitor()
        let clock = ServerClockSync()
        let socket = QuotexSocketActor(frameParser: parser)
        let paginator = DeepHistoryPaginator(marketDataStore: marketStore, socketActor: socket)
        let feeds = ExternalFeedsClient(paths: paths)
        let bridge = QuotexBridgeController(
            initialURL: ProtocolConfig.default.activeMirrorURL,
            protocolConfigStore: cfgStore,
            frameParser: parser
        )

        let thermal = ThermalBudgetMonitor()
        let audio = AudioLifecycleCoordinator()
        let synthAudio = SynthesizedAudioEngine(audioCoordinator: audio)
        let feedback = AlertFeedbackEngine(
            audioCoordinator: audio,
            synthesizedAudioEngine: synthAudio
        )
        let pip = PiPHUDCoordinator(audioCoordinator: audio)
        let wfEngine = WalkForwardEngine(databasePools: openedPools)

        let orch = SignalOrchestrator(
            marketDataStore: marketStore,
            shadowSignalStore: shadowStore,
            realLedgerStore: realLedger,
            demoLedgerStore: demoLedger,
            protocolConfigStore: cfgStore,
            bridgeController: bridge,
            frameParser: parser,
            socketActor: socket,
            historyPaginator: paginator,
            externalFeeds: feeds,
            healthMonitor: health,
            clockSync: clock,
            thermalMonitor: thermal,
            feedbackEngine: feedback,
            pipCoordinator: pip
        )

        self.marketDataStore = marketStore
        self.shadowSignalStore = shadowStore
        self.realLedgerStore = realLedger
        self.demoLedgerStore = demoLedger
        self.protocolConfigStore = cfgStore
        self.signingReminderScheduler = signingScheduler
        self.backupExportService = backupSvc

        self.frameParser = parser
        self.healthMonitor = health
        self.clockSync = clock
        self.socketActor = socket
        self.historyPaginator = paginator
        self.externalFeeds = feeds
        self.bridgeController = bridge

        self.thermalMonitor = thermal
        self.audioCoordinator = audio
        self.synthesizedAudioEngine = synthAudio
        self.feedbackEngine = feedback
        self.pipCoordinator = pip
        self.walkForwardEngine = wfEngine
        self.orchestrator = orch
    }

    public func performLaunchTasks() async {
        defer { isBootstrapping = false }

        await KairOSThemeManager.shared.loadPersistedTheme(from: marketDataStore)

        if let rawAudio = try? await marketDataStore.getMeta(.audioEnabled) {
            let enabled = (rawAudio != "0")
            feedbackEngine.audioEnabled = enabled
            synthesizedAudioEngine.audioEnabled = enabled
        }
        if let rawHaptics = try? await marketDataStore.getMeta(.hapticsEnabled) {
            feedbackEngine.hapticsEnabled = (rawHaptics != "0")
        }

        do {
            let acceptedVersion = try await marketDataStore.getMeta(.disclosureAcceptedVersion)
            self.hasAcceptedDisclosure = (acceptedVersion == FirstRunDisclosureView.currentDisclosureVersion)

            let config = try await protocolConfigStore.loadConfig()
            self.activeProtocolConfig = config
            if config.activeMirrorURL != bridgeController.currentURL {
                bridgeController.load(url: config.activeMirrorURL)
            }

            let pruned = try await marketDataStore.pruneExpiredCandles()
            self.prunedCandlesOnLaunch = pruned
            CrashAndErrorLogger.shared.log(.info, category: "Lifecycle", "Launch complete (pruned=\(pruned), host=\(config.activeMirrorHost))")
        } catch {
            self.hasAcceptedDisclosure = false
            CrashAndErrorLogger.shared.log(.error, category: "Lifecycle", "Launch task error: \(error.localizedDescription)")
        }

        await signingReminderScheduler.bootstrap()
        await orchestrator.start()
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
            self.hasAcceptedDisclosure = false
            CrashAndErrorLogger.shared.log(.error, category: "Lifecycle", "Failed saving disclosure acceptance: \(error.localizedDescription)")
        }
    }

    public func applyUpdatedProtocolConfig(_ config: ProtocolConfig) {
        let hostChanged = config.activeMirrorURL != activeProtocolConfig.activeMirrorURL
        self.activeProtocolConfig = config
        if hostChanged {
            bridgeController.load(url: config.activeMirrorURL)
        }
    }

    public func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            thermalMonitor.refresh()
            orchestrator.applyThermalPolicyUpdate()
            signingReminderScheduler.refreshCountdown()
            audioCoordinator.handleForegroundActive()
        case .inactive, .background:
            synthesizedAudioEngine.stopScannerLoop()
        @unknown default:
            synthesizedAudioEngine.stopScannerLoop()
        }
        orchestrator.handleScenePhase(phase)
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
            CrashAndErrorLogger.shared.log(.error, category: "Bootstrap", "Container init failed: \(error.localizedDescription)")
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
