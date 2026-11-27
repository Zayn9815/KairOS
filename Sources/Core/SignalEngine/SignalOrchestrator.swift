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

/// Unmistakable user-facing directional state displayed on the Split-Deck Signal Indicator.
public enum LiveSignalAction: String, Sendable, Equatable {
    case buy = "BUY ▲"
    case sell = "SELL ▼"
    case armingBuy = "ARM BUY"
    case armingSell = "ARM SELL"
    case wait = "WAIT"
    case blocked = "BLOCKED"
}

/// Complete plain-English live signal readout surfaced on the Split-Deck HUD.
/// Real-money mode ALWAYS stays locked behind the N>=200 + Holm-Bonferroni verified gate.
/// On Demo accounts, when `showDemoLiveSignalPreview` is ON, live technical BUY/SELL signals
/// display immediately while all shields (Pin-Risk, Toxic Radar, Crowd-Trap) remain active.
public struct LiveSignalReadout: Sendable, Equatable {
    public let action: LiveSignalAction
    public let headline: String
    public let subtitle: String
    public let confidencePct: Int
    public let recommendedExpiry: String
    public let isDemoPreview: Bool
    public let isVerifiedEdge: Bool

    public static let initial = LiveSignalReadout(
        action: .wait,
        headline: "WAIT",
        subtitle: "Open any Quotex chart to start scanning",
        confidencePct: 0,
        recommendedExpiry: "1m",
        isDemoPreview: false,
        isVerifiedEdge: false
    )
}

/// Central `@MainActor @Observable` orchestration hub connecting passive Quotex telemetry,
/// clock sync, fail-closed health watchdog, candle aggregators, Layer 0–4 v1.3 quant pipeline,
/// shadow grading, isolated Demo/Real RiskGuards, PiP HUD, and Haptics/Voice feedback.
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
    public private(set) var armingState: ArmingState = .scanning
    public private(set) var riskState: SessionRiskState = .active(recommendedStakeFraction: 0.0)
    public private(set) var activeExpiryValidation: ExpiryValidationResult?
    public private(set) var activeNewsBlackout: MacroNewsEvent?
    public private(set) var candleCountdownSeconds: Int = 0
    public private(set) var isAccountSwitchPaused: Bool = false
    public private(set) var diagnosticsBySymbol: [String: PairLiveDiagnostics] = [:]
    public private(set) var latestConfirmedOrArmedSignal: SignalCandidate?
    public private(set) var stallReconnecting: Bool = false
    public private(set) var isAuthenticated: Bool = false
    public private(set) var showDemoLiveSignalPreview: Bool = true
    public private(set) var liveSignalReadout: LiveSignalReadout = .initial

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
    private let expiryCalculator: BinaryExpiryCalculator
    private let exposureGuard: ExposureCorrelationGuard
    private let armingFSM: ArmingStateMachine
    private let intrabarEvaluator: IntrabarEvaluator
    public let realRiskGuard: SessionRiskGuard<RealMode>
    public let demoRiskGuard: SessionRiskGuard<DemoMode>
    private let thermalMonitor: ThermalBudgetMonitor
    private let feedbackEngine: AlertFeedbackEngine
    private let pipCoordinator: PiPHUDCoordinator

    // MARK: - Internal Runtime State
    private var activeConfig: ProtocolConfig = .default
    private var aggregators: [String: CandleAggregator] = [:]
    private var crowdCallRatioBySymbol: [String: Double] = [:]
    private var activeOpenTrades: [(orderID: String, symbol: String, direction: TradeDirection)] = []
    private var passiveUIExpiryBySymbol: [String: TimeInterval] = [:]
    private var lastSelectedTickMonotonic: Double = ServerClockSync.monotonicNowSeconds()
    private var lastCountdownTimer: Timer?
    private var lastSSID: String = ""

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
        pipCoordinator: PiPHUDCoordinator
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
        if let rawPreview = try? await marketDataStore.getMeta(.demoLiveSignalPreview) {
            self.showDemoLiveSignalPreview = (rawPreview != "0")
        }
        try? await demoRiskGuard.hydrate()
        try? await realRiskGuard.hydrate()
        await externalFeeds.setReferenceTickHandler { [weak self] tick in
            Task { @MainActor [weak self] in
                self?.handlePassiveEvents([.tick(tick)])
            }
        }
        await externalFeeds.refreshMacroNewsIfNeeded()
        await rebuildActiveAggregators()
        await refreshRiskState()
        recomputeLiveSignalReadout()
        startOneSecondHousekeepingTimer()
        CrashAndErrorLogger.shared.log(.info, category: "Orchestrator", "SignalOrchestrator started (mode=\(scanMode.rawValue), demoPreview=\(showDemoLiveSignalPreview))")
    }

    public func reloadConfig(_ config: ProtocolConfig) async {
        self.activeConfig = config
        await frameParser.updateConfig(config)
        let newState = await armingFSM.onTimeframeOrEntryModeChanged()
        self.armingState = newState
        if scanMode == .focus {
            await socketActor.enforceFocusModeIdle()
        }
        pushHUDModelToPiP()
    }

    public func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            Task {
                await socketActor.disconnectForForegroundActive()
                await clockSync.resetForNetworkChange()
                await externalFeeds.refreshMacroNewsIfNeeded()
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

    // MARK: - User Scan Selection & Settings Actions

    public func setDemoLiveSignalPreview(_ enabled: Bool) async {
        self.showDemoLiveSignalPreview = enabled
        try? await marketDataStore.setMeta(.demoLiveSignalPreview, value: enabled ? "1" : "0")
        recomputeLiveSignalReadout()
        CrashAndErrorLogger.shared.log(.info, category: "Orchestrator", "Demo Live Signal Preview set to \(enabled)")
    }

    public func setScanMode(_ mode: ScanMode) async {
        self.scanMode = mode
        try? await marketDataStore.saveScanMode(mode)
        if mode == .focus {
            await socketActor.enforceFocusModeIdle()
        }
        self.armingState = await armingFSM.onSelectedPairChanged()
        await rebuildActiveAggregators()
        pushHUDModelToPiP()
    }

    public func toggleScanPair(instrument: InstrumentInfo) async {
        if let existingIdx = selectedPairs.firstIndex(where: { $0.symbol == instrument.symbol }) {
            let removed = selectedPairs.remove(at: existingIdx)
            try? await marketDataStore.removeSelectedPair(symbol: removed.symbol)
            aggregators.removeValue(forKey: removed.symbol)
            await intrabarEvaluator.reset(symbol: removed.symbol)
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
        pushHUDModelToPiP()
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
        await refreshRiskState()
    }

    public func refreshMacroNewsNow() async {
        await externalFeeds.refreshMacroNewsIfNeeded(nowEpoch: Date().timeIntervalSince1970 + 7200)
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
                Task {
                    if live > 0 { try? await realRiskGuard.syncAccountBalance(live) }
                    if demo > 0 { try? await demoRiskGuard.syncAccountBalance(demo) }
                    await refreshRiskState()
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
                }

            case .activeChartSymbolChanged(let symbol):
                if activeChartSymbol != symbol {
                    activeChartSymbol = symbol
                    Task {
                        self.armingState = await armingFSM.onSelectedPairChanged()
                        await rebuildActiveAggregators()
                        pushHUDModelToPiP()
                    }
                }

            case .uiSettingsApplied(let symbol, let expiryTS, _, _):
                if expiryTS > 0 {
                    passiveUIExpiryBySymbol[symbol] = expiryTS
                }

            case .depthSentimentUpdated(let symbol, let callRatio):
                crowdCallRatioBySymbol[symbol] = callRatio
                if activeChartSymbol.isEmpty {
                    activeChartSymbol = symbol
                    Task { await rebuildActiveAggregators() }
                }

            case .tick(let tick):
                ingestTick(tick)

            case .historyChunk(let symbol, let timeframe, _, let bars):
                Task {
                    try? await historyPaginator.ingestPassiveHistoryChunk(symbol: symbol, timeframe: timeframe, bars: bars)
                    if let agg = aggregators[symbol] {
                        let stored = (try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: timeframe, limit: 300)) ?? bars
                        await agg.seedHistory(timeframe: timeframe, bars: stored)
                    }
                }

            case .orderOpened(let orderID, let symbol, let direction, let stake, let openTime, let expiryTime, let isDemo):
                activeOpenTrades.removeAll { $0.orderID == orderID }
                activeOpenTrades.append((orderID, symbol, direction))
                Task {
                    let serverNow = await clockSync.currentServerTime()
                    if isDemo {
                        try? await demoLedgerStore.recordPassiveFill(
                            orderID: orderID, symbol: symbol, direction: direction,
                            stake: stake, openTime: openTime, expiryTime: expiryTime
                        )
                        _ = try? await demoRiskGuard.onPassiveOrderOpened(
                            stake: stake, equity: demoBalance, nowServerEpoch: serverNow
                        )
                    } else {
                        try? await realLedgerStore.recordPassiveFill(
                            orderID: orderID, symbol: symbol, direction: direction,
                            stake: stake, openTime: openTime, expiryTime: expiryTime
                        )
                        _ = try? await realRiskGuard.onPassiveOrderOpened(
                            stake: stake, equity: liveBalance, nowServerEpoch: serverNow
                        )
                    }
                    await refreshRiskState()
                }

            case .orderClosed(let orderID, let profit, let isWin, let isDemo):
                activeOpenTrades.removeAll { $0.orderID == orderID }
                Task {
                    let serverNow = await clockSync.currentServerTime()
                    if isDemo {
                        try? await demoLedgerStore.settlePassiveFill(orderID: orderID, profit: profit, isWin: isWin)
                        _ = try? await demoRiskGuard.onPassiveOrderClosed(
                            profit: profit, isWin: isWin, equity: demoBalance, nowServerEpoch: serverNow
                        )
                    } else {
                        try? await realLedgerStore.settlePassiveFill(orderID: orderID, profit: profit, isWin: isWin)
                        _ = try? await realRiskGuard.onPassiveOrderClosed(
                            profit: profit, isWin: isWin, equity: liveBalance, nowServerEpoch: serverNow
                        )
                    }
                    await refreshRiskState()
                }

            case .engineIOPong(let rtt):
                Task { await clockSync.ingestPingRTT(rtt) }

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
                    pushHUDModelToPiP()
                }
            }
        }
    }

    // MARK: - Tick Processing & Full Layer 0–4 Evaluation

    private func ingestTick(_ tick: TickEvent) {
        // In Focus Mode, passively adopt whichever symbol the Quotex chart streams if unset
        if scanMode == .focus && tick.source == .sniffer && activeChartSymbol != tick.symbol {
            activeChartSymbol = tick.symbol
            Task { await rebuildActiveAggregators() }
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

        let inst = instrumentsBySymbol[tick.symbol]!
        let badge: DiagnosticTickSourceBadge = {
            switch tick.source {
            case .sniffer: return .sniffer
            case .derivReference: return .derivReference
            case .relay: return .relay
            }
        }()

        Task {
            await clockSync.ingestTick(
                serverTimestamp: tick.serverTimestamp,
                monotonicArrivalSec: tick.monotonicArrivalSec
            )
            self.clockSyncStatus = await clockSync.syncStatus()
            await protocolConfigStore.recordPairTick(
                symbol: tick.symbol,
                displayName: inst.displayName,
                marketKind: inst.marketKind,
                source: badge
            )

            guard let agg = aggregators[tick.symbol] else { return }
            let closedBars = await agg.ingestTick(
                tick,
                liveTurboPayoutPct: inst.turboPayoutPct,
                liveStandardPayoutPct: inst.standardPayoutPct
            )

            // Update sparkline closes & lightweight live readout
            var diag = diagnosticsBySymbol[tick.symbol]
            var spark = diag?.recentCloses ?? []
            spark.append(tick.price)
            if spark.count > 48 { spark.removeFirst(spark.count - 48) }

            let m1Count = await agg.closedCandles(for: .m1).count
            let m5Count = await agg.closedCandles(for: .m5).count

            diagnosticsBySymbol[tick.symbol] = PairLiveDiagnostics(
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
            if tick.symbol == activeChartSymbol {
                recomputeLiveSignalReadout()
            }

            // Persist & evaluate any newly closed candles
            if !closedBars.isEmpty {
                try? await marketDataStore.upsertCandles(closedBars)
                for bar in closedBars {
                    try? await shadowSignalStore.gradeExpiredSignals(
                        symbol: bar.symbol,
                        expiryTime: bar.openTime + Double(bar.timeframe.rawValue),
                        closePrice: bar.close
                    )
                    await evaluateClosedBar(bar, instrument: inst, tickSource: tick.source, aggregator: agg)
                }
            }

            // Evaluate experimental CURRENT_CANDLE if enabled (never 1m)
            if activeConfig.enableExperimentalCurrentCandle && thermalMonitor.policy.allowCurrentCandle {
                await evaluateIntrabarIfApplicable(
                    symbol: tick.symbol,
                    instrument: inst,
                    tick: tick,
                    aggregator: agg
                )
            }
        }
    }

    private func evaluateClosedBar(
        _ bar: ClosedCandle,
        instrument: InstrumentInfo,
        tickSource: TickSource,
        aggregator: CandleAggregator
    ) async {
        let candles = await aggregator.closedCandles(for: bar.timeframe)
        guard candles.count >= 25 else { return }

        let regime = RegimeClassifier.classify(
            candles: candles,
            timeframe: bar.timeframe,
            marketKind: instrument.marketKind
        )

        let atr14 = VectorIndicators.wilderATR(candles: candles, period: 14).last ?? 0.0005
        let jitterCV = await aggregator.tickJitterCV()
        let recentPayouts = (try? await marketDataStore.fetchRecentPayoutCaptures(
            symbol: bar.symbol,
            since: bar.openTime - 600.0
        )) ?? []

        let toxicReading: ToxicRadarReading?
        let crowdTrapReading: CrowdTrapReading?
        let proposal: TechnicalSetupProposal?

        if instrument.marketKind == .otc {
            let toxic = OTCToxicPairRadar.evaluate(
                symbol: bar.symbol,
                candles: candles,
                chop14: regime.chop14,
                tickJitterCV: jitterCV,
                currentTurboPayoutPct: instrument.turboPayoutPct,
                recentPayoutCapturesLast10m: recentPayouts
            )
            let crowd = OTCCrowdTrapShield.evaluate(
                symbol: bar.symbol,
                payoutDecimal: instrument.turboPayoutPct / 100.0,
                crowdCallRatio: crowdCallRatioBySymbol[bar.symbol],
                currentPrice: bar.close,
                atr14: atr14,
                l5rRate: toxic.l5rRate
            )
            toxicReading = toxic
            crowdTrapReading = crowd
            let htf = await aggregator.closedCandles(for: .m30)
            proposal = OTCStrategyEngine.evaluate(
                candles: candles,
                timeframe: bar.timeframe,
                regime: regime,
                toxicReading: toxic,
                crowdTrapReading: crowd,
                higherTimeframeCandles: htf,
                expiryCalculator: expiryCalculator
            )
        } else {
            toxicReading = nil
            crowdTrapReading = nil

            // Live-only pre-gates: ForexFactory macro news blackout & Deriv reference anomaly veto
            let newsBlock = await externalFeeds.activeHighImpactBlackout(
                for: bar.symbol,
                marketKind: .live,
                at: bar.openTime + Double(bar.timeframe.rawValue)
            )
            self.activeNewsBlackout = newsBlock
            let passesAnomaly = await externalFeeds.passesLiveReferenceAnomalyCheck(
                symbol: bar.symbol,
                quotexPrice: bar.close,
                atr1m: atr14
            )
            if newsBlock == nil && passesAnomaly {
                let htf30m = await aggregator.closedCandles(for: .m30)
                proposal = LiveStrategyEngine.evaluate(
                    candles: candles,
                    timeframe: bar.timeframe,
                    regime: regime,
                    higherTimeframeCandles30m: htf30m,
                    expiryCalculator: expiryCalculator
                )
            } else {
                proposal = nil
            }
        }

        // Update live telemetry diagnostics even if no setup triggered
        let existingDiag = diagnosticsBySymbol[bar.symbol]
        var candidateResult: SignalCandidate?

        if let prop = proposal {
            let serverNow = (await clockSync.currentServerTime()) ?? (bar.openTime + Double(bar.timeframe.rawValue))
            let validation = expiryCalculator.evaluate(
                requestedHorizon: prop.desiredExpiry,
                verifiedSlots: activeConfig.verifiedExpirySlots,
                serverNow: serverNow,
                expiryMode: .time,
                passiveUIExpiryEpoch: passiveUIExpiryBySymbol[bar.symbol],
                marketKind: instrument.marketKind
            )
            self.activeExpiryValidation = validation

            let effectiveHorizon = validation.effectiveHorizon
            let payoutDecimal = instrument.payoutDecimal(for: effectiveHorizon)
            let minPayout = (instrument.marketKind == .otc) ? 0.82 : 0.80

            let bucket = StrategyBucketKey(
                symbol: bar.symbol,
                marketKind: instrument.marketKind,
                signalTimeframe: bar.timeframe,
                expiryHorizon: effectiveHorizon,
                strategyID: prop.strategyID,
                entryMode: .nextCandle
            )

            let pooledStats = try? await shadowSignalStore.pooledCalibrationStats(for: bucket.pooledKey)
            let cal = StatisticalCalibration.calibrate(
                CalibrationInput(
                    labOOSWinRate: nil,
                    labOOSTrades: 0,
                    forwardWins: pooledStats?.wins ?? 0,
                    forwardNonTie: pooledStats?.totalNonTie ?? 0,
                    payoutDecimal: payoutDecimal
                )
            )

            let toxicVal = toxicReading?.score ?? 0.0
            let rank = StatisticalCalibration.rankScore(
                expectedValue: cal.expectedValue,
                toxicScore: toxicVal,
                marketKind: instrument.marketKind,
                regimeWeight: regime.regimeWeight
            )

            let promotionStatus = pooledStats?.promotionStatus ?? .shadowOnly
            let isQuarantined = (pooledStats?.isCoolingDownQuarantine ?? false) || (pooledStats?.isAutoMuted ?? false)

            let canFireAlert: Bool = {
                guard !isAccountSwitchPaused, healthState == .healthy, !validation.isCutoffLocked else { return false }
                guard payoutDecimal >= minPayout, !isQuarantined else { return false }
                switch riskState {
                case .cooldownLocked, .dailyStopLocked, .dailyProfitLocked:
                    return false
                case .cautionHalfSize(_, let minEV):
                    guard cal.expectedValue >= minEV else { return false }
                case .active:
                    guard cal.expectedValue >= SessionRiskGuard<DemoMode>.normalMinEV else { return false }
                }
                if isDemoAccount {
                    return promotionStatus == .demoForwardTesting || promotionStatus == .realEligible
                } else {
                    return promotionStatus == .realEligible
                }
            }()

            let rollingWR: Double? = {
                guard let s = pooledStats, s.totalNonTie > 0 else { return nil }
                return Double(s.wins) / Double(s.totalNonTie)
            }()

            let candidate = SignalCandidate(
                bucket: bucket,
                displayName: instrument.displayName,
                tickSource: tickSource,
                direction: prop.direction,
                entryMode: .nextCandle,
                candleOpenTime: bar.openTime,
                targetExpiryTime: validation.targetExpiryEpoch,
                armReferencePrice: bar.close,
                entryReferencePrice: bar.close,
                payoutDecimal: payoutDecimal,
                setupQualityScore: prop.setupQualityScore,
                calibratedWinProb: cal.calibratedWinProb,
                expectedValue: cal.expectedValue,
                toxicScore: toxicVal,
                ouHalfLifeBars: regime.ouHalfLifeBars,
                rollingBucketWinRate: rollingWR,
                rollingBucketSampleCount: pooledStats?.totalNonTie ?? 0,
                regime: regime,
                rankScore: rank,
                promotionStatus: promotionStatus,
                isShadowOnly: !canFireAlert
            )
            candidateResult = candidate

            // Always log technical setups passing Pin-Risk/Regime/OU/Crowd-Trap/Quality to shadow_signals.sqlite
            try? await shadowSignalStore.recordSignal(candidate)

            if canFireAlert {
                let minEV: Double
                if case .cautionHalfSize(_, let req) = riskState { minEV = req } else { minEV = 0.02 }
                let logReturns = [bar.symbol: await aggregator.recentLogReturns(for: bar.timeframe)]
                let winners = exposureGuard.filterAndSelectWinners(
                    candidates: [candidate],
                    scanMode: scanMode,
                    activeOpenTrades: activeOpenTrades.map { ($0.symbol, $0.direction) },
                    recentLogReturns: logReturns,
                    signalTimeframe: bar.timeframe,
                    minRequiredEV: minEV
                )
                if let winner = winners.first {
                    let nextState = await armingFSM.confirmNextCandle(
                        candidate: winner,
                        currentPrice: bar.close,
                        sigmaEWMA: regime.ewmaVolatility,
                        nowServerEpoch: serverNow
                    )
                    self.armingState = nextState
                    self.latestConfirmedOrArmedSignal = winner
                    if case .confirmed(let confirmedSignal, _) = nextState {
                        feedbackEngine.triggerConfirmed(signal: confirmedSignal)
                    }
                    pushHUDModelToPiP()
                }
            } else if !isDemoAccount {
                // Graceful "No Edge Found" Real mode -> Discipline & Telemetry Mode
                await armingFSM.enterDisciplineMode(reason: "Real mode requires N>=200 + Holm-Bonferroni verified edge")
                self.armingState = await armingFSM.currentState()
                pushHUDModelToPiP()
            }
        }

        diagnosticsBySymbol[bar.symbol] = PairLiveDiagnostics(
            symbol: bar.symbol,
            displayName: instrument.displayName,
            marketKind: instrument.marketKind,
            lastPrice: existingDiag?.lastPrice ?? bar.close,
            standardPayoutPct: instrument.standardPayoutPct,
            turboPayoutPct: instrument.turboPayoutPct,
            tickSource: tickSource,
            recentCloses: existingDiag?.recentCloses ?? [bar.close],
            regime: regime,
            toxicReading: toxicReading,
            crowdTrapReading: crowdTrapReading,
            latestCandidate: candidateResult ?? existingDiag?.latestCandidate,
            barsCollectedM1: existingDiag?.barsCollectedM1 ?? candles.count,
            barsCollectedM5: existingDiag?.barsCollectedM5 ?? 0,
            updatedAt: bar.openTime
        )
    }

    private func evaluateIntrabarIfApplicable(
        symbol: String,
        instrument: InstrumentInfo,
        tick: TickEvent,
        aggregator: CandleAggregator
    ) async {
        let pairCfg = selectedPairs.first(where: { $0.symbol == symbol })
        let enabledTFs = pairCfg?.enabledTimeframes ?? SelectedPairConfig.defaultEnabledTimeframes

        for tf in enabledTFs where EntryMode.currentCandle.isAllowed(for: tf) {
            let mode = pairCfg?.entryMode(for: tf, intrabarMasterEnabled: activeConfig.enableExperimentalCurrentCandle) ?? .nextCandle
            guard mode == .currentCandle else { continue }
            guard let forming = await aggregator.formingCandle(for: tf) else { continue }

            var series = await aggregator.closedCandles(for: tf)
            guard series.count >= 25 else { continue }
            let livePreview = forming.asPreviewClosedCandle(
                payoutPct: instrument.turboPayoutPct,
                payoutSource: .liveCaptured
            )
            series.append(livePreview)

            let regime = RegimeClassifier.classify(candles: series, timeframe: tf, marketKind: instrument.marketKind)
            let proposal: TechnicalSetupProposal?
            if instrument.marketKind == .otc {
                let toxic = OTCToxicPairRadar.evaluate(
                    symbol: symbol,
                    candles: series,
                    chop14: regime.chop14,
                    tickJitterCV: await aggregator.tickJitterCV(),
                    currentTurboPayoutPct: instrument.turboPayoutPct,
                    recentPayoutCapturesLast10m: []
                )
                let atr14 = VectorIndicators.wilderATR(candles: series, period: 14).last ?? 0.0005
                let crowd = OTCCrowdTrapShield.evaluate(
                    symbol: symbol,
                    payoutDecimal: instrument.turboPayoutPct / 100.0,
                    crowdCallRatio: crowdCallRatioBySymbol[symbol],
                    currentPrice: tick.price,
                    atr14: atr14,
                    l5rRate: toxic.l5rRate
                )
                proposal = OTCStrategyEngine.evaluate(
                    candles: series,
                    timeframe: tf,
                    regime: regime,
                    toxicReading: toxic,
                    crowdTrapReading: crowd
                )
            } else {
                proposal = LiveStrategyEngine.evaluate(candles: series, timeframe: tf, regime: regime)
            }

            let validation = expiryCalculator.evaluate(
                requestedHorizon: proposal?.desiredExpiry ?? .s300,
                verifiedSlots: activeConfig.verifiedExpirySlots,
                serverNow: tick.serverTimestamp,
                expiryMode: .time,
                passiveUIExpiryEpoch: passiveUIExpiryBySymbol[symbol],
                marketKind: instrument.marketKind
            )

            let confirmedProposal = await intrabarEvaluator.evaluateTick(
                symbol: symbol,
                timeframe: tf,
                candleOpenTime: forming.openTime,
                nowServerEpoch: tick.serverTimestamp,
                monotonicSec: tick.monotonicArrivalSec,
                isCutoffLocked: validation.isCutoffLocked,
                isThermalPaused: !thermalMonitor.policy.allowCurrentCandle,
                proposal: proposal
            )

            if let confirmedProposal {
                let bucket = StrategyBucketKey(
                    symbol: symbol,
                    marketKind: instrument.marketKind,
                    signalTimeframe: tf,
                    expiryHorizon: validation.effectiveHorizon,
                    strategyID: confirmedProposal.strategyID,
                    entryMode: .currentCandle
                )
                let payoutDecimal = instrument.payoutDecimal(for: validation.effectiveHorizon)
                let stats = try? await shadowSignalStore.pooledCalibrationStats(for: bucket.pooledKey)
                let cal = StatisticalCalibration.calibrate(
                    CalibrationInput(
                        labOOSWinRate: nil,
                        labOOSTrades: 0,
                        forwardWins: stats?.wins ?? 0,
                        forwardNonTie: stats?.totalNonTie ?? 0,
                        payoutDecimal: payoutDecimal
                    )
                )
                let cand = SignalCandidate(
                    bucket: bucket,
                    displayName: instrument.displayName,
                    tickSource: tick.source,
                    direction: confirmedProposal.direction,
                    entryMode: .currentCandle,
                    candleOpenTime: forming.openTime,
                    targetExpiryTime: validation.targetExpiryEpoch,
                    armReferencePrice: nil,
                    entryReferencePrice: tick.price,
                    payoutDecimal: payoutDecimal,
                    setupQualityScore: confirmedProposal.setupQualityScore,
                    calibratedWinProb: cal.calibratedWinProb,
                    expectedValue: cal.expectedValue,
                    toxicScore: diagnosticsBySymbol[symbol]?.toxicReading?.score ?? 0.0,
                    ouHalfLifeBars: regime.ouHalfLifeBars,
                    rollingBucketWinRate: (stats?.totalNonTie ?? 0) > 0 ? Double(stats!.wins) / Double(stats!.totalNonTie) : nil,
                    rollingBucketSampleCount: stats?.totalNonTie ?? 0,
                    regime: regime,
                    rankScore: StatisticalCalibration.rankScore(
                        expectedValue: cal.expectedValue,
                        toxicScore: diagnosticsBySymbol[symbol]?.toxicReading?.score ?? 0.0,
                        marketKind: instrument.marketKind,
                        regimeWeight: regime.regimeWeight
                    ),
                    promotionStatus: stats?.promotionStatus ?? .shadowOnly,
                    isShadowOnly: true
                )
                try? await shadowSignalStore.recordSignal(cand)
            }
        }
    }

    // MARK: - Helpers & Housekeeping

    private func handleAccountModeUpdate(isDemo: Bool) {
        guard isDemo != isDemoAccount else { return }
        // Atomic Demo <-> Real switch protocol: pause alerts for 2s & swap active RiskGuard
        isAccountSwitchPaused = true
        isDemoAccount = isDemo
        Task {
            await refreshRiskState()
            pushHUDModelToPiP()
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
        pushHUDModelToPiP()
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

        // Immediately stop & remove aggregators for deselected pairs (zero CPU/memory)
        for existing in Array(aggregators.keys) where !activeSet.contains(existing) {
            aggregators.removeValue(forKey: existing)
            await intrabarEvaluator.reset(symbol: existing)
        }

        for symbol in activeSet {
            let tfs = selectedPairs.first(where: { $0.symbol == symbol })?.enabledTimeframes
                ?? SelectedPairConfig.defaultEnabledTimeframes
            if let agg = aggregators[symbol] {
                await agg.updateEnabledTimeframes(tfs)
            } else {
                let agg = CandleAggregator(symbol: symbol, enabledTimeframes: tfs)
                aggregators[symbol] = agg
                for tf in tfs {
                    if let hist = try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: tf, limit: 250),
                       !hist.isEmpty
                    {
                        await agg.seedHistory(timeframe: tf, bars: hist)
                    }
                }
                await historyPaginator.warmStartPairIfNeeded(
                    symbol: symbol,
                    enabledTimeframes: tfs,
                    allowOutboundHistoryRequests: activeConfig.enableExperimentalMarketDataSubscriptions
                )
            }
        }

        // Sync Deriv Public WS reference feeds for Live Watchlist symbols (never OTC)
        if scanMode == .watchlist && thermalMonitor.policy.state != .critical {
            let liveSymbols = activeSet.filter { !$0.lowercased().contains("_otc") }
            await externalFeeds.syncLiveReferenceSubscriptions(symbols: Array(liveSymbols))
        } else {
            await externalFeeds.disconnectAllStreams()
        }
    }

    private func startOneSecondHousekeepingTimer() {
        lastCountdownTimer?.invalidate()
        lastCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.onHousekeepingTick()
            }
        }
    }

    private func onHousekeepingTick() async {
        let nowMono = ServerClockSync.monotonicNowSeconds()
        let serverNow = (await clockSync.currentServerTime()) ?? Date().timeIntervalSince1970

        // 1m candle countdown display
        let rem = 60.0 - serverNow.truncatingRemainder(dividingBy: 60.0)
        self.candleCountdownSeconds = max(0, min(60, Int(ceil(rem))))

        // Expire confirmed execution windows
        self.armingState = await armingFSM.expireWindowIfElapsed(nowServerEpoch: serverNow)

        // Fail-closed 60s instruments/list timeout check
        self.healthState = await healthMonitor.evaluateTimeout(
            nowMonotonicSec: nowMono,
            isAuthenticated: isAuthenticated
        )

        // Selected-pair 10s stall watchdog
        if !activeScannedSymbols().isEmpty && (nowMono - lastSelectedTickMonotonic) > 10.0 && bridgeController.isConnected {
            stallReconnecting = true
        }

        pushHUDModelToPiP()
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
        return HUDRenderModel(
            accountIsDemo: isDemoAccount,
            connectionIsLive: bridgeController.isConnected && !stallReconnecting,
            healthState: healthState,
            scanMode: scanMode,
            scanningSummaryLabel: summaryLabel,
            activeSymbol: activeDisplay.isEmpty ? "—" : activeDisplay,
            activeTickSource: activeDiag?.tickSource ?? .sniffer,
            armingState: armingState,
            riskState: riskState,
            countdownSeconds: candleCountdownSeconds,
            expiryMismatchWarning: !(activeExpiryValidation?.isUIAligned ?? true)
        )
    }

    private func pushHUDModelToPiP() {
        recomputeLiveSignalReadout()
        pipCoordinator.updateModel(currentHUDRenderModel())
    }

    /// Computes the unmistakable Split-Deck BUY ▲ / SELL ▼ / ARMING / WAIT / BLOCKED readout.
    /// - Real accounts NEVER bypass `promotionStatus == .realEligible` (N>=200 + Holm-Bonferroni).
    /// - Demo accounts with `showDemoLiveSignalPreview == true` surface immediate technical BUY/SELL
    ///   signals while still honoring Toxic Radar, Pin-Risk, Crowd-Trap Shield (>70%), and RiskGuard locks.
    public func recomputeLiveSignalReadout() {
        // 1. Fail-closed health & news & anti-tilt lockout gates
        if case .signalsDisabled(let reason) = healthState {
            liveSignalReadout = LiveSignalReadout(
                action: .blocked,
                headline: "BLOCKED",
                subtitle: "Telemetry offline: \(reason)",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        switch riskState {
        case .cooldownLocked(let anchor):
            liveSignalReadout = LiveSignalReadout(
                action: .blocked,
                headline: "LOCKED",
                subtitle: "Anti-Tilt 45m cooldown (\(anchor.reason.rawValue))",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        case .dailyStopLocked(let anchor):
            liveSignalReadout = LiveSignalReadout(
                action: .blocked,
                headline: "DAILY STOP",
                subtitle: "Daily stop active (\(anchor.reason.rawValue))",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        case .dailyProfitLocked(let anchor):
            liveSignalReadout = LiveSignalReadout(
                action: .blocked,
                headline: "PROFIT LOCK",
                subtitle: "Daily profit protected (\(anchor.reason.rawValue))",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        default:
            break
        }

        if let news = activeNewsBlackout {
            liveSignalReadout = LiveSignalReadout(
                action: .blocked,
                headline: "NEWS BLOCK",
                subtitle: "\(news.currency) high-impact: \(news.title)",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        // 2. Confirmed / Arming verified v1.3 signals take top priority
        switch armingState {
        case .confirmed(let sig, _):
            let isCall = sig.direction == .call
            liveSignalReadout = LiveSignalReadout(
                action: isCall ? .buy : .sell,
                headline: isCall ? "BUY ▲ (CALL)" : "SELL ▼ (PUT)",
                subtitle: String(
                    format: "Verified Edge • EV %+.1f%% • Enter at 00s (%@)",
                    sig.expectedValue * 100.0,
                    sig.bucket.expiryHorizon.displayLabel
                ),
                confidencePct: max(50, min(99, Int((sig.calibratedWinProb * 100.0).rounded()))),
                recommendedExpiry: sig.bucket.expiryHorizon.displayLabel,
                isDemoPreview: false,
                isVerifiedEdge: true
            )
            return

        case .arming(let cand, _):
            let isCall = cand.direction == .call
            liveSignalReadout = LiveSignalReadout(
                action: isCall ? .armingBuy : .armingSell,
                headline: isCall ? "READY: BUY ▲" : "READY: SELL ▼",
                subtitle: "Arming for candle close • \(cand.bucket.expiryHorizon.displayLabel) expiry",
                confidencePct: max(45, min(95, Int(cand.setupQualityScore.rounded()))),
                recommendedExpiry: cand.bucket.expiryHorizon.displayLabel,
                isDemoPreview: false,
                isVerifiedEdge: true
            )
            return

        default:
            break
        }

        // 3. Active chart diagnostics
        guard let diag = diagnosticsBySymbol[activeChartSymbol] else {
            liveSignalReadout = LiveSignalReadout(
                action: .wait,
                headline: "WAIT",
                subtitle: bridgeController.isConnected
                    ? "Listening to chart — tap or switch any pair"
                    : "Connecting to Quotex live feed...",
                confidencePct: 0,
                recommendedExpiry: "1m",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        // Check hard OTC & Pin-Risk shields so user clearly sees WHY Kairos blocks bad markets
        if let toxic = diag.toxicReading, toxic.score >= 65.0 {
            liveSignalReadout = LiveSignalReadout(
                action: .blocked,
                headline: "SKIP (TOXIC)",
                subtitle: "OTC Toxic Radar \(Int(toxic.score))/100 — switch to a cleaner pair",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        if let regime = diag.regime, regime.isPinRiskBlocked {
            liveSignalReadout = LiveSignalReadout(
                action: .wait,
                headline: "WAIT (FLAT)",
                subtitle: "Pin-Risk Kill-Switch active — market too flat for binary expiry",
                confidencePct: 0,
                recommendedExpiry: "—",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        // 4. Real-money accounts stay strictly in Discipline Mode until N>=200 + Holm-Bonferroni
        if !isDemoAccount {
            liveSignalReadout = LiveSignalReadout(
                action: .wait,
                headline: "DISCIPLINE",
                subtitle: "Real mode requires N≥200 + Holm-Bonferroni verified edge",
                confidencePct: 0,
                recommendedExpiry: "1m",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        // 5. Demo Live Signal Preview (ON by default on Demo, toggleable in Settings)
        guard showDemoLiveSignalPreview else {
            liveSignalReadout = LiveSignalReadout(
                action: .wait,
                headline: "SCANNING",
                subtitle: "Shadow grading (\(diag.barsCollectedM1) m1 bars) • Enable Demo Preview in Settings",
                confidencePct: 0,
                recommendedExpiry: "1m",
                isDemoPreview: false,
                isVerifiedEdge: false
            )
            return
        }

        // 5a. If full closed-bar v1.3 strategy candidate already triggered on this symbol, surface it
        if let cand = diag.latestCandidate,
           Date().timeIntervalSince1970 - cand.candleOpenTime <= Double(cand.bucket.signalTimeframe.rawValue * 2)
        {
            let isCall = cand.direction == .call
            liveSignalReadout = LiveSignalReadout(
                action: isCall ? .buy : .sell,
                headline: isCall ? "BUY ▲ (CALL)" : "SELL ▼ (PUT)",
                subtitle: "Demo Signal • Score \(Int(cand.setupQualityScore))/100 • Shadow N=\(cand.rollingBucketSampleCount)",
                confidencePct: max(55, min(94, Int(cand.setupQualityScore.rounded()))),
                recommendedExpiry: cand.bucket.expiryHorizon.displayLabel,
                isDemoPreview: true,
                isVerifiedEdge: false
            )
            return
        }

        // 5b. Live tick-level EMA(5/12) + RSI(10) + OTC Crowd-Trap Shield preview during initial warmup
        let prices = diag.recentCloses
        guard prices.count >= 12 else {
            liveSignalReadout = LiveSignalReadout(
                action: .wait,
                headline: "WARMING UP",
                subtitle: "Collecting live ticks (\(prices.count)/12) for \(diag.displayName)...",
                confidencePct: 0,
                recommendedExpiry: "1m",
                isDemoPreview: true,
                isVerifiedEdge: false
            )
            return
        }

        let emaFast = VectorIndicators.ema(values: prices, period: 5)
        let emaSlow = VectorIndicators.ema(values: prices, period: 12)
        let rsiValues = VectorIndicators.rsi(closes: prices, period: 10)

        guard let fast = emaFast.last,
              let slow = emaSlow.last,
              let rsi = rsiValues.last,
              let prevPrice = prices.dropLast().last,
              let lastPrice = prices.last
        else {
            return
        }

        let crowdCallRatio = crowdCallRatioBySymbol[diag.symbol]
        let isOTC = (diag.marketKind == .otc)

        let bullishMomentum = (fast > slow) && (rsi >= 53.0 && rsi <= 74.0) && (lastPrice >= prevPrice)
        let bullishExhaustion = (rsi <= 27.0) && (lastPrice > prevPrice)
        let bearishMomentum = (fast < slow) && (rsi >= 26.0 && rsi <= 47.0) && (lastPrice <= prevPrice)
        let bearishExhaustion = (rsi >= 73.0) && (lastPrice < prevPrice)

        if bullishMomentum || bullishExhaustion {
            if isOTC, let callShare = crowdCallRatio, callShare > 0.70 {
                liveSignalReadout = LiveSignalReadout(
                    action: .wait,
                    headline: "WAIT (CROWD)",
                    subtitle: "OTC Crowd-Trap Shield blocked BUY (\(Int(callShare * 100))% retail in CALL)",
                    confidencePct: 0,
                    recommendedExpiry: "1m",
                    isDemoPreview: true,
                    isVerifiedEdge: false
                )
                return
            }
            let conf = bullishExhaustion ? 74 : min(82, max(60, Int((55.0 + (rsi - 50.0) * 1.1).rounded())))
            liveSignalReadout = LiveSignalReadout(
                action: .buy,
                headline: "BUY ▲ (CALL)",
                subtitle: bullishExhaustion
                    ? String(format: "Demo Live Signal • Oversold Bounce (RSI %.0f)", rsi)
                    : String(format: "Demo Live Signal • Bullish Flow (RSI %.0f • EMA5>12)", rsi),
                confidencePct: conf,
                recommendedExpiry: "1m",
                isDemoPreview: true,
                isVerifiedEdge: false
            )
            return
        }

        if bearishMomentum || bearishExhaustion {
            if isOTC, let callShare = crowdCallRatio, callShare < 0.30 {
                liveSignalReadout = LiveSignalReadout(
                    action: .wait,
                    headline: "WAIT (CROWD)",
                    subtitle: "OTC Crowd-Trap Shield blocked SELL (\(Int((1.0 - callShare) * 100))% retail in PUT)",
                    confidencePct: 0,
                    recommendedExpiry: "1m",
                    isDemoPreview: true,
                    isVerifiedEdge: false
                )
                return
            }
            let conf = bearishExhaustion ? 74 : min(82, max(60, Int((55.0 + (50.0 - rsi) * 1.1).rounded())))
            liveSignalReadout = LiveSignalReadout(
                action: .sell,
                headline: "SELL ▼ (PUT)",
                subtitle: bearishExhaustion
                    ? String(format: "Demo Live Signal • Overbought Fade (RSI %.0f)", rsi)
                    : String(format: "Demo Live Signal • Bearish Flow (RSI %.0f • EMA5<12)", rsi),
                confidencePct: conf,
                recommendedExpiry: "1m",
                isDemoPreview: true,
                isVerifiedEdge: false
            )
            return
        }

        liveSignalReadout = LiveSignalReadout(
            action: .wait,
            headline: "WAIT",
            subtitle: String(format: "Neutral zone (RSI %.0f) • Waiting for clean setup", rsi),
            confidencePct: 0,
            recommendedExpiry: "1m",
            isDemoPreview: true,
            isVerifiedEdge: false
        )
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
