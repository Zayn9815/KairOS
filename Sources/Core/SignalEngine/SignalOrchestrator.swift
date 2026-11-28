import Foundation
import Observation
import SwiftUI

/// Live per-symbol diagnostic snapshot surfaced across Split-Deck HUD, Scanner cards, and Popovers.
public struct PairLiveDiagnostics: Sendable, Equatable {
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let lastPrice: Double
    public let standardPayoutPct: Double
    public let turboPayoutPct: Double
    public let tickSource: TickSource
    public let recentCloses: [Double]
    public let regime: RegimeSnapshot?
    public let toxicReading: ToxicRadarReading?
    public let crowdTrapReading: CrowdTrapReading?
    public let latestCandidate: SignalCandidate?
    public let barsCollectedM1: Int
    public let barsCollectedM5: Int
    public let updatedAt: TimeInterval
}

/// Central `@MainActor @Observable` orchestration hub connecting passive Quotex telemetry,
/// clock sync, fail-closed health watchdog, `LiveMarketBuffer`, `HTFSynthesizer`,
/// KairOS v2 `QuantMathEngine` / `OrthogonalConfluenceEngine` / `SafeMarginTracker` /
/// `MultiPairRadarEngine`, anti-repaint `ArmingStateMachine`, shadow grading, isolated
/// Demo/Real `SessionRiskGuard`, PiP HUD, and Haptics/Voice feedback.
@MainActor
@Observable
public final class SignalOrchestrator {
    // MARK: - Observable UI State
    public private(set) var scanMode: ScanMode = .focus
    public private(set) var selectedPairs: [SelectedPairConfig] = []
    public private(set) var instrumentsBySymbol: [String: InstrumentInfo] = [:]
    public private(set) var activeChartSymbol: String = ""
    public private(set) var isDemoAccount: Bool = true
    public private(set) var liveBalance: Double = 0.0
    public private(set) var demoBalance: Double = 10_000.0
    public private(set) var healthState: TelemetryHealthState = .healthy
    public private(set) var clockSyncStatus: ClockSyncStatus = .unsynced(samplesCollected: 0)
    public private(set) var armingState: ArmingState = .idle
    public private(set) var riskState: SessionRiskState = .active(recommendedStakeFraction: 0.0)
    public private(set) var activeExpiryValidation: ExpiryValidationResult?
    public private(set) var activeNewsBlackout: MacroNewsEvent?
    public private(set) var candleCountdownSeconds: Int = 0
    public private(set) var isAccountSwitchPaused: Bool = false
    public private(set) var diagnosticsBySymbol: [String: PairLiveDiagnostics] = [:]
    public private(set) var latestConfirmedOrArmedSignal: SignalCandidate?
    public private(set) var stallReconnecting: Bool = false
    public private(set) var isAuthenticated: Bool = false

    // MARK: - KairOS v2 Observable Engine State (Consumed by Session 2 UI)
    public private(set) var sessionEpoch: UInt64 = 0
    public private(set) var lockedSignal: LockedSignal?
    public private(set) var lastConfluenceEvaluation: ConfluenceEvaluation?
    public private(set) var radarEntries: [PairRadarEntry] = []
    public private(set) var scanTimeframeSelection: ScanTimeframeSelection = .auto
    public private(set) var recoveryPolicy: RecoveryPolicy = .singleSniper
    public private(set) var minPayoutRatio: Double = BinaryExpiryCalculator.defaultMinPayoutRatio
    public private(set) var historyTargetBars: Int = 200
    public private(set) var scrollbackStatusMessage: String?
    public private(set) var lastDOMSnapshot: DOMStateSnapshot?
    public private(set) var wsRttMs: Double?
    public private(set) var tickLatencyMs: Double?
    public private(set) var serverClockOffsetMs: Double?

    // MARK: - KairOS v2.1 Persisted Preferences & Live History State
    public private(set) var fastStartMinBars: Int = 15
    public private(set) var autoScanEnabled: Bool = true
    public private(set) var voiceReadoutsEnabled: Bool = false
    public private(set) var isLoadingHistory: Bool = false
    public private(set) var activeBarCount: Int = 0
    public private(set) var historyProgressText: String = ""
    public private(set) var htfBiasByTimeframe: [Timeframe: TradeDirection?] = [:]

    // MARK: - Dependencies
    private let marketDataStore: MarketDataStore
    private let shadowSignalStore: ShadowSignalStore
    private let realLedgerStore: LedgerStore<RealMode>
    private let demoLedgerStore: LedgerStore<DemoMode>
    private let protocolConfigStore: ProtocolConfigStore
    private let bridgeController: QuotexBridgeController
    private let frameParser: QuotexFrameParser
    private let socketActor: QuotexSocketActor
    private let historyPaginator: DeepHistoryPaginator
    private let externalFeeds: ExternalFeedsClient
    private let healthMonitor: TelemetryHealthMonitor
    private let clockSync: ServerClockSync
    private var expiryCalculator: BinaryExpiryCalculator
    private let exposureGuard: ExposureCorrelationGuard
    private let armingFSM: ArmingStateMachine
    private let intrabarEvaluator: IntrabarEvaluator
    public let realRiskGuard: SessionRiskGuard<RealMode>
    public let demoRiskGuard: SessionRiskGuard<DemoMode>
    private let thermalMonitor: ThermalBudgetMonitor
    private let feedbackEngine: AlertFeedbackEngine
    private let pipCoordinator: PiPHUDCoordinator

    // KairOS v2 Subsystems
    public let liveMarketBuffer: LiveMarketBuffer
    public let htfSynthesizer: HTFSynthesizer
    public let safeMarginTracker: SafeMarginTracker
    public let multiPairRadar: MultiPairRadarEngine
    public let newsShockTracker: LiveNewsShockTracker

    // MARK: - Internal Runtime State
    private var activeConfig: ProtocolConfig = .default
    private var aggregators: [String: CandleAggregator] = [:]
    private var crowdCallRatioBySymbol: [String: Double] = [:]
    private var activeOpenTrades: [(orderID: String, symbol: String, direction: TradeDirection)] = []
    private var passiveUIExpiryBySymbol: [String: TimeInterval] = [:]
    private var passiveUIExpiryModeBySymbol: [String: ExpiryMode] = [:]
    private var passiveUIDurationBySymbol: [String: Int] = [:]
    private var lastSelectedTickMonotonic: Double = ServerClockSync.monotonicNowSeconds()
    private var lastSSID: String = ""
    @ObservationIgnored private var lastKnownServerNowEpoch: TimeInterval = Date().timeIntervalSince1970
    @ObservationIgnored private var lastHUDPushMonotonic: Double = 0.0
    @ObservationIgnored private var housekeepingTask: Task<Void, Never>?
    @ObservationIgnored private var activeScanTask: Task<Void, Never>?
    @ObservationIgnored private var historyLoadTask: Task<Void, Never>?
    @ObservationIgnored private var serialEventTailTask: Task<Void, Never>?

    private static let minHUDPushIntervalSec: Double = 0.25 // <= 4 Hz HUD throttle

    public init(
        marketDataStore: MarketDataStore,
        shadowSignalStore: ShadowSignalStore,
        realLedgerStore: LedgerStore<RealMode>,
        demoLedgerStore: LedgerStore<DemoMode>,
        protocolConfigStore: ProtocolConfigStore,
        bridgeController: QuotexBridgeController,
        frameParser: QuotexFrameParser,
        socketActor: QuotexSocketActor,
        historyPaginator: DeepHistoryPaginator,
        externalFeeds: ExternalFeedsClient,
        healthMonitor: TelemetryHealthMonitor,
        clockSync: ServerClockSync,
        thermalMonitor: ThermalBudgetMonitor,
        feedbackEngine: AlertFeedbackEngine,
        pipCoordinator: PiPHUDCoordinator,
        liveMarketBuffer: LiveMarketBuffer = LiveMarketBuffer(),
        htfSynthesizer: HTFSynthesizer = HTFSynthesizer(),
        safeMarginTracker: SafeMarginTracker = SafeMarginTracker(),
        multiPairRadar: MultiPairRadarEngine = MultiPairRadarEngine(),
        newsShockTracker: LiveNewsShockTracker = LiveNewsShockTracker()
    ) {
        self.marketDataStore = marketDataStore
        self.shadowSignalStore = shadowSignalStore
        self.realLedgerStore = realLedgerStore
        self.demoLedgerStore = demoLedgerStore
        self.protocolConfigStore = protocolConfigStore
        self.bridgeController = bridgeController
        self.frameParser = frameParser
        self.socketActor = socketActor
        self.historyPaginator = historyPaginator
        self.externalFeeds = externalFeeds
        self.healthMonitor = healthMonitor
        self.clockSync = clockSync
        self.expiryCalculator = BinaryExpiryCalculator()
        self.exposureGuard = ExposureCorrelationGuard()
        self.armingFSM = ArmingStateMachine()
        self.intrabarEvaluator = IntrabarEvaluator()
        self.realRiskGuard = SessionRiskGuard<RealMode>(ledgerStore: realLedgerStore)
        self.demoRiskGuard = SessionRiskGuard<DemoMode>(ledgerStore: demoLedgerStore)
        self.thermalMonitor = thermalMonitor
        self.feedbackEngine = feedbackEngine
        self.pipCoordinator = pipCoordinator
        self.liveMarketBuffer = liveMarketBuffer
        self.htfSynthesizer = htfSynthesizer
        self.safeMarginTracker = safeMarginTracker
        self.multiPairRadar = multiPairRadar
        self.newsShockTracker = newsShockTracker

        bridgeController.setPassiveEventHandler { [weak self] events in
            self?.handlePassiveEvents(events)
        }
    }

    // MARK: - Startup & Lifecycle

    public func start() async {
        await clockSync.startNetworkPathMonitoring()
        if let cfg = try? await protocolConfigStore.loadConfig() {
            self.activeConfig = cfg
            await frameParser.updateConfig(cfg)
        }
        if let mode = try? await marketDataStore.loadScanMode() {
            self.scanMode = mode
        }
        if let pairs = try? await marketDataStore.loadSelectedPairs() {
            self.selectedPairs = pairs
        }
        if let rawPolicy = try? await marketDataStore.getMeta(.recoveryPolicy),
           let policy = RecoveryPolicy(rawValue: rawPolicy)
        {
            self.recoveryPolicy = policy
        }
        if let rawMinPayout = try? await marketDataStore.getMeta(.minPayoutRatio),
           let ratio = Double(rawMinPayout), ratio.isFinite
        {
            self.minPayoutRatio = min(
                BinaryExpiryCalculator.minPayoutRatioRange.upperBound,
                max(BinaryExpiryCalculator.minPayoutRatioRange.lowerBound, ratio)
            )
            self.expiryCalculator = BinaryExpiryCalculator(minPayoutRatio: self.minPayoutRatio)
        }
        if let rawTarget = try? await marketDataStore.getMeta(.historyTargetBars),
           let target = Int(rawTarget), target >= 60, target <= 500
        {
            self.historyTargetBars = target
        }
        if let rawFastStart = try? await marketDataStore.getMeta(.fastStartMinBars),
           let bars = Int(rawFastStart)
        {
            self.fastStartMinBars = max(10, min(20, bars))
        }
        if let rawAutoScan = try? await marketDataStore.getMeta(.autoScanEnabled) {
            self.autoScanEnabled = (rawAutoScan != "0" && rawAutoScan.lowercased() != "false")
        }
        if let rawVoice = try? await marketDataStore.getMeta(.voiceReadoutsEnabled) {
            self.voiceReadoutsEnabled = (rawVoice == "1" || rawVoice.lowercased() == "true")
        }
        feedbackEngine.voiceReadoutsEnabled = self.voiceReadoutsEnabled

        try? await demoRiskGuard.hydrate()
        try? await realRiskGuard.hydrate()
        try? await demoRiskGuard.setRecoveryPolicy(recoveryPolicy)
        try? await realRiskGuard.setRecoveryPolicy(recoveryPolicy)

        await externalFeeds.setReferenceTickHandler { [weak self] tick in
            Task { @MainActor [weak self] in
                self?.handlePassiveEvents([.tick(tick)])
            }
        }
        await externalFeeds.refreshMacroNewsIfNeeded()
        await rebuildActiveAggregators()
        await refreshRiskState()
        startHousekeepingLoop()
        CrashAndErrorLogger.shared.log(.info, category: "Orchestrator", "SignalOrchestrator v2.1 started (mode=\(scanMode.rawValue), policy=\(recoveryPolicy.rawValue), fastStart=\(fastStartMinBars), autoScan=\(autoScanEnabled))")
    }

    public func stop() {
        housekeepingTask?.cancel()
        housekeepingTask = nil
        activeScanTask?.cancel()
        activeScanTask = nil
        historyLoadTask?.cancel()
        historyLoadTask = nil
        serialEventTailTask?.cancel()
        serialEventTailTask = nil
        isLoadingHistory = false
        feedbackEngine.triggerScanStopped()
        feedbackEngine.shutdown()
        bridgeController.cancelActiveHistoryPagination()
        bridgeController.stopAutoScrollback()
        let sync = clockSync
        Task { await sync.stopNetworkPathMonitoring() }
    }

    public func reloadConfig(_ config: ProtocolConfig) async {
        self.activeConfig = config
        await frameParser.updateConfig(config)
        let newState = await armingFSM.onTimeframeOrEntryModeChanged()
        self.armingState = newState
        if scanMode == .focus {
            await socketActor.enforceFocusModeIdle()
        }
        pushHUDModelToPiP(force: true)
    }

    public func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            Task {
                await socketActor.disconnectForForegroundActive()
                await clockSync.resetForNetworkChange()
                await externalFeeds.refreshMacroNewsIfNeeded()
                await onHousekeepingTick()
            }
        case .background:
            Task {
                await socketActor.scheduleBackgroundHandoff(
                    ssid: lastSSID,
                    host: activeConfig.activeMirrorHost,
                    enabledByUser: activeConfig.enableExperimentalBackgroundRelay
                )
            }
        default:
            break
        }
    }

    public func applyThermalPolicyUpdate() {
        let policy = thermalMonitor.policy
        pipCoordinator.applyThermalTier(policy.state)
        if policy.state == .critical {
            Task { await externalFeeds.disconnectAllStreams() }
        }
        Task { await rebuildActiveAggregators() }
    }

    // MARK: - KairOS v2.1 Settings & Manual Actions

    public func setScanTimeframeSelection(_ selection: ScanTimeframeSelection) async {
        self.scanTimeframeSelection = selection
        advanceSessionEpoch(for: activeChartSymbol)
        if !activeChartSymbol.isEmpty {
            let sym = activeChartSymbol
            let tf = resolveActiveScanTimeframe(for: sym)
            launchInstantHistoryPipeline(symbol: sym, timeframe: tf, capturedEpoch: sessionEpoch, forceActiveLoad: false)
        }
        pushHUDModelToPiP(force: true)
    }

    public func setFastStartMinBars(_ bars: Int) async {
        let clamped = max(10, min(20, bars))
        self.fastStartMinBars = clamped
        try? await marketDataStore.setMeta(.fastStartMinBars, value: String(clamped))
        await refreshRadarSnapshot()
        if autoScanEnabled && lockedSignal == nil && activeBarCount >= clamped && !activeChartSymbol.isEmpty {
            await triggerAutoScanIfReady(symbol: activeChartSymbol, capturedEpoch: sessionEpoch)
        }
    }

    public func setAutoScanEnabled(_ enabled: Bool) async {
        self.autoScanEnabled = enabled
        try? await marketDataStore.setMeta(.autoScanEnabled, value: enabled ? "1" : "0")
        if enabled && lockedSignal == nil && activeBarCount >= fastStartMinBars && !activeChartSymbol.isEmpty {
            await triggerAutoScanIfReady(symbol: activeChartSymbol, capturedEpoch: sessionEpoch)
        }
    }

    public func setVoiceReadoutsEnabled(_ enabled: Bool) async {
        self.voiceReadoutsEnabled = enabled
        feedbackEngine.voiceReadoutsEnabled = enabled
        try? await marketDataStore.setMeta(.voiceReadoutsEnabled, value: enabled ? "1" : "0")
    }

    public func setRecoveryPolicy(_ policy: RecoveryPolicy) async {
        self.recoveryPolicy = policy
        try? await marketDataStore.setMeta(.recoveryPolicy, value: policy.rawValue)
        try? await demoRiskGuard.setRecoveryPolicy(policy)
        try? await realRiskGuard.setRecoveryPolicy(policy)
        await refreshRiskState()
    }

    public func setMinPayoutRatio(_ ratio: Double) async {
        let clamped = min(
            BinaryExpiryCalculator.minPayoutRatioRange.upperBound,
            max(BinaryExpiryCalculator.minPayoutRatioRange.lowerBound, ratio)
        )
        self.minPayoutRatio = clamped
        self.expiryCalculator = BinaryExpiryCalculator(minPayoutRatio: clamped)
        try? await marketDataStore.setMeta(.minPayoutRatio, value: String(format: "%.3f", clamped))
    }

    public func setHistoryTargetBars(_ target: Int) async {
        let clamped = max(60, min(500, target))
        self.historyTargetBars = clamped
        try? await marketDataStore.setMeta(.historyTargetBars, value: String(clamped))
    }

    /// 1-tap manual history backfill trigger: runs SQLite hydration, Live external backfill,
    /// stealth read-only active `history/load` pagination, and conditional DOM scrollback fallback.
    public func triggerManualHistoryLoad() {
        let symbol = activeChartSymbol
        guard !symbol.isEmpty else {
            historyProgressText = "Open a chart first"
            return
        }
        let tf = resolveActiveScanTimeframe(for: symbol)
        launchInstantHistoryPipeline(
            symbol: symbol,
            timeframe: tf,
            capturedEpoch: sessionEpoch,
            forceActiveLoad: true
        )
    }

    public func stopHistoryLoad() {
        historyLoadTask?.cancel()
        historyLoadTask = nil
        bridgeController.cancelActiveHistoryPagination()
        bridgeController.stopAutoScrollback()
        isLoadingHistory = false
        historyProgressText = activeBarCount > 0 ? "\(activeBarCount) bars loaded" : ""
        pushHUDModelToPiP(force: true)
    }

    public func requestAutoScrollback() {
        triggerManualHistoryLoad()
    }

    public func stopAutoScrollback() {
        stopHistoryLoad()
    }

    /// Returns a human-readable MM:SS or NNs countdown anchored to `sig.targetExpiryEpochSec`
    /// when a signal is locked, or to the active timeframe's next candle close when unlocked.
    public func formattedExpiryCountdown(for signal: LockedSignal?, serverNow: TimeInterval? = nil) -> String {
        let now = serverNow ?? lastKnownServerNowEpoch
        let remainingSec: Int
        if let sig = signal {
            remainingSec = max(0, Int(ceil(sig.targetExpiryEpochSec - now)))
        } else {
            let tfSec = Double(resolveActiveScanTimeframe(for: activeChartSymbol).rawValue)
            let safeTF = max(5.0, tfSec)
            let rem = safeTF - now.truncatingRemainder(dividingBy: safeTF)
            remainingSec = max(0, min(Int(safeTF), Int(ceil(rem))))
        }
        if remainingSec >= 60 {
            let mins = remainingSec / 60
            let secs = remainingSec % 60
            return String(format: "%d:%02d", mins, secs)
        }
        return String(format: "%02ds", remainingSec)
    }

    /// Explicit user Reset tap: clears the active locked signal and returns FSM to `.idle`.
    public func resetLockedSignal() async {
        activeScanTask?.cancel()
        activeScanTask = nil
        if let locked = lockedSignal {
            await safeMarginTracker.clear(key: locked.key)
        }
        self.lockedSignal = nil
        self.latestConfirmedOrArmedSignal = nil
        self.armingState = await armingFSM.resetActiveLock()
        pushHUDModelToPiP(force: true)
    }

    /// Explicit user Scan action on the active chart symbol.
    public func triggerManualScan() async {
        let symbol = activeChartSymbol
        guard !symbol.isEmpty, let inst = instrumentsBySymbol[symbol] else {
            self.armingState = await armingFSM.setNoSignalFound(.other("Open any Quotex chart to scan"))
            feedbackEngine.triggerNoSignalFound()
            pushHUDModelToPiP(force: true)
            return
        }
        feedbackEngine.triggerScanStarted()
        let tf = resolveActiveScanTimeframe(for: symbol)
        let key = InstrumentKey(symbol: symbol, timeframe: tf, marketKind: inst.marketKind)
        var bars = await liveMarketBuffer.closedCandles(for: key)
        if bars.isEmpty, let agg = aggregators[symbol] {
            bars = await agg.closedCandles(for: tf)
        }
        if bars.isEmpty, let hydrated = try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: tf, limit: 300) {
            bars = hydrated
        }
        guard let lastBar = bars.last else {
            self.armingState = await armingFSM.setLoadingHistory(loaded: bars.count, target: historyTargetBars)
            feedbackEngine.triggerScanStopped()
            pushHUDModelToPiP(force: true)
            return
        }
        await runEpochFencedScan(
            symbol: symbol,
            timeframe: tf,
            bar: lastBar,
            instrument: inst,
            tickSource: diagnosticsBySymbol[symbol]?.tickSource ?? .sniffer,
            capturedEpoch: sessionEpoch
        )
    }

    // MARK: - User Scan Selection & Legacy Settings Actions

    public func setScanMode(_ mode: ScanMode) async {
        self.scanMode = mode
        try? await marketDataStore.saveScanMode(mode)
        if mode == .focus {
            await socketActor.enforceFocusModeIdle()
        }
        advanceSessionEpoch(for: activeChartSymbol)
        await rebuildActiveAggregators()
        pushHUDModelToPiP(force: true)
    }

    public func toggleScanPair(instrument: InstrumentInfo) async {
        if let existingIdx = selectedPairs.firstIndex(where: { $0.symbol == instrument.symbol }) {
            let removed = selectedPairs.remove(at: existingIdx)
            try? await marketDataStore.removeSelectedPair(symbol: removed.symbol)
            await pruneSymbolState(removed.symbol)
        } else {
            guard selectedPairs.count < MarketDataStore.maxPinnedWatchlistPairs else { return }
            let config = SelectedPairConfig(
                symbol: instrument.symbol,
                displayName: instrument.displayName,
                marketKind: instrument.marketKind,
                sortOrder: selectedPairs.count,
                enabledTimeframes: SelectedPairConfig.defaultEnabledTimeframes,
                entryModeByTimeframe: [:]
            )
            try? await marketDataStore.saveSelectedPair(config)
            selectedPairs.append(config)
        }
        self.armingState = await armingFSM.onSelectedPairChanged()
        await rebuildActiveAggregators()
        pushHUDModelToPiP(force: true)
    }

    public func updatePairTimeframes(symbol: String, timeframes: Set<Timeframe>) async {
        let safeTFs = timeframes.isEmpty ? Set([Timeframe.m1]) : timeframes
        guard let idx = selectedPairs.firstIndex(where: { $0.symbol == symbol }) else { return }
        selectedPairs[idx].enabledTimeframes = safeTFs
        try? await marketDataStore.saveSelectedPair(selectedPairs[idx])
        if let agg = aggregators[symbol] {
            await agg.updateEnabledTimeframes(safeTFs)
        }
        self.armingState = await armingFSM.onTimeframeOrEntryModeChanged()
        await historyPaginator.warmStartPairIfNeeded(
            symbol: symbol,
            enabledTimeframes: safeTFs,
            allowOutboundHistoryRequests: activeConfig.enableExperimentalMarketDataSubscriptions
        )
    }

    public func updatePairEntryMode(symbol: String, timeframe: Timeframe, mode: EntryMode) async {
        guard mode.isAllowed(for: timeframe) else { return }
        guard let idx = selectedPairs.firstIndex(where: { $0.symbol == symbol }) else { return }
        selectedPairs[idx].entryModeByTimeframe[timeframe] = mode
        try? await marketDataStore.saveSelectedPair(selectedPairs[idx])
        self.armingState = await armingFSM.onTimeframeOrEntryModeChanged()
    }

    public func reorderSelectedPairs(fromOffsets: IndexSet, toOffset: Int) async {
        var reordered = selectedPairs
        reordered.move(fromOffsets: fromOffsets, toOffset: toOffset)
        for i in reordered.indices {
            reordered[i].sortOrder = i
        }
        selectedPairs = reordered
        try? await marketDataStore.reorderSelectedPairs(reordered.map(\.symbol))
    }

    public func switchChartToAsset(symbol: String) async {
        let displayName = instrumentsBySymbol[symbol]?.displayName ?? symbol
        _ = await bridgeController.switchDisplayedAsset(
            displayName: displayName,
            symbol: symbol,
            config: activeConfig
        )
    }

    public func resetDemoSandbox() async throws {
        try await demoLedgerStore.resetDemoSandbox()
        try await demoRiskGuard.hydrate()
        try await demoRiskGuard.setRecoveryPolicy(recoveryPolicy)
        await refreshRiskState()
    }

    public func refreshMacroNewsNow() async {
        await externalFeeds.refreshMacroNewsIfNeeded(nowEpoch: Date().timeIntervalSince1970 + 7200)
    }

    // MARK: - Serialized Event Queue

    private func enqueueSerializedWork(_ work: @escaping @MainActor () async -> Void) {
        let previous = serialEventTailTask
        serialEventTailTask = Task { @MainActor in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            await work()
        }
    }

    // MARK: - Passive Event Pipeline

    public func handlePassiveEvents(_ events: [QXPassiveEvent]) {
        for event in events {
            switch event {
            case .authenticated(let ssid, let isDemo):
                self.isAuthenticated = true
                if !ssid.isEmpty { self.lastSSID = ssid }
                handleAccountModeUpdate(isDemo: isDemo)
                let mono = ServerClockSync.monotonicNowSeconds()
                Task { await healthMonitor.recordAuthenticated(at: mono) }

            case .authRejected:
                self.isAuthenticated = false

            case .balanceUpdated(let live, let demo, let isDemoActive):
                self.liveBalance = live
                self.demoBalance = demo
                handleAccountModeUpdate(isDemo: isDemoActive)
                enqueueSerializedWork { [weak self] in
                    guard let self else { return }
                    if live > 0 { try? await self.realRiskGuard.syncAccountBalance(live) }
                    if demo > 0 { try? await self.demoRiskGuard.syncAccountBalance(demo) }
                    await self.refreshRiskState()
                }

            case .instrumentsList(let list):
                let mono = ServerClockSync.monotonicNowSeconds()
                for item in list {
                    instrumentsBySymbol[item.symbol] = item
                }
                Task {
                    await healthMonitor.recordValidInstrumentsList(at: mono)
                    self.healthState = await healthMonitor.currentState()
                    for item in list where isSymbolActivelyScanned(item.symbol) {
                        try? await marketDataStore.recordPayoutCapture(item)
                    }
                    await refreshRadarSnapshot()
                }

            case .activeChartSymbolChanged(let symbol):
                if activeChartSymbol != symbol && !symbol.isEmpty {
                    let oldSymbol = activeChartSymbol
                    activeChartSymbol = symbol
                    advanceSessionEpoch(for: symbol)
                    let capturedEpoch = sessionEpoch
                    bridgeController.resetHistoryProgress()
                    let tf = resolveActiveScanTimeframe(for: symbol)
                    Task {
                        if !oldSymbol.isEmpty && !isSymbolActivelyScanned(oldSymbol) {
                            await pruneSymbolState(oldSymbol)
                        }
                        await rebuildActiveAggregators()
                        self.launchInstantHistoryPipeline(
                            symbol: symbol,
                            timeframe: tf,
                            capturedEpoch: capturedEpoch,
                            forceActiveLoad: false
                        )
                        pushHUDModelToPiP(force: true)
                    }
                }

            case .uiSettingsApplied(let symbol, let expiryTS, let expiryMode, let durationSeconds):
                if expiryTS > 0 {
                    passiveUIExpiryBySymbol[symbol] = expiryTS
                }
                passiveUIExpiryModeBySymbol[symbol] = expiryMode
                if let dur = durationSeconds, dur > 0 {
                    passiveUIDurationBySymbol[symbol] = dur
                }

            case .depthSentimentUpdated(let symbol, let callRatio):
                crowdCallRatioBySymbol[symbol] = callRatio
                if activeChartSymbol.isEmpty {
                    activeChartSymbol = symbol
                    advanceSessionEpoch(for: symbol)
                    let capturedEpoch = sessionEpoch
                    let tf = resolveActiveScanTimeframe(for: symbol)
                    Task {
                        await rebuildActiveAggregators()
                        self.launchInstantHistoryPipeline(
                            symbol: symbol,
                            timeframe: tf,
                            capturedEpoch: capturedEpoch,
                            forceActiveLoad: false
                        )
                    }
                }

            case .tick(let tick):
                ingestTick(tick)

            case .historyChunk(let symbol, let timeframe, _, let bars):
                let capturedEpoch = sessionEpoch
                let marketKind = instrumentsBySymbol[symbol]?.marketKind
                    ?? (symbol.lowercased().contains("_otc") ? .otc : .live)
                Task {
                    try? await historyPaginator.ingestPassiveHistoryChunk(symbol: symbol, timeframe: timeframe, bars: bars)
                    let stored = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: timeframe, limit: 500)) ?? bars
                    let key = InstrumentKey(symbol: symbol, timeframe: timeframe, marketKind: marketKind)
                    await liveMarketBuffer.seedHistory(key: key, bars: stored, epoch: nil)
                    if let agg = aggregators[symbol] {
                        await agg.seedHistory(timeframe: timeframe, bars: stored)
                    }
                    if symbol == self.activeChartSymbol && capturedEpoch == self.sessionEpoch {
                        await self.refreshActiveHistoryCounters(for: symbol, timeframe: timeframe, marketKind: marketKind)
                        await self.pushHistoryProgressToBridge(for: symbol)
                        // Kill Auto-Scrollback Catch-22: seamlessly scan once fastStartMinBars is reached
                        // without calling advanceSessionEpoch or clearing any unexpired lock.
                        if self.autoScanEnabled && self.lockedSignal == nil && self.activeBarCount >= self.fastStartMinBars {
                            switch self.armingState {
                            case .idle, .loadingHistory, .autoScrolling, .manualScrollRequired, .scanning:
                                await self.triggerAutoScanIfReady(symbol: symbol, capturedEpoch: capturedEpoch)
                            default:
                                break
                            }
                        }
                    }
                }

            case .orderOpened(let orderID, let symbol, let direction, let stake, let openTime, let expiryTime, let isDemo):
                activeOpenTrades.removeAll { $0.orderID == orderID }
                activeOpenTrades.append((orderID, symbol, direction))
                enqueueSerializedWork { [weak self] in
                    guard let self else { return }
                    let serverNow = await self.clockSync.currentServerTime()
                    if isDemo {
                        try? await self.demoLedgerStore.recordPassiveFill(
                            orderID: orderID, symbol: symbol, direction: direction,
                            stake: stake, openTime: openTime, expiryTime: expiryTime
                        )
                        _ = try? await self.demoRiskGuard.onPassiveOrderOpened(
                            symbol: symbol, stake: stake, equity: self.demoBalance, nowServerEpoch: serverNow
                        )
                    } else {
                        try? await self.realLedgerStore.recordPassiveFill(
                            orderID: orderID, symbol: symbol, direction: direction,
                            stake: stake, openTime: openTime, expiryTime: expiryTime
                        )
                        _ = try? await self.realRiskGuard.onPassiveOrderOpened(
                            symbol: symbol, stake: stake, equity: self.liveBalance, nowServerEpoch: serverNow
                        )
                    }
                    await self.refreshRiskState()
                }

            case .orderClosed(let orderID, let profit, let isWin, let isDemo):
                let closedSymbol = activeOpenTrades.first(where: { $0.orderID == orderID })?.symbol ?? activeChartSymbol
                activeOpenTrades.removeAll { $0.orderID == orderID }
                enqueueSerializedWork { [weak self] in
                    guard let self else { return }
                    let serverNow = await self.clockSync.currentServerTime()
                    if isDemo {
                        try? await self.demoLedgerStore.settlePassiveFill(orderID: orderID, profit: profit, isWin: isWin)
                        _ = try? await self.demoRiskGuard.onPassiveOrderClosed(
                            symbol: closedSymbol, profit: profit, isWin: isWin, equity: self.demoBalance, nowServerEpoch: serverNow
                        )
                    } else {
                        try? await self.realLedgerStore.settlePassiveFill(orderID: orderID, profit: profit, isWin: isWin)
                        _ = try? await self.realRiskGuard.onPassiveOrderClosed(
                            symbol: closedSymbol, profit: profit, isWin: isWin, equity: self.liveBalance, nowServerEpoch: serverNow
                        )
                    }
                    await self.refreshRiskState()
                }

            case .engineIOPong(let rtt):
                Task {
                    await clockSync.ingestPingRTT(rtt)
                    self.wsRttMs = await clockSync.wsRttMs()
                }

            case .domState(let snapshot):
                self.lastDOMSnapshot = snapshot
                let targetSym = snapshot.symbol ?? activeChartSymbol
                if !targetSym.isEmpty {
                    if let ratio = snapshot.crowdCallRatio {
                        crowdCallRatioBySymbol[targetSym] = ratio
                    }
                    if let mode = snapshot.expiryMode {
                        passiveUIExpiryModeBySymbol[targetSym] = mode
                    }
                    if let dur = snapshot.durationSec, dur > 0 {
                        passiveUIDurationBySymbol[targetSym] = dur
                    }
                }

            case .scrollbackStatus(let status, let detail):
                self.scrollbackStatusMessage = detail?.isEmpty == false ? "\(status): \(detail!)" : status
                Task {
                    let loaded = max(self.activeBarCount, diagnosticsBySymbol[activeChartSymbol]?.barsCollectedM1 ?? 0)
                    if status == "running" || status == "progress" {
                        self.isLoadingHistory = true
                        self.historyProgressText = "Scrolling chart (\(loaded)/\(historyTargetBars))"
                        if self.lockedSignal == nil {
                            self.armingState = await armingFSM.setAutoScrolling(attempt: 1)
                        }
                    } else if status == "manual_required" {
                        self.isLoadingHistory = false
                        self.historyProgressText = "\(loaded)/\(historyTargetBars) bars"
                        if self.lockedSignal == nil && loaded < fastStartMinBars {
                            self.armingState = await armingFSM.setManualScrollRequired(loaded: loaded, target: historyTargetBars)
                        }
                    } else if status == "completed" {
                        self.isLoadingHistory = false
                        self.historyProgressText = "\(loaded) bars loaded"
                        if self.lockedSignal == nil {
                            self.armingState = await armingFSM.setScanning(phase: .evaluatingQuant)
                        }
                    }
                    pushHUDModelToPiP(force: true)
                }

            case .parseAnomaly(let eventName, let detail):
                Task {
                    if eventName.lowercased().contains("instruments") {
                        await healthMonitor.recordInstrumentsSchemaFailure(detail)
                    } else if eventName.lowercased().contains("order") {
                        await healthMonitor.recordOrderTelemetryFailure(detail, isDemo: isDemoAccount)
                    }
                    self.healthState = await healthMonitor.currentState()
                    if case .signalsDisabled(let reason) = self.healthState {
                        feedbackEngine.triggerToxicOrHealthWarning(reason: reason)
                    }
                    await refreshRiskState()
                    pushHUDModelToPiP(force: true)
                }
            }
        }
    }

    // MARK: - Epoch Fencing & Context Switching

    private func advanceSessionEpoch(for newSymbol: String) {
        sessionEpoch &+= 1
        let epoch = sessionEpoch
        activeScanTask?.cancel()
        activeScanTask = nil
        historyLoadTask?.cancel()
        historyLoadTask = nil
        bridgeController.cancelActiveHistoryPagination()
        bridgeController.stopAutoScrollback()
        isLoadingHistory = false
        activeBarCount = 0
        historyProgressText = ""
        htfBiasByTimeframe = [:]
        lockedSignal = nil
        latestConfirmedOrArmedSignal = nil
        lastConfluenceEvaluation = nil

        let buf = liveMarketBuffer
        let tracker = safeMarginTracker
        let fsm = armingFSM
        Task {
            await buf.switchContext(to: newSymbol, epoch: epoch)
            await tracker.switchEpoch(epoch)
            self.armingState = await fsm.switchEpoch(epoch)
        }
    }

    private func pruneSymbolState(_ symbol: String) async {
        aggregators.removeValue(forKey: symbol)
        diagnosticsBySymbol.removeValue(forKey: symbol)
        crowdCallRatioBySymbol.removeValue(forKey: symbol)
        passiveUIExpiryBySymbol.removeValue(forKey: symbol)
        passiveUIExpiryModeBySymbol.removeValue(forKey: symbol)
        passiveUIDurationBySymbol.removeValue(forKey: symbol)
        await intrabarEvaluator.reset(symbol: symbol)
        await liveMarketBuffer.pruneSymbol(symbol)
        await clockSync.pruneSymbol(symbol)
        await newsShockTracker.pruneSymbol(symbol)
        await multiPairRadar.pruneSymbol(symbol)
    }

    // MARK: - 4-Step Instant Pair Open / History Loader Pipeline

    private func launchInstantHistoryPipeline(
        symbol: String,
        timeframe: Timeframe,
        capturedEpoch: UInt64,
        forceActiveLoad: Bool
    ) {
        historyLoadTask?.cancel()
        historyLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.hydrateAndLoadHistoryForActivePair(
                symbol: symbol,
                timeframe: timeframe,
                capturedEpoch: capturedEpoch,
                forceActiveLoad: forceActiveLoad
            )
        }
    }

    private func hydrateAndLoadHistoryForActivePair(
        symbol: String,
        timeframe: Timeframe,
        capturedEpoch: UInt64,
        forceActiveLoad: Bool
    ) async {
        guard !symbol.isEmpty, capturedEpoch == sessionEpoch, symbol == activeChartSymbol else { return }

        let marketKind = instrumentsBySymbol[symbol]?.marketKind
            ?? (symbol.lowercased().contains("_otc") ? .otc : .live)
        let primaryKey = InstrumentKey(symbol: symbol, timeframe: timeframe, marketKind: marketKind)

        // Step 1: Immediate SQLite hydration into LiveMarketBuffer + Aggregator
        var seedTFs: Set<Timeframe> = [timeframe, .m1, .m5, .m30]
        if let pairCfg = selectedPairs.first(where: { $0.symbol == symbol }) {
            seedTFs.formUnion(pairCfg.enabledTimeframes)
        }
        for tf in seedTFs {
            if let hist = try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: tf, limit: 500),
               !hist.isEmpty
            {
                let key = InstrumentKey(symbol: symbol, timeframe: tf, marketKind: marketKind)
                await liveMarketBuffer.seedHistory(key: key, bars: hist, epoch: nil)
                if let agg = aggregators[symbol] {
                    await agg.seedHistory(timeframe: tf, bars: hist)
                }
            }
        }
        guard !Task.isCancelled, capturedEpoch == sessionEpoch, symbol == activeChartSymbol else { return }
        await refreshActiveHistoryCounters(for: symbol, timeframe: timeframe, marketKind: marketKind)
        await pushHistoryProgressToBridge(for: symbol)

        // Immediately trigger fast-start scan if SQLite hydration already met fastStartMinBars
        if (autoScanEnabled || forceActiveLoad) && lockedSignal == nil && activeBarCount >= fastStartMinBars {
            await triggerAutoScanIfReady(symbol: symbol, capturedEpoch: capturedEpoch)
        }

        let target = historyTargetBars
        if activeBarCount >= target && !forceActiveLoad {
            isLoadingHistory = false
            historyProgressText = "\(activeBarCount) bars ready"
            return
        }

        isLoadingHistory = true
        historyProgressText = "Loading \(activeBarCount)/\(target)..."
        if lockedSignal == nil && activeBarCount < fastStartMinBars {
            self.armingState = await armingFSM.setLoadingHistory(loaded: activeBarCount, target: target)
        }
        pushHUDModelToPiP(force: false)

        defer {
            if capturedEpoch == self.sessionEpoch && symbol == self.activeChartSymbol {
                self.isLoadingHistory = false
                if self.activeBarCount > 0 {
                    self.historyProgressText = self.activeBarCount >= target
                        ? "\(self.activeBarCount) bars ready"
                        : "\(self.activeBarCount)/\(target) bars"
                }
            }
        }

        let barsBeforeActiveLoad = activeBarCount
        let oldestBeforeActiveLoad = await liveMarketBuffer.oldestCandleTimestamp(for: primaryKey)

        // Step 2 (Live pairs only — Hard OTC Firewall): parallel external REST/WS backfill
        var externalBackfillTask: Task<[ClosedCandle], Never>?
        if marketKind == .live && !symbol.lowercased().contains("_otc") && activeBarCount < target {
            let feeds = externalFeeds
            externalBackfillTask = Task {
                await feeds.fetchLiveHistoryBackfill(
                    symbol: symbol,
                    marketKind: .live,
                    timeframe: timeframe,
                    limit: min(200, target)
                )
            }
        }

        // Step 3: Stealth read-only active `history/load` pagination via dual-world cryptographic nonce bridge
        let activeLoadStartMono = ServerClockSync.monotonicNowSeconds()
        let activeBarsReceived = await bridgeController.requestActiveHistoryPagination(
            asset: symbol,
            period: timeframe.rawValue,
            targetBars: target,
            initialAnchorTime: oldestBeforeActiveLoad
        )

        // Collect Step 2 external Live backfill if it ran
        if let extTask = externalBackfillTask {
            let extBars = await extTask.value
            if !extBars.isEmpty && !Task.isCancelled && capturedEpoch == sessionEpoch {
                try? await marketDataStore.upsertCandles(extBars)
                let merged = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: timeframe, limit: 500)) ?? extBars
                await liveMarketBuffer.seedHistory(key: primaryKey, bars: merged, epoch: nil)
                if let agg = aggregators[symbol] {
                    await agg.seedHistory(timeframe: timeframe, bars: merged)
                }
            }
        }

        guard !Task.isCancelled, capturedEpoch == sessionEpoch, symbol == activeChartSymbol else { return }
        await refreshActiveHistoryCounters(for: symbol, timeframe: timeframe, marketKind: marketKind)
        await pushHistoryProgressToBridge(for: symbol)

        // Step 4: DOM scrollback STRICTLY as fallback ONLY if active history/load returned 0 bars
        // (or timed out >= 3.0s without progress) AND activeBarCount < target
        let activeLoadElapsed = ServerClockSync.monotonicNowSeconds() - activeLoadStartMono
        let madeProgress = (activeBarsReceived > 0) || (activeBarCount > barsBeforeActiveLoad)
        if !madeProgress && activeBarCount < target && (activeBarsReceived == 0 || activeLoadElapsed >= 3.0) {
            historyProgressText = "Chart scrollback (\(activeBarCount)/\(target))..."
            bridgeController.startAutoScrollback(targetBars: target, initialLoadedBars: activeBarCount)
        }

        // Run scan automatically if threshold reached and no unexpired lock exists
        if (autoScanEnabled || forceActiveLoad) && lockedSignal == nil && activeBarCount >= fastStartMinBars {
            await triggerAutoScanIfReady(symbol: symbol, capturedEpoch: capturedEpoch)
        }
        await refreshRadarSnapshot()
    }

    private func refreshActiveHistoryCounters(
        for symbol: String,
        timeframe: Timeframe,
        marketKind: MarketKind
    ) async {
        let primaryKey = InstrumentKey(symbol: symbol, timeframe: timeframe, marketKind: marketKind)
        let m1Key = InstrumentKey(symbol: symbol, timeframe: .m1, marketKind: marketKind)
        let m5Key = InstrumentKey(symbol: symbol, timeframe: .m5, marketKind: marketKind)
        let primaryBars = await liveMarketBuffer.closedCandles(for: primaryKey)
        let m1Bars = (timeframe == .m1) ? primaryBars : await liveMarketBuffer.closedCandles(for: m1Key)
        let m5Count = await liveMarketBuffer.candleCount(for: m5Key)

        if symbol == activeChartSymbol {
            self.activeBarCount = primaryBars.count
            if !isLoadingHistory && primaryBars.count > 0 {
                self.historyProgressText = primaryBars.count >= historyTargetBars
                    ? "\(primaryBars.count) bars ready"
                    : "\(primaryBars.count)/\(historyTargetBars) bars"
            }
            let serverNow = (await clockSync.currentServerTime()) ?? lastKnownServerNowEpoch
            let hydrated5m = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: .m5, limit: 300)) ?? []
            let hydrated30m = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: .m30, limit: 300)) ?? []
            let htfBundle = htfSynthesizer.synthesizeStandardHTFs(
                symbol: symbol,
                m1Bars: m1Bars,
                hydratedByTimeframe: [.m5: hydrated5m, .m30: hydrated30m],
                serverNow: serverNow,
                sessionEpoch: sessionEpoch
            )
            self.htfBiasByTimeframe = Self.computeHTFBias(
                from: htfBundle,
                primaryTF: timeframe,
                primaryCandles: primaryBars
            )
        }

        if let existing = diagnosticsBySymbol[symbol] {
            diagnosticsBySymbol[symbol] = PairLiveDiagnostics(
                symbol: existing.symbol,
                displayName: existing.displayName,
                marketKind: existing.marketKind,
                lastPrice: existing.lastPrice,
                standardPayoutPct: existing.standardPayoutPct,
                turboPayoutPct: existing.turboPayoutPct,
                tickSource: existing.tickSource,
                recentCloses: existing.recentCloses,
                regime: existing.regime,
                toxicReading: existing.toxicReading,
                crowdTrapReading: existing.crowdTrapReading,
                latestCandidate: existing.latestCandidate,
                barsCollectedM1: m1Bars.count,
                barsCollectedM5: m5Count,
                updatedAt: existing.updatedAt
            )
        } else if let inst = instrumentsBySymbol[symbol], let lastBar = primaryBars.last {
            diagnosticsBySymbol[symbol] = PairLiveDiagnostics(
                symbol: symbol,
                displayName: inst.displayName,
                marketKind: inst.marketKind,
                lastPrice: lastBar.close,
                standardPayoutPct: inst.standardPayoutPct,
                turboPayoutPct: inst.turboPayoutPct,
                tickSource: .sniffer,
                recentCloses: primaryBars.suffix(48).map(\.close),
                regime: nil,
                toxicReading: nil,
                crowdTrapReading: nil,
                latestCandidate: nil,
                barsCollectedM1: m1Bars.count,
                barsCollectedM5: m5Count,
                updatedAt: lastBar.openTime
            )
        }
    }

    private func triggerAutoScanIfReady(symbol: String, capturedEpoch: UInt64) async {
        guard capturedEpoch == sessionEpoch, symbol == activeChartSymbol else { return }
        // Defer upgrade if actively arming or holding an unexpired locked signal
        if case .arming = armingState { return }
        if lockedSignal != nil { return }
        guard let inst = instrumentsBySymbol[symbol] else { return }

        let tf = resolveActiveScanTimeframe(for: symbol)
        let key = InstrumentKey(symbol: symbol, timeframe: tf, marketKind: inst.marketKind)
        let bars = await liveMarketBuffer.closedCandles(for: key)
        guard bars.count >= fastStartMinBars, let lastBar = bars.last else { return }

        launchEpochFencedScan(
            symbol: symbol,
            timeframe: tf,
            bar: lastBar,
            instrument: inst,
            tickSource: diagnosticsBySymbol[symbol]?.tickSource ?? .sniffer,
            capturedEpoch: capturedEpoch
        )
    }

    private static func computeHTFBias(
        from bundle: HTFSynthesisBundle,
        primaryTF: Timeframe,
        primaryCandles: [ClosedCandle]
    ) -> [Timeframe: TradeDirection?] {
        let displayTFs: [Timeframe] = [.m1, .m2, .m3, .m5, .m10, .m30]
        var result: [Timeframe: TradeDirection?] = [:]
        for tf in displayTFs {
            let bars: [ClosedCandle]
            if let synth = bundle.barsByTimeframe[tf], !synth.isEmpty {
                bars = synth
            } else if tf == primaryTF {
                bars = primaryCandles
            } else {
                bars = []
            }
            // Strictly require >= 12 closed bars before emitting any directional bias; otherwise nil ("—")
            guard bars.count >= 12 else {
                result[tf] = nil
                continue
            }
            let closes = bars.map(\.close)
            let fastPeriod = bars.count >= 21 ? 9 : 5
            let slowPeriod = bars.count >= 21 ? 21 : 12
            let fastEMA = VectorIndicators.ema(values: closes, period: fastPeriod).last ?? closes.last ?? 0
            let slowEMA = VectorIndicators.ema(values: closes, period: slowPeriod).last ?? closes.last ?? 0
            let tol = max(abs(slowEMA) * 0.00002, 1e-9)
            if fastEMA > slowEMA + tol {
                result[tf] = .call
            } else if fastEMA < slowEMA - tol {
                result[tf] = .put
            } else {
                result[tf] = nil
            }
        }
        return result
    }

    // MARK: - Tick Processing & Full KairOS v2.1 Pipeline

    private func ingestTick(_ tick: TickEvent) {
        // Focus Mode passive symbol adoption increments sessionEpoch synchronously
        if scanMode == .focus && tick.source == .sniffer && activeChartSymbol != tick.symbol {
            let previous = activeChartSymbol
            activeChartSymbol = tick.symbol
            advanceSessionEpoch(for: tick.symbol)
            let adoptedEpoch = sessionEpoch
            bridgeController.resetHistoryProgress()
            let tf = resolveActiveScanTimeframe(for: tick.symbol)
            Task {
                if !previous.isEmpty && !isSymbolActivelyScanned(previous) {
                    await pruneSymbolState(previous)
                }
                await rebuildActiveAggregators()
                self.launchInstantHistoryPipeline(
                    symbol: tick.symbol,
                    timeframe: tf,
                    capturedEpoch: adoptedEpoch,
                    forceActiveLoad: false
                )
            }
        }

        // Synthesize minimal InstrumentInfo if ticks arrive before instruments/list
        if instrumentsBySymbol[tick.symbol] == nil {
            let isOTC = tick.symbol.lowercased().contains("_otc")
            instrumentsBySymbol[tick.symbol] = InstrumentInfo(
                numericID: 0,
                symbol: tick.symbol,
                displayName: Self.prettyDisplayName(for: tick.symbol),
                marketKind: isOTC ? .otc : .live,
                isOpen: true,
                standardPayoutPct: isOTC ? 85.0 : 82.0,
                turboPayoutPct: isOTC ? 85.0 : 82.0,
                updatedAt: tick.serverTimestamp
            )
        }

        guard isSymbolActivelyScanned(tick.symbol) else { return }

        lastSelectedTickMonotonic = tick.monotonicArrivalSec
        stallReconnecting = false
        if tick.serverTimestamp.isFinite && tick.serverTimestamp > 1_000_000_000 {
            lastKnownServerNowEpoch = tick.serverTimestamp
        }

        let inst = instrumentsBySymbol[tick.symbol]!
        let badge: DiagnosticTickSourceBadge = {
            switch tick.source {
            case .sniffer: return .sniffer
            case .derivReference: return .derivReference
            case .relay: return .relay
            }
        }()

        let capturedEpoch = sessionEpoch
        var bufferTimeframes: Set<Timeframe> = [.m1, .m5]
        if let manualTF = scanTimeframeSelection.manualTimeframe {
            bufferTimeframes.insert(manualTF)
        }
        if let pairCfg = selectedPairs.first(where: { $0.symbol == tick.symbol }) {
            bufferTimeframes.formUnion(pairCfg.enabledTimeframes)
        }

        enqueueSerializedWork { [weak self] in
            guard let self else { return }
            await self.clockSync.ingestTick(
                symbol: tick.symbol,
                serverTimestamp: tick.serverTimestamp,
                monotonicArrivalSec: tick.monotonicArrivalSec
            )
            self.clockSyncStatus = await self.clockSync.syncStatus()
            self.tickLatencyMs = await self.clockSync.tickLatencyMs()
            self.serverClockOffsetMs = await self.clockSync.serverClockOffsetMs()
            if let synced = await self.clockSync.currentServerTime() {
                self.lastKnownServerNowEpoch = synced
            }

            await self.protocolConfigStore.recordPairTick(
                symbol: tick.symbol,
                displayName: inst.displayName,
                marketKind: inst.marketKind,
                source: badge
            )

            // Update LiveMarketBuffer + legacy CandleAggregator
            let bufferClosed = await self.liveMarketBuffer.ingestTick(
                tick,
                marketKind: inst.marketKind,
                timeframes: bufferTimeframes,
                liveTurboPayoutPct: inst.turboPayoutPct,
                liveStandardPayoutPct: inst.standardPayoutPct,
                epoch: nil
            )
            var aggClosed: [ClosedCandle] = []
            if let agg = self.aggregators[tick.symbol] {
                aggClosed = await agg.ingestTick(
                    tick,
                    liveTurboPayoutPct: inst.turboPayoutPct,
                    liveStandardPayoutPct: inst.standardPayoutPct
                )
            }

            // Live Safe-Margin update on active locked signal (monotone-terminal latching)
            if let locked = self.lockedSignal, locked.symbol == tick.symbol {
                let serverNow = (await self.clockSync.currentServerTime()) ?? tick.serverTimestamp
                let nextMargin = await self.safeMarginTracker.evaluate(
                    signal: locked,
                    currentPrice: tick.price,
                    serverNow: serverNow
                )
                if nextMargin != locked.safeMargin {
                    let enteredOptimal: Bool = {
                        if case .optimal = nextMargin { return true }
                        return false
                    }()
                    if let updated = await self.armingFSM.updateSafeMargin(for: locked.key, safeMargin: nextMargin) {
                        self.lockedSignal = updated
                        self.armingState = .lockedSignal(updated)
                        if enteredOptimal {
                            _ = self.feedbackEngine.triggerSafeMarginReached(signalID: updated.id.uuidString)
                        }
                        self.pushHUDModelToPiP(force: nextMargin.isTerminal)
                    }
                }
            }

            // Update lightweight diagnostics snapshot
            let diag = self.diagnosticsBySymbol[tick.symbol]
            var spark = diag?.recentCloses ?? []
            spark.append(tick.price)
            if spark.count > 48 { spark.removeFirst(spark.count - 48) }

            let m1Key = InstrumentKey(symbol: tick.symbol, timeframe: .m1, marketKind: inst.marketKind)
            let m5Key = InstrumentKey(symbol: tick.symbol, timeframe: .m5, marketKind: inst.marketKind)
            let m1Count = await self.liveMarketBuffer.candleCount(for: m1Key)
            let m5Count = await self.liveMarketBuffer.candleCount(for: m5Key)
            if tick.symbol == self.activeChartSymbol {
                let scanTF = self.resolveActiveScanTimeframe(for: tick.symbol)
                let primaryKey = InstrumentKey(symbol: tick.symbol, timeframe: scanTF, marketKind: inst.marketKind)
                self.activeBarCount = await self.liveMarketBuffer.candleCount(for: primaryKey)
            }

            self.diagnosticsBySymbol[tick.symbol] = PairLiveDiagnostics(
                symbol: tick.symbol,
                displayName: inst.displayName,
                marketKind: inst.marketKind,
                lastPrice: tick.price,
                standardPayoutPct: inst.standardPayoutPct,
                turboPayoutPct: inst.turboPayoutPct,
                tickSource: tick.source,
                recentCloses: spark,
                regime: diag?.regime,
                toxicReading: diag?.toxicReading,
                crowdTrapReading: diag?.crowdTrapReading,
                latestCandidate: diag?.latestCandidate,
                barsCollectedM1: m1Count,
                barsCollectedM5: m5Count,
                updatedAt: tick.serverTimestamp
            )

            // WAL persist & evaluate newly closed candles
            let closedToPersist = !bufferClosed.isEmpty ? bufferClosed : aggClosed
            if !closedToPersist.isEmpty {
                try? await self.marketDataStore.upsertCandles(closedToPersist)
                for bar in closedToPersist {
                    try? await self.shadowSignalStore.gradeExpiredSignals(
                        symbol: bar.symbol,
                        expiryTime: bar.openTime + Double(bar.timeframe.rawValue),
                        closePrice: bar.close
                    )
                    if bar.symbol == self.activeChartSymbol {
                        let scanTF = self.resolveActiveScanTimeframe(for: bar.symbol)
                        await self.refreshActiveHistoryCounters(
                            for: bar.symbol,
                            timeframe: scanTF,
                            marketKind: inst.marketKind
                        )
                        if self.autoScanEnabled,
                           bar.timeframe == scanTF || (self.scanTimeframeSelection == .auto && bar.timeframe == .m1)
                        {
                            self.launchEpochFencedScan(
                                symbol: bar.symbol,
                                timeframe: bar.timeframe,
                                bar: bar,
                                instrument: inst,
                                tickSource: tick.source,
                                capturedEpoch: capturedEpoch
                            )
                        }
                    }
                }
                await self.refreshRadarSnapshot()
            }

            // Throttled <= 4 Hz HUD refresh
            if tick.symbol == self.activeChartSymbol {
                self.pushHUDModelToPiP(force: false)
            }
        }
    }

    private func launchEpochFencedScan(
        symbol: String,
        timeframe: Timeframe,
        bar: ClosedCandle,
        instrument: InstrumentInfo,
        tickSource: TickSource,
        capturedEpoch: UInt64
    ) {
        activeScanTask?.cancel()
        activeScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runEpochFencedScan(
                symbol: symbol,
                timeframe: timeframe,
                bar: bar,
                instrument: instrument,
                tickSource: tickSource,
                capturedEpoch: capturedEpoch
            )
        }
    }

    private func runEpochFencedScan(
        symbol: String,
        timeframe: Timeframe,
        bar: ClosedCandle,
        instrument: InstrumentInfo,
        tickSource: TickSource,
        capturedEpoch: UInt64
    ) async {
        let scanStartMono = ServerClockSync.monotonicNowSeconds()
        let serverNow = (await clockSync.currentServerTime()) ?? (bar.openTime + Double(timeframe.rawValue))

        // 1. Check existing anti-repaint lock for ActiveLockScope BEFORE scanning
        let activeExpiryMode = resolveExpiryMode(for: symbol, timeframe: timeframe)
        let requestedHorizon = resolveRequestedExpiry(for: symbol, timeframe: timeframe)
        let scope = ActiveLockScope(
            symbol: symbol,
            timeframe: timeframe,
            expiryMode: activeExpiryMode,
            durationSec: requestedHorizon.rawValue,
            sessionEpoch: capturedEpoch
        )
        if let existingLock = await armingFSM.activeLock(for: scope, serverNow: serverNow) {
            guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else { return }
            self.lockedSignal = existingLock
            self.armingState = .lockedSignal(existingLock)
            pushHUDModelToPiP(force: false)
            return
        }

        // 2. Gather primary bars & synthesize standard HTFs (2m/3m/5m/10m/30m) independent of enabledTimeframes
        let primaryKey = InstrumentKey(symbol: symbol, timeframe: timeframe, marketKind: instrument.marketKind)
        var candles = await liveMarketBuffer.closedCandles(for: primaryKey)
        if candles.count < fastStartMinBars, let hydrated = try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: timeframe, limit: 500) {
            await liveMarketBuffer.seedHistory(key: primaryKey, bars: hydrated, epoch: nil)
            candles = await liveMarketBuffer.closedCandles(for: primaryKey)
        }
        self.activeBarCount = candles.count

        guard candles.count >= fastStartMinBars else {
            guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else { return }
            self.armingState = await armingFSM.setLoadingHistory(loaded: candles.count, target: historyTargetBars)
            pushHUDModelToPiP(force: true)
            return
        }

        let m1Key = InstrumentKey(symbol: symbol, timeframe: .m1, marketKind: instrument.marketKind)
        let m1Bars = await liveMarketBuffer.closedCandles(for: m1Key)
        let hydrated5m = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: .m5, limit: 300)) ?? []
        let hydrated30m = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: .m30, limit: 300)) ?? []
        let htfBundle = htfSynthesizer.synthesizeStandardHTFs(
            symbol: symbol,
            m1Bars: m1Bars.isEmpty && timeframe == .m1 ? candles : m1Bars,
            hydratedByTimeframe: [.m5: hydrated5m, .m30: hydrated30m],
            serverNow: serverNow,
            sessionEpoch: capturedEpoch
        )
        self.htfBiasByTimeframe = Self.computeHTFBias(
            from: htfBundle,
            primaryTF: timeframe,
            primaryCandles: candles
        )
        let recentTicks = await liveMarketBuffer.recentTicks(for: symbol, withinMonotonicSec: 60.0)

        // 3. Feed latency / jitter / tick density floors across all timeframes
        let nowMono = ServerClockSync.monotonicNowSeconds()
        let feedLatMs = await clockSync.tickLatencyMs()
        let cv15 = await clockSync.tickJitterCV(for: symbol, windowSec: 15.0, nowMonotonicSec: nowMono)
        let cv30 = await clockSync.tickJitterCV(for: symbol, windowSec: 30.0, nowMonotonicSec: nowMono)
        let cnt5 = await clockSync.tickCount(for: symbol, windowSec: 5.0, nowMonotonicSec: nowMono)
        let cnt15 = await clockSync.tickCount(for: symbol, windowSec: 15.0, nowMonotonicSec: nowMono)
        let cnt30 = await clockSync.tickCount(for: symbol, windowSec: 30.0, nowMonotonicSec: nowMono)
        let dispatchMs = (nowMono - scanStartMono) * 1000.0
        let feedGate = QuantMathEngine.evaluateFeedQualityGate(
            timeframe: timeframe,
            feedLatencyMs: feedLatMs,
            dispatchLatencyMs: dispatchMs,
            tickJitterCV15s: cv15,
            tickJitterCV30s: cv30,
            tickCount5s: cnt5,
            tickCount15s: cnt15,
            tickCount30s: cnt30
        )
        if !feedGate.passed {
            guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else { return }
            self.armingState = await armingFSM.setNoSignalFound(.latencyOrJitterExceeded(feedGate.reason ?? "Latency exceeded"))
            pushHUDModelToPiP(force: true)
            return
        }

        // 4. Market-Specific Shields (Live News-Shock + Macro News + Anomaly vs. OTC Toxic + Crowd-Trap)
        let atr14 = VectorIndicators.wilderATR(candles: candles, period: 14).last ?? 0.0005
        let atr1m = m1Bars.count >= 15 ? VectorIndicators.wilderATR(candles: m1Bars, period: 14).last : nil
        let liveNewsShockVeto = await newsShockTracker.evaluateBar(
            symbol: symbol,
            marketKind: instrument.marketKind,
            timeframe: timeframe,
            bar: bar,
            atr14: atr14,
            atr1m: atr1m,
            serverNow: serverNow
        )

        var toxicReading: ToxicRadarReading?
        var crowdTrapReading: CrowdTrapReading?

        if instrument.marketKind == .otc {
            let jitterCV = (await clockSync.tickJitterCV(for: symbol, windowSec: nil, nowMonotonicSec: nowMono)) ?? 0.25
            let recentPayouts = (try? await marketDataStore.fetchRecentPayoutCaptures(
                symbol: symbol,
                since: serverNow - 600.0
            )) ?? []
            let regimeForRadar = RegimeClassifier.classify(
                candles: candles,
                timeframe: timeframe,
                marketKind: .otc,
                fastStartMinBars: fastStartMinBars
            )
            let toxic = OTCToxicPairRadar.evaluate(
                symbol: symbol,
                candles: candles,
                chop14: regimeForRadar.chop14,
                tickJitterCV: jitterCV,
                currentTurboPayoutPct: instrument.turboPayoutPct,
                recentPayoutCapturesLast10m: recentPayouts,
                minPayoutRatio: minPayoutRatio
            )
            let crowd = OTCCrowdTrapShield.evaluate(
                symbol: symbol,
                payoutDecimal: instrument.turboPayoutPct / 100.0,
                crowdCallRatio: crowdCallRatioBySymbol[symbol],
                currentPrice: bar.close,
                atr14: atr14,
                l5rRate: toxic.l5rRate
            )
            toxicReading = toxic
            crowdTrapReading = crowd

            if toxic.score >= OTCToxicPairRadar.toxicAutoSkipThreshold {
                guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else { return }
                updateDiagnostics(symbol: symbol, instrument: instrument, tickSource: tickSource, bar: bar, regime: regimeForRadar, toxic: toxic, crowd: crowd, candidate: nil)
                self.armingState = await armingFSM.setBlocked(.toxicMarket(score: toxic.score))
                pushHUDModelToPiP(force: true)
                return
            }
        } else {
            let newsBlock = await externalFeeds.activeHighImpactBlackout(
                for: symbol,
                marketKind: .live,
                at: serverNow
            )
            self.activeNewsBlackout = newsBlock
            let passesAnomaly = await externalFeeds.passesLiveReferenceAnomalyCheck(
                symbol: symbol,
                quotexPrice: bar.close,
                atr1m: atr1m ?? atr14
            )
            if newsBlock != nil || !passesAnomaly {
                guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else { return }
                let reason = newsBlock != nil ? "Macro News Blackout" : "Live Reference Anomaly Veto"
                self.armingState = await armingFSM.setNoSignalFound(.hardVeto(reason))
                pushHUDModelToPiP(force: true)
                return
            }
        }

        // 5. Orthogonal 5-Family Confluence Evaluation (N_eff >= 3, zero vetoes, 3-tier warmup caps)
        let priorCalibratedSamples = diagnosticsBySymbol[symbol]?.latestCandidate?.rollingBucketSampleCount
        var eval = OrthogonalConfluenceEngine.evaluate(
            symbol: symbol,
            candles: candles,
            timeframe: timeframe,
            marketKind: instrument.marketKind,
            htfCandlesByTimeframe: htfBundle.barsByTimeframe,
            recentTicks: recentTicks,
            requestedExpiry: requestedHorizon,
            serverNow: serverNow,
            liveNewsShockVeto: liveNewsShockVeto,
            crowdTrapReading: crowdTrapReading,
            fastStartMinBars: fastStartMinBars,
            calibratedSampleCount: priorCalibratedSamples
        )

        // Post-await epoch & active-symbol commit barrier
        guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else {
            return
        }
        self.lastConfluenceEvaluation = eval
        updateDiagnostics(
            symbol: symbol,
            instrument: instrument,
            tickSource: tickSource,
            bar: bar,
            regime: eval.featureSnapshot.regime,
            toxic: toxicReading,
            crowd: crowdTrapReading,
            candidate: nil
        )

        guard let direction = eval.direction,
              let strategyID = eval.primaryStrategyID,
              let tier = eval.tier
        else {
            let reason = eval.noSignalReason ?? .insufficientConfluence(aligned: eval.effectiveConfirmations, required: 3)
            self.armingState = await armingFSM.setNoSignalFound(reason)
            feedbackEngine.triggerNoSignalFound()
            pushHUDModelToPiP(force: true)
            return
        }

        // 6. Expiry Validation (unified 32s rollover, payout floor, Live 1h rollover blackout)
        let desiredExpiry = timeframe.isUltraShortManualOnly ? (timeframe == .s5 ? .s5 : .s30) : eval.desiredExpiry
        let payoutForDesired = instrument.payoutDecimal(for: desiredExpiry)
        let validation = expiryCalculator.evaluate(
            requestedHorizon: desiredExpiry,
            verifiedSlots: activeConfig.verifiedExpirySlots,
            serverNow: serverNow,
            expiryMode: activeExpiryMode,
            passiveUIExpiryEpoch: passiveUIExpiryBySymbol[symbol],
            marketKind: instrument.marketKind,
            entryMode: .nextCandle,
            payoutRatio: payoutForDesired,
            minPayoutRatio: minPayoutRatio
        )
        self.activeExpiryValidation = validation

        if !validation.passesPayoutFloor {
            self.armingState = await armingFSM.setBlocked(
                .payoutTooLow(actualPct: payoutForDesired * 100.0, minPct: minPayoutRatio * 100.0)
            )
            pushHUDModelToPiP(force: true)
            return
        }
        if validation.isCutoffBlocked {
            self.armingState = await armingFSM.setBlocked(.cutoffBlocked("Rollover / Cutoff Blocked"))
            pushHUDModelToPiP(force: true)
            return
        }

        // 7. Calibration & Continuous 3-Tier EV Gate (prevents bar-65 uncalibrated lockout)
        let effectiveHorizon = validation.effectiveHorizon
        let payoutDecimal = instrument.payoutDecimal(for: effectiveHorizon)
        let bucket = StrategyBucketKey(
            symbol: symbol,
            marketKind: instrument.marketKind,
            signalTimeframe: timeframe,
            expiryHorizon: effectiveHorizon,
            strategyID: strategyID,
            entryMode: .nextCandle
        )
        let pooledStats = try? await shadowSignalStore.pooledCalibrationStats(for: bucket.pooledKey)
        let sampleCount = pooledStats?.totalNonTie ?? 0
        let wins = pooledStats?.wins ?? 0
        let pCal = StatisticalCalibration.betaSmoothedWilsonLCL(wins: wins, nonTieTotal: sampleCount)
        let ev = (pCal * (1.0 + payoutDecimal)) - 1.0

        // Refresh confluence confidence cap with exact calibrated sample count if full maturity unlocked
        if candles.count >= 120 && sampleCount >= StatisticalCalibration.minCalibratedSampleCount && (priorCalibratedSamples ?? 0) < StatisticalCalibration.minCalibratedSampleCount {
            let refreshed = OrthogonalConfluenceEngine.evaluate(
                symbol: symbol,
                candles: candles,
                timeframe: timeframe,
                marketKind: instrument.marketKind,
                htfCandlesByTimeframe: htfBundle.barsByTimeframe,
                recentTicks: recentTicks,
                requestedExpiry: requestedHorizon,
                serverNow: serverNow,
                liveNewsShockVeto: liveNewsShockVeto,
                crowdTrapReading: crowdTrapReading,
                fastStartMinBars: fastStartMinBars,
                calibratedSampleCount: sampleCount
            )
            if refreshed.direction == direction, refreshed.tier != nil {
                eval = refreshed
                self.lastConfluenceEvaluation = refreshed
            }
        }

        let promotionStatus = pooledStats?.promotionStatus ?? .shadowOnly
        let isQuarantined = (pooledStats?.isCoolingDownQuarantine ?? false) || (pooledStats?.isAutoMuted ?? false)

        let minEVRequired: Double
        let recommendedStakeFraction: Double
        var isRecoveryStep1 = false
        var recoveryMult: Double? = nil

        switch riskState {
        case .cooldownLocked(let anchor), .dailyStopLocked(let anchor), .dailyProfitLocked(let anchor):
            self.armingState = await armingFSM.setBlocked(.riskLocked(anchor.reason))
            pushHUDModelToPiP(force: true)
            return
        case .cautionHalfSize(let frac, let minEV):
            minEVRequired = minEV
            recommendedStakeFraction = frac
        case .recoveryStep1Active(let frac, let mult, let minEV, let recSymbol):
            minEVRequired = minEV
            recommendedStakeFraction = frac
            if recSymbol == symbol && eval.effectiveConfirmations >= 4 {
                isRecoveryStep1 = true
                recoveryMult = mult
            }
        case .active(let frac):
            minEVRequired = StatisticalCalibration.normalMinEV
            recommendedStakeFraction = max(0.01, frac)
        }

        // Continuous 3-tier EV gating:
        // - Tier 1 (.fastStart), Tier 2 (.standard), and Tier 3 Uncalibrated (< 30 calibrated trades
        //   or < 120 bars) bypass the 30-trade EV lockout so crossing bar 65 NEVER causes a lockout.
        // - Tier 3 Full Maturity (candles >= 120 && sampleCount >= 30) enforces full EV >= minEVRequired.
        let warmupTier = eval.featureSnapshot.regime.warmupTier
        let isFullMaturityEVGate = (candles.count >= 120 && sampleCount >= StatisticalCalibration.minCalibratedSampleCount)
        let isWarmupUncalibrated = !isFullMaturityEVGate && (
            warmupTier == .fastStart ||
            warmupTier == .standard ||
            sampleCount < StatisticalCalibration.minCalibratedSampleCount
        )
        let passesEVGate = isWarmupUncalibrated ? true : (ev >= minEVRequired)
        let passesRealPromotion = isDemoAccount ? true : (promotionStatus == .realEligible)
        let isHealthOK = (healthState == .healthy)
        let canLockExecutable = !isAccountSwitchPaused && isHealthOK && !isQuarantined && passesEVGate && passesRealPromotion

        let toxicVal = toxicReading?.score ?? 0.0
        let rank = StatisticalCalibration.rankScore(
            expectedValue: ev,
            toxicScore: toxicVal,
            marketKind: instrument.marketKind,
            regimeWeight: eval.featureSnapshot.regime.regimeWeight
        )
        let candidate = SignalCandidate(
            bucket: bucket,
            displayName: instrument.displayName,
            tickSource: tickSource,
            direction: direction,
            entryMode: .nextCandle,
            candleOpenTime: bar.openTime,
            targetExpiryTime: validation.targetExpiryEpoch,
            armReferencePrice: bar.close,
            entryReferencePrice: bar.close,
            payoutDecimal: payoutDecimal,
            setupQualityScore: Double(eval.confluencePct),
            calibratedWinProb: pCal,
            expectedValue: ev,
            toxicScore: toxicVal,
            ouHalfLifeBars: eval.featureSnapshot.regime.ouHalfLifeBars,
            rollingBucketWinRate: sampleCount > 0 ? Double(wins) / Double(sampleCount) : nil,
            rollingBucketSampleCount: sampleCount,
            regime: eval.featureSnapshot.regime,
            rankScore: rank,
            promotionStatus: promotionStatus,
            isShadowOnly: !canLockExecutable
        )

        // Always record passing confluence setups to shadow_signals.sqlite for forward calibration
        try? await shadowSignalStore.recordSignal(candidate)
        updateDiagnostics(
            symbol: symbol,
            instrument: instrument,
            tickSource: tickSource,
            bar: bar,
            regime: eval.featureSnapshot.regime,
            toxic: toxicReading,
            crowd: crowdTrapReading,
            candidate: candidate
        )

        // Final commit barrier after all awaits
        guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else {
            return
        }

        guard canLockExecutable else {
            if !isHealthOK, case .signalsDisabled(let reason) = healthState {
                self.armingState = await armingFSM.setBlocked(.telemetryUnhealthy(reason))
            } else if isFullMaturityEVGate && ev < minEVRequired {
                self.armingState = await armingFSM.setNoSignalFound(.belowEVFloor(ev: ev, required: minEVRequired))
            } else if !passesRealPromotion {
                await armingFSM.enterDisciplineMode(reason: "Real mode requires N>=200 + Holm-Bonferroni verified edge")
                self.armingState = await armingFSM.currentState()
            } else if sampleCount < StatisticalCalibration.minCalibratedSampleCount {
                self.armingState = await armingFSM.setNoSignalFound(
                    .uncalibratedShadowOnly(samples: sampleCount, required: StatisticalCalibration.minCalibratedSampleCount)
                )
            } else {
                self.armingState = await armingFSM.setNoSignalFound(.other("Shadow-only / quarantined"))
            }
            pushHUDModelToPiP(force: true)
            return
        }

        // 8. Exposure Correlation Check
        let logReturns = [symbol: await recentLogReturns(for: symbol, timeframe: timeframe)]
        let winners = exposureGuard.filterAndSelectWinners(
            candidates: [candidate],
            scanMode: scanMode,
            activeOpenTrades: activeOpenTrades.map { ($0.symbol, $0.direction) },
            recentLogReturns: logReturns,
            signalTimeframe: timeframe,
            minRequiredEV: isWarmupUncalibrated ? -1.0 : minEVRequired
        )
        guard let winner = winners.first else {
            self.armingState = await armingFSM.setNoSignalFound(.other("Exposure / Correlation Guard blocked"))
            pushHUDModelToPiP(force: true)
            return
        }

        // 9. Lock Immutable Anti-Repaint Signal (Int64 anchorEpochSec + ActiveLockScope)
        let effMode = validation.effectiveExpiryMode
        let durationSec = effectiveHorizon.rawValue
        let targetExpiry = validation.targetExpiryEpoch
        let tradeStart = (effMode == .time) ? (targetExpiry - Double(durationSec)) : serverNow
        let anchorSec = Int64((effMode == .time ? targetExpiry : serverNow).rounded())

        let sigKey = SignalKey(
            symbol: symbol,
            marketKind: instrument.marketKind,
            timeframe: timeframe,
            expiryMode: effMode,
            durationSec: durationSec,
            anchorEpochSec: anchorSec,
            sessionEpoch: capturedEpoch
        )
        let locked = LockedSignal(
            id: winner.id,
            key: sigKey,
            symbol: symbol,
            displayName: instrument.displayName,
            marketKind: instrument.marketKind,
            timeframe: timeframe,
            direction: direction,
            strategyID: strategyID,
            entryMode: .nextCandle,
            expiryMode: effMode,
            expiryHorizon: effectiveHorizon,
            durationSec: durationSec,
            lockedAtEpochSec: serverNow,
            tradeStartEpochSec: tradeStart,
            targetExpiryEpochSec: targetExpiry,
            referencePrice: bar.close,
            atr14: eval.featureSnapshot.atr14,
            payoutDecimal: payoutDecimal,
            tier: eval.tier ?? tier,
            confluencePct: eval.confluencePct,
            effectiveConfirmations: eval.effectiveConfirmations,
            strongConfirmations: eval.strongConfirmations,
            confirmations: eval.alignedItems,
            estimatedWinRate: pCal,
            expectedValue: ev,
            sampleCount: sampleCount,
            isDemoWarmupUncalibrated: isWarmupUncalibrated,
            isRecoveryStep1: isRecoveryStep1,
            recommendedStakeFraction: recommendedStakeFraction,
            recoveryMultiplier: recoveryMult,
            regime: eval.featureSnapshot.regime.regime,
            safeMargin: .optimal,
            tickSource: tickSource,
            promotionStatus: promotionStatus,
            isShadowOnly: false,
            rolledToNextCandle: validation.rolledToNextCandle,
            rationale: eval.alignedItems.map(\.label).joined(separator: " • "),
            legacyCandidate: winner,
            warmupTier: warmupTier
        )

        let nextState = await armingFSM.lockSignal(locked, serverNow: serverNow)
        guard capturedEpoch == self.sessionEpoch, !Task.isCancelled, symbol == self.activeChartSymbol else { return }

        if case .lockedSignal(let committed) = nextState {
            self.lockedSignal = committed
            self.latestConfirmedOrArmedSignal = committed.legacyCandidate
            self.armingState = nextState
            if committed.id == locked.id {
                feedbackEngine.triggerLockedSignal(committed)
            }
            pushHUDModelToPiP(force: true)
        }
    }

    // MARK: - Helpers & Housekeeping

    private func updateDiagnostics(
        symbol: String,
        instrument: InstrumentInfo,
        tickSource: TickSource,
        bar: ClosedCandle,
        regime: RegimeSnapshot,
        toxic: ToxicRadarReading?,
        crowd: CrowdTrapReading?,
        candidate: SignalCandidate?
    ) {
        let existing = diagnosticsBySymbol[symbol]
        diagnosticsBySymbol[symbol] = PairLiveDiagnostics(
            symbol: symbol,
            displayName: instrument.displayName,
            marketKind: instrument.marketKind,
            lastPrice: existing?.lastPrice ?? bar.close,
            standardPayoutPct: instrument.standardPayoutPct,
            turboPayoutPct: instrument.turboPayoutPct,
            tickSource: tickSource,
            recentCloses: existing?.recentCloses ?? [bar.close],
            regime: regime,
            toxicReading: toxic ?? existing?.toxicReading,
            crowdTrapReading: crowd ?? existing?.crowdTrapReading,
            latestCandidate: candidate ?? existing?.latestCandidate,
            barsCollectedM1: existing?.barsCollectedM1 ?? 0,
            barsCollectedM5: existing?.barsCollectedM5 ?? 0,
            updatedAt: bar.openTime
        )
    }

    private func resolveActiveScanTimeframe(for symbol: String) -> Timeframe {
        if case .manual(let tf) = scanTimeframeSelection {
            return tf
        }
        if let pair = selectedPairs.first(where: { $0.symbol == symbol }),
           let lowest = pair.enabledTimeframes.sorted().first(where: { !$0.isUltraShortManualOnly })
        {
            return lowest
        }
        return .m1
    }

    private func resolveExpiryMode(for symbol: String, timeframe: Timeframe) -> ExpiryMode {
        if timeframe.isUltraShortManualOnly { return .timer }
        return passiveUIExpiryModeBySymbol[symbol] ?? .time
    }

    private func resolveRequestedExpiry(for symbol: String, timeframe: Timeframe) -> ExpiryHorizon {
        if timeframe == .s5 { return .s5 }
        if timeframe == .s30 { return .s30 }
        if let dur = passiveUIDurationBySymbol[symbol], let h = ExpiryHorizon(rawValue: dur) {
            return h
        }
        return ExpiryHorizon(rawValue: timeframe.rawValue) ?? .s60
    }

    private func recentLogReturns(for symbol: String, timeframe: Timeframe) async -> ContiguousArray<Double> {
        if let agg = aggregators[symbol] {
            let rets = await agg.recentLogReturns(for: timeframe)
            if !rets.isEmpty { return rets }
        }
        let mk = instrumentsBySymbol[symbol]?.marketKind ?? .live
        let bars = await liveMarketBuffer.closedCandles(for: InstrumentKey(symbol: symbol, timeframe: timeframe, marketKind: mk))
        guard bars.count >= 2 else { return [] }
        let start = max(1, bars.count - 60)
        var out = ContiguousArray<Double>()
        out.reserveCapacity(bars.count - start)
        for i in start..<bars.count {
            let p0 = bars[i - 1].close
            let p1 = bars[i].close
            if p0 > 0 && p1 > 0 {
                let r = log(p1 / p0)
                if r.isFinite { out.append(r) }
            }
        }
        return out
    }

    private func pushHistoryProgressToBridge(for symbol: String) async {
        let mk = instrumentsBySymbol[symbol]?.marketKind ?? (symbol.lowercased().contains("_otc") ? .otc : .live)
        let key = InstrumentKey(symbol: symbol, timeframe: .m1, marketKind: mk)
        let count = await liveMarketBuffer.candleCount(for: key)
        let oldest = await liveMarketBuffer.oldestCandleTimestamp(for: key)
        bridgeController.notifyHistoryProgress(count: count, oldestTs: oldest)
    }

    private func refreshRadarSnapshot() async {
        var inputs: [LiveScoredPairInput] = []
        for sym in activeScannedSymbols() {
            guard let inst = instrumentsBySymbol[sym] else { continue }
            let key = InstrumentKey(symbol: sym, timeframe: .m1, marketKind: inst.marketKind)
            let bars = await liveMarketBuffer.closedCandles(for: key)
            guard bars.count >= fastStartMinBars else { continue }
            let diag = diagnosticsBySymbol[sym]
            let regime = diag?.regime ?? RegimeClassifier.classify(
                candles: bars,
                timeframe: .m1,
                marketKind: inst.marketKind,
                fastStartMinBars: fastStartMinBars
            )
            let quant = QuantMathEngine.evaluateSnapshot(candles: bars, timeframe: .m1)
            inputs.append(
                LiveScoredPairInput(
                    instrument: inst,
                    barsLoaded: bars.count,
                    tickSource: diag?.tickSource ?? .sniffer,
                    regime: regime,
                    quant: quant,
                    toxicScore: diag?.toxicReading?.score ?? 0.0,
                    walkForwardSampleCount: diag?.latestCandidate?.rollingBucketSampleCount ?? 0,
                    walkForwardWinRate: diag?.latestCandidate?.rollingBucketWinRate,
                    confluence: sym == activeChartSymbol ? lastConfluenceEvaluation : nil,
                    candidate: diag?.latestCandidate
                )
            )
        }
        self.radarEntries = await multiPairRadar.buildRadarEntries(
            liveScoredInputs: inputs,
            allInstruments: Array(instrumentsBySymbol.values),
            minPayoutRatio: minPayoutRatio,
            fastStartMinBars: fastStartMinBars
        )
    }

    private func handleAccountModeUpdate(isDemo: Bool) {
        guard isDemo != isDemoAccount else { return }
        isAccountSwitchPaused = true
        isDemoAccount = isDemo
        advanceSessionEpoch(for: activeChartSymbol)
        Task {
            await refreshRiskState()
            pushHUDModelToPiP(force: true)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.isAccountSwitchPaused = false
        }
    }

    public func refreshRiskState() async {
        let serverNow = await clockSync.currentServerTime()
        let nextRisk: SessionRiskState
        if isDemoAccount {
            nextRisk = await demoRiskGuard.currentState(nowServerEpoch: serverNow, healthState: healthState)
        } else {
            nextRisk = await realRiskGuard.currentState(nowServerEpoch: serverNow, healthState: healthState)
        }
        self.riskState = nextRisk

        switch nextRisk {
        case .cooldownLocked, .dailyStopLocked, .dailyProfitLocked:
            feedbackEngine.isMutedByRiskLockout = true
        default:
            feedbackEngine.isMutedByRiskLockout = false
        }
        pushHUDModelToPiP(force: true)
    }

    private func activeScannedSymbols() -> [String] {
        let cap = thermalMonitor.policy.effectiveActivePairCap(
            userSelectionCount: scanMode == .focus ? 1 : max(1, selectedPairs.count)
        )
        if scanMode == .focus {
            return activeChartSymbol.isEmpty ? [] : [activeChartSymbol]
        }
        var symbols = selectedPairs.prefix(cap).map(\.symbol)
        if !activeChartSymbol.isEmpty && !symbols.contains(activeChartSymbol) && symbols.count < cap {
            symbols.insert(activeChartSymbol, at: 0)
        }
        return Array(symbols.prefix(cap))
    }

    private func isSymbolActivelyScanned(_ symbol: String) -> Bool {
        if scanMode == .focus {
            return activeChartSymbol.isEmpty || activeChartSymbol == symbol
        }
        return activeScannedSymbols().contains(symbol)
    }

    private func rebuildActiveAggregators() async {
        let activeSet = Set(activeScannedSymbols())

        // Immediately stop & prune deselected pairs (zero memory leak)
        for existing in Array(aggregators.keys) where !activeSet.contains(existing) {
            await pruneSymbolState(existing)
        }

        for symbol in activeSet {
            let tfs = selectedPairs.first(where: { $0.symbol == symbol })?.enabledTimeframes
                ?? SelectedPairConfig.defaultEnabledTimeframes
            let mk = instrumentsBySymbol[symbol]?.marketKind
                ?? (symbol.lowercased().contains("_otc") ? .otc : .live)
            if let agg = aggregators[symbol] {
                await agg.updateEnabledTimeframes(tfs)
            } else {
                let agg = CandleAggregator(symbol: symbol, enabledTimeframes: tfs)
                aggregators[symbol] = agg
                var seedTFs = tfs
                seedTFs.insert(.m1)
                seedTFs.insert(.m5)
                seedTFs.insert(.m30)
                for tf in seedTFs {
                    if let hist = try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: tf, limit: 500),
                       !hist.isEmpty
                    {
                        await liveMarketBuffer.seedHistory(
                            key: InstrumentKey(symbol: symbol, timeframe: tf, marketKind: mk),
                            bars: hist,
                            epoch: nil
                        )
                        if tfs.contains(tf) {
                            await agg.seedHistory(timeframe: tf, bars: hist)
                        }
                    }
                }
                await historyPaginator.warmStartPairIfNeeded(
                    symbol: symbol,
                    enabledTimeframes: tfs,
                    allowOutboundHistoryRequests: activeConfig.enableExperimentalMarketDataSubscriptions
                )
            }
        }

        if scanMode == .watchlist && thermalMonitor.policy.state != .critical {
            let liveSymbols = activeSet.filter { !$0.lowercased().contains("_otc") }
            await externalFeeds.syncLiveReferenceSubscriptions(symbols: Array(liveSymbols))
        } else {
            await externalFeeds.disconnectAllStreams()
        }
    }

    /// Cancellable 1-second housekeeping `Task` replacing legacy repeating `Timer`.
    private func startHousekeepingLoop() {
        housekeepingTask?.cancel()
        housekeepingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { break }
                await self.onHousekeepingTick()
            }
        }
    }

    private func onHousekeepingTick() async {
        let nowMono = ServerClockSync.monotonicNowSeconds()
        let serverNow = (await clockSync.currentServerTime()) ?? Date().timeIntervalSince1970
        self.lastKnownServerNowEpoch = serverNow

        if let sig = self.lockedSignal {
            self.candleCountdownSeconds = max(0, Int(ceil(sig.targetExpiryEpochSec - serverNow)))
        } else {
            let tfSec = max(5.0, Double(resolveActiveScanTimeframe(for: activeChartSymbol).rawValue))
            let rem = tfSec - serverNow.truncatingRemainder(dividingBy: tfSec)
            self.candleCountdownSeconds = max(0, min(Int(tfSec), Int(ceil(rem))))
        }

        // Grade & expire any elapsed locked signals (including sleep/background catch-up)
        let expiredLocks = await armingFSM.expireLocksIfElapsed(nowServerEpoch: serverNow)
        if !expiredLocks.isEmpty {
            for expired in expiredLocks {
                await safeMarginTracker.clear(key: expired.key)
                if let lastPrice = diagnosticsBySymbol[expired.symbol]?.lastPrice, lastPrice > 0 {
                    try? await shadowSignalStore.gradeExpiredSignals(
                        symbol: expired.symbol,
                        expiryTime: expired.targetExpiryEpochSec,
                        closePrice: lastPrice
                    )
                }
            }
            if let currentLocked = self.lockedSignal,
               expiredLocks.contains(where: { $0.key == currentLocked.key })
            {
                self.lockedSignal = nil
                self.latestConfirmedOrArmedSignal = nil
            }
            self.armingState = await armingFSM.currentState()
        }

        self.healthState = await healthMonitor.evaluateTimeout(
            nowMonotonicSec: nowMono,
            isAuthenticated: isAuthenticated
        )

        if !activeScannedSymbols().isEmpty && (nowMono - lastSelectedTickMonotonic) > 10.0 && bridgeController.isConnected {
            stallReconnecting = true
        }

        pushHUDModelToPiP(force: false)
    }

    public func currentHUDRenderModel() -> HUDRenderModel {
        let activeDisplay = instrumentsBySymbol[activeChartSymbol]?.displayName ?? activeChartSymbol
        let summaryLabel: String
        if scanMode == .focus {
            summaryLabel = activeDisplay.isEmpty ? "Now scanning: Active Chart" : "Now scanning: \(activeDisplay)"
        } else {
            let count = activeScannedSymbols().count
            summaryLabel = "Now scanning: \(count) \(count == 1 ? "pair" : "pairs")"
        }

        let activeDiag = diagnosticsBySymbol[activeChartSymbol]
        let gatedArmingState: ArmingState = {
            switch armingState {
            case .lockedSignal(let sig) where sig.symbol != activeChartSymbol:
                return .idle
            case .confirmed(let sig, _) where sig.bucket.symbol != activeChartSymbol:
                return .scanning
            case .arming(let cand, _) where cand.bucket.symbol != activeChartSymbol:
                return .scanning
            default:
                return armingState
            }
        }()

        return HUDRenderModel(
            accountIsDemo: isDemoAccount,
            connectionIsLive: bridgeController.isConnected && !stallReconnecting,
            healthState: healthState,
            scanMode: scanMode,
            scanningSummaryLabel: summaryLabel,
            activeSymbol: activeDisplay.isEmpty ? "—" : activeDisplay,
            activeTickSource: activeDiag?.tickSource ?? .sniffer,
            armingState: gatedArmingState,
            riskState: riskState,
            countdownSeconds: candleCountdownSeconds,
            expiryMismatchWarning: !(activeExpiryValidation?.isUIAligned ?? true)
        )
    }

    private func pushHUDModelToPiP(force: Bool = false) {
        let nowMono = ServerClockSync.monotonicNowSeconds()
        if !force && (nowMono - lastHUDPushMonotonic) < Self.minHUDPushIntervalSec {
            return
        }
        lastHUDPushMonotonic = nowMono
        pipCoordinator.updateModel(currentHUDRenderModel())
    }

    private static func prettyDisplayName(for symbol: String) -> String {
        if symbol.lowercased().hasSuffix("_otc") {
            let base = String(symbol.dropLast(4))
            if base.count == 6 {
                return "\(base.prefix(3))/\(base.suffix(3)) (OTC)"
            }
            return "\(base) (OTC)"
        }
        if symbol.count == 6 {
            return "\(symbol.prefix(3))/\(symbol.suffix(3))"
        }
        return symbol
    }
}
