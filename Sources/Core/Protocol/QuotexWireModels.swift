import Foundation

// MARK: - 1. Core Domain, Selection, Entry Modes & Wire Models

public enum MarketKind: String, Sendable, Codable, Hashable, CaseIterable {
    case live
    case otc

    public var displayLabel: String {
        switch self {
        case .live: return "LIVE"
        case .otc: return "OTC"
        }
    }
}

public typealias MarketMode = MarketKind

public enum Timeframe: Int, Sendable, Codable, CaseIterable, Hashable, Comparable {
    case s5  = 5
    case s30 = 30
    case m1  = 60
    case m2  = 120
    case m3  = 180
    case m5  = 300
    case m10 = 600
    case m30 = 1800
    case h1  = 3600

    /// Legacy / Strategy Lab standard timeframes.
    public static let standardCases: [Timeframe] = [.m1, .m5, .m30, .h1]

    public var isUltraShortManualOnly: Bool { rawValue < 60 }

    public var ewmaLambda: Double {
        switch self {
        case .s5, .s30: return 0.85
        case .m1, .m2, .m3: return 0.88
        case .m5, .m10: return 0.90
        case .m30, .h1: return 0.92
        }
    }

    public var displayLabel: String {
        switch self {
        case .s5: return "5s"
        case .s30: return "30s"
        case .m1: return "1m"
        case .m2: return "2m"
        case .m3: return "3m"
        case .m5: return "5m"
        case .m10: return "10m"
        case .m30: return "30m"
        case .h1: return "1h"
        }
    }

    /// Retention duration in days sized to reach N >= 200 pooled OOS trades.
    public var retentionDays: Int {
        switch self {
        case .s5, .s30: return 7
        case .m1, .m2, .m3: return 60
        case .m5, .m10: return 90
        case .m30, .h1: return 365
        }
    }

    public static func < (lhs: Timeframe, rhs: Timeframe) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct InstrumentKey: Sendable, Hashable, Codable {
    public let symbol: String
    public let timeframe: Timeframe
    public let marketKind: MarketKind

    public init(symbol: String, timeframe: Timeframe, marketKind: MarketKind) {
        self.symbol = symbol
        self.timeframe = timeframe
        self.marketKind = marketKind
    }
}

public enum EntryMode: String, Sendable, Codable, CaseIterable, Hashable {
    case nextCandle
    case currentCandle

    public var shortLabel: String {
        switch self {
        case .nextCandle: return "NEXT"
        case .currentCandle: return "CUR"
        }
    }

    /// Hard-blocks CURRENT_CANDLE on <= 1m due to the broker's 30-second purchase lockout.
    public func isAllowed(for timeframe: Timeframe) -> Bool {
        if self == .currentCandle && timeframe.rawValue <= 60 { return false }
        return true
    }
}

public enum ExpiryHorizon: Int, Sendable, Codable, CaseIterable, Hashable, Comparable {
    case s5    = 5
    case s30   = 30
    case s60   = 60
    case s120  = 120
    case s180  = 180
    case s300  = 300
    case s600  = 600
    case s900  = 900
    case s1800 = 1800
    case s3600 = 3600

    public var isManualSpotOnly: Bool { rawValue < 60 }
    public static let autoSignalCases: [ExpiryHorizon] = [.s60, .s120, .s180, .s300, .s600, .s900, .s1800, .s3600]

    public var purgeBarsOnM1: Int { max(1, Int(ceil(Double(rawValue) / 60.0))) }
    public var embargoBarsOnM1: Int { max(purgeBarsOnM1, 10) }
    public var usesTurboPayout: Bool { rawValue <= 300 }

    public var displayLabel: String {
        switch self {
        case .s5: return "5s"
        case .s30: return "30s"
        case .s60: return "1m"
        case .s120: return "2m"
        case .s180: return "3m"
        case .s300: return "5m"
        case .s600: return "10m"
        case .s900: return "15m"
        case .s1800: return "30m"
        case .s3600: return "1h"
        }
    }

    public static let baselineVerifiedSlots: Set<ExpiryHorizon> = [.s60, .s300, .s1800, .s3600]

    /// Resolves any desired expiry duration to the nearest runtime-verified slot,
    /// breaking ties toward the longer duration to protect against manual tap lag.
    public func resolved(against verifiedSlots: Set<ExpiryHorizon>) -> ExpiryHorizon {
        if isManualSpotOnly { return self }
        let pool = verifiedSlots.isEmpty ? Self.baselineVerifiedSlots : verifiedSlots
        if pool.contains(self) { return self }
        return pool.min { lhs, rhs in
            let dL = abs(lhs.rawValue - rawValue)
            let dR = abs(rhs.rawValue - rawValue)
            if dL == dR { return lhs.rawValue > rhs.rawValue }
            return dL < dR
        } ?? .s300
    }

    public static func < (lhs: ExpiryHorizon, rhs: ExpiryHorizon) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ScanMode: String, Sendable, Codable, Equatable, CaseIterable {
    /// Default: maxScanPairs = 1 (active chart pair only, zero outbound frames).
    case focus
    /// Optional: default 3, max 5 user-pinned pairs.
    case watchlist

    public var maxPairs: Int {
        switch self {
        case .focus: return 1
        case .watchlist: return 5
        }
    }
}

public enum TickSource: String, Sendable, Codable, Equatable {
    /// Passive WKWebView WebSocket sniffer.
    case sniffer
    /// Deriv Public WS (Live only, badged "reference-priced").
    case derivReference
    /// Opt-in market-data-only subscription relay (off by default).
    case relay
}

public struct SelectedPairConfig: Sendable, Codable, Equatable, Identifiable {
    public var id: String { symbol }
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public var sortOrder: Int
    public var enabledTimeframes: Set<Timeframe>
    public var entryModeByTimeframe: [Timeframe: EntryMode]

    public static let defaultEnabledTimeframes: Set<Timeframe> = [.m1, .m5]

    public init(
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        sortOrder: Int = 0,
        enabledTimeframes: Set<Timeframe> = SelectedPairConfig.defaultEnabledTimeframes,
        entryModeByTimeframe: [Timeframe: EntryMode] = [:]
    ) {
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.sortOrder = sortOrder
        self.enabledTimeframes = enabledTimeframes
        self.entryModeByTimeframe = Self.sanitizedEntryModes(entryModeByTimeframe)
    }

    public func entryMode(for timeframe: Timeframe, intrabarMasterEnabled: Bool) -> EntryMode {
        guard intrabarMasterEnabled else { return .nextCandle }
        let requested = entryModeByTimeframe[timeframe] ?? .nextCandle
        return requested.isAllowed(for: timeframe) ? requested : .nextCandle
    }

    public static func sanitizedEntryModes(_ raw: [Timeframe: EntryMode]) -> [Timeframe: EntryMode] {
        var result: [Timeframe: EntryMode] = [:]
        for tf in Timeframe.allCases {
            let requested = raw[tf] ?? .nextCandle
            result[tf] = requested.isAllowed(for: tf) ? requested : .nextCandle
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case symbol
        case displayName
        case marketKind
        case sortOrder
        case enabledTimeframes
        case entryModeByTimeframe
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.symbol = try container.decode(String.self, forKey: .symbol)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.marketKind = try container.decode(MarketKind.self, forKey: .marketKind)
        self.sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        let tfArray = try container.decode([Timeframe].self, forKey: .enabledTimeframes)
        self.enabledTimeframes = Set(tfArray)
        let rawMap = try container.decode([String: EntryMode].self, forKey: .entryModeByTimeframe)
        var parsed: [Timeframe: EntryMode] = [:]
        for (key, value) in rawMap {
            if let rawInt = Int(key), let tf = Timeframe(rawValue: rawInt) {
                parsed[tf] = value
            }
        }
        self.entryModeByTimeframe = Self.sanitizedEntryModes(parsed)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(symbol, forKey: .symbol)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(marketKind, forKey: .marketKind)
        try container.encode(sortOrder, forKey: .sortOrder)
        try container.encode(enabledTimeframes.sorted(), forKey: .enabledTimeframes)
        let stringMap = Dictionary(
            uniqueKeysWithValues: Self.sanitizedEntryModes(entryModeByTimeframe).map { (String($0.key.rawValue), $0.value) }
        )
        try container.encode(stringMap, forKey: .entryModeByTimeframe)
    }
}

public enum PayoutSource: String, Sendable, Codable, Hashable {
    case liveCaptured
    case syntheticFallback
}

public enum TradeDirection: String, Sendable, Codable, Hashable {
    case call
    case put

    public var sign: Double { self == .call ? 1.0 : -1.0 }
}

public enum ExpiryMode: String, Sendable, Codable, Hashable {
    /// Fixed server clock boundary (Live + OTC).
    case time
    /// Rolling duration from entry (OTC only).
    case timer
}

public enum StrategyID: String, Sendable, Codable, Hashable, CaseIterable {
    case liveMeanReversion1m5m
    case liveTrendPullback1m5m
    case liveStructural30m1h
    case otcExhaustion1m5m
    case otcDriftContinuation1m5m
    // KairOS v2 orthogonal confluence strategies (S1–S6)
    case s1QuantMeanReversion
    case s2DynamicSRRejection
    case s3HTFMomentumPullback
    case s4SqueezeBreakout
    case s5OTCRoundExhaustion
    case s6MicrostructureSpot
}

public enum StrategyPromotionStatus: String, Sendable, Codable, Equatable {
    /// Default: silent auto-grading only. Zero executable HUD alerts.
    case shadowOnly
    /// Passed Strategy Lab Purged WF + Bootstrap; Demo HUD alerts allowed.
    case demoForwardTesting
    /// Passed shadow_signals N >= 200 + pooled Holm-Bonferroni FWER (alpha = 0.05).
    case realEligible
}

public struct PooledStrategyKey: Sendable, Codable, Hashable {
    public let strategyID: StrategyID
    public let marketKind: MarketKind
    /// Always the resolved verified expiry slot actually used.
    public let expiryHorizon: ExpiryHorizon
    public let entryMode: EntryMode

    public init(
        strategyID: StrategyID,
        marketKind: MarketKind,
        expiryHorizon: ExpiryHorizon,
        entryMode: EntryMode
    ) {
        self.strategyID = strategyID
        self.marketKind = marketKind
        self.expiryHorizon = expiryHorizon
        self.entryMode = entryMode
    }
}

public struct StrategyBucketKey: Sendable, Codable, Hashable {
    public let symbol: String
    public let marketKind: MarketKind
    public let signalTimeframe: Timeframe
    /// Always the resolved verified expiry slot actually used.
    public let expiryHorizon: ExpiryHorizon
    public let strategyID: StrategyID
    public let entryMode: EntryMode

    public init(
        symbol: String,
        marketKind: MarketKind,
        signalTimeframe: Timeframe,
        expiryHorizon: ExpiryHorizon,
        strategyID: StrategyID,
        entryMode: EntryMode
    ) {
        self.symbol = symbol
        self.marketKind = marketKind
        self.signalTimeframe = signalTimeframe
        self.expiryHorizon = expiryHorizon
        self.strategyID = strategyID
        self.entryMode = entryMode
    }

    public var pooledKey: PooledStrategyKey {
        PooledStrategyKey(
            strategyID: strategyID,
            marketKind: marketKind,
            expiryHorizon: expiryHorizon,
            entryMode: entryMode
        )
    }
}

public struct InstrumentInfo: Sendable, Codable, Equatable, Identifiable {
    public var id: String { symbol }
    public let numericID: Int
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let isOpen: Bool
    /// Column i[5]: used when effectiveExpiryHorizon > 300s.
    public let standardPayoutPct: Double
    /// Column i[18]: used when effectiveExpiryHorizon <= 300s.
    public let turboPayoutPct: Double
    public let updatedAt: TimeInterval

    public init(
        numericID: Int,
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        isOpen: Bool,
        standardPayoutPct: Double,
        turboPayoutPct: Double,
        updatedAt: TimeInterval
    ) {
        self.numericID = numericID
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.isOpen = isOpen
        self.standardPayoutPct = standardPayoutPct
        self.turboPayoutPct = turboPayoutPct
        self.updatedAt = updatedAt
    }

    public func payoutDecimal(for horizon: ExpiryHorizon) -> Double {
        (horizon.usesTurboPayout ? turboPayoutPct : standardPayoutPct) / 100.0
    }
}

public struct TickEvent: Sendable, Equatable {
    public let symbol: String
    public let serverTimestamp: TimeInterval
    public let monotonicArrivalSec: Double
    public let price: Double
    public let source: TickSource

    public init(
        symbol: String,
        serverTimestamp: TimeInterval,
        monotonicArrivalSec: Double,
        price: Double,
        source: TickSource
    ) {
        self.symbol = symbol
        self.serverTimestamp = serverTimestamp
        self.monotonicArrivalSec = monotonicArrivalSec
        self.price = price
        self.source = source
    }
}

public typealias RawTick = TickEvent

public struct ClosedCandle: Sendable, Codable, Equatable {
    public let symbol: String
    public let timeframe: Timeframe
    public let openTime: TimeInterval
    public let open: Double
    public let high: Double
    public let low: Double
    public let close: Double
    /// Nil for history/load backfills.
    public let payoutPct: Double?
    public let payoutSource: PayoutSource
    /// Real captured post-open checkpoints (t+0s, t+0.5s, t+1.0s, t+2.0s).
    public let priceAtT0: Double?
    public let priceAtT05: Double?
    public let priceAtT10: Double?
    public let priceAtT20: Double?
    /// Captured at :55 for L5R Toxic Radar.
    public let second55Price: Double?
    /// Live-only tick count (nil when hydrated from SQLite / history).
    public let tickCount: Int?
    /// Live-only price captured at the start of the late-second window (final 3s, or 1.5s on 5s).
    public let lateWindowStartPrice: Double?
    /// Live-only late-second window duration in seconds.
    public let lateWindowDurationSec: Double?

    public init(
        symbol: String,
        timeframe: Timeframe,
        openTime: TimeInterval,
        open: Double,
        high: Double,
        low: Double,
        close: Double,
        payoutPct: Double? = nil,
        payoutSource: PayoutSource = .syntheticFallback,
        priceAtT0: Double? = nil,
        priceAtT05: Double? = nil,
        priceAtT10: Double? = nil,
        priceAtT20: Double? = nil,
        second55Price: Double? = nil,
        tickCount: Int? = nil,
        lateWindowStartPrice: Double? = nil,
        lateWindowDurationSec: Double? = nil
    ) {
        self.symbol = symbol
        self.timeframe = timeframe
        self.openTime = openTime
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.payoutPct = payoutPct
        self.payoutSource = payoutSource
        self.priceAtT0 = priceAtT0
        self.priceAtT05 = priceAtT05
        self.priceAtT10 = priceAtT10
        self.priceAtT20 = priceAtT20
        self.second55Price = second55Price
        self.tickCount = tickCount
        self.lateWindowStartPrice = lateWindowStartPrice
        self.lateWindowDurationSec = lateWindowDurationSec
    }

    public var hasIntrabarCheckpoints: Bool {
        priceAtT0 != nil && priceAtT05 != nil && priceAtT10 != nil && priceAtT20 != nil
    }
}

public enum QXPassiveEvent: Sendable {
    case authenticated(ssid: String, isDemo: Bool)
    case authRejected
    case balanceUpdated(liveBalance: Double, demoBalance: Double, isDemoActive: Bool)
    case instrumentsList([InstrumentInfo])
    case activeChartSymbolChanged(symbol: String)
    /// 0.0...1.0 retail CALL share.
    case depthSentimentUpdated(symbol: String, callRatio: Double)
    case tick(TickEvent)
    case historyChunk(symbol: String, timeframe: Timeframe, index: Int64, bars: [ClosedCandle])
    case uiSettingsApplied(symbol: String, expiryTimestamp: TimeInterval, expiryMode: ExpiryMode, durationSeconds: Int?)
    case orderOpened(orderID: String, symbol: String, direction: TradeDirection, stake: Double, openTime: TimeInterval, expiryTime: TimeInterval, isDemo: Bool)
    case orderClosed(orderID: String, profit: Double, isWin: Bool, isDemo: Bool)
    case engineIOPong(rttSeconds: Double)
    case domState(DOMStateSnapshot)
    case scrollbackStatus(status: String, detail: String?)
    case parseAnomaly(eventName: String, detail: String)
}

// MARK: - 2. Fail-Closed Telemetry Health

public enum TelemetryHealthState: Sendable, Equatable {
    case healthy
    /// Order frames broken in Real -> force cautionHalfSize + crimson banner.
    case riskGuardBlind(reason: String)
    /// instruments/list schema broken or stale >60s -> hard-block all signals.
    case signalsDisabled(reason: String)
}

public protocol TelemetryHealthMonitoring: Actor {
    func currentState() -> TelemetryHealthState
    func recordValidInstrumentsList(at monotonicSec: Double)
    func recordInstrumentsSchemaFailure(_ reason: String)
    func recordOrderTelemetryFailure(_ reason: String, isDemo: Bool)
    func evaluateTimeout(nowMonotonicSec: Double, isAuthenticated: Bool) -> TelemetryHealthState
}

// MARK: - 3. Clock Sync & Expiry Contracts

public enum ClockSyncStatus: Sendable, Equatable {
    case unsynced(samplesCollected: Int)
    case synced(offsetSeconds: Double, minRTTSeconds: Double, estimatedErrorMs: Double)
}

public protocol ServerClockSyncing: Actor {
    func ingestTick(serverTimestamp: TimeInterval, monotonicArrivalSec: Double)
    func ingestPingRTT(_ rttSeconds: Double)
    func resetForNetworkChange()
    func currentServerTime() -> TimeInterval?
    func syncStatus() -> ClockSyncStatus
}

public struct ExpiryValidationResult: Sendable, Equatable {
    public let requestedHorizon: ExpiryHorizon
    public let effectiveHorizon: ExpiryHorizon
    public let didFallbackToVerifiedSlot: Bool
    public let targetExpiryEpoch: TimeInterval
    /// Backward-compatible legacy flag (`rolledToNextCandle || isCutoffBlocked`).
    public let isCutoffLocked: Bool
    /// True when `remainingSec <= 32.0` rolled a `.time` expiry to `currentBoundaryEnd + duration` (still executable for `.nextCandle`).
    public let rolledToNextCandle: Bool
    /// True ONLY when execution is hard-blocked (`currentCandle && rolledToNextCandle`, Live 1h rollover, or `!passesPayoutFloor`).
    public let isCutoffBlocked: Bool
    public let passesPayoutFloor: Bool
    public let effectiveExpiryMode: ExpiryMode
    public let remainingSecondsToBoundary: TimeInterval
    public let uiDriftSeconds: Double?
    public let isUIAligned: Bool

    public init(
        requestedHorizon: ExpiryHorizon,
        effectiveHorizon: ExpiryHorizon,
        didFallbackToVerifiedSlot: Bool,
        targetExpiryEpoch: TimeInterval,
        isCutoffLocked: Bool,
        uiDriftSeconds: Double?,
        isUIAligned: Bool,
        rolledToNextCandle: Bool = false,
        isCutoffBlocked: Bool = false,
        passesPayoutFloor: Bool = true,
        effectiveExpiryMode: ExpiryMode = .time,
        remainingSecondsToBoundary: TimeInterval = 0
    ) {
        self.requestedHorizon = requestedHorizon
        self.effectiveHorizon = effectiveHorizon
        self.didFallbackToVerifiedSlot = didFallbackToVerifiedSlot
        self.targetExpiryEpoch = targetExpiryEpoch
        self.isCutoffLocked = isCutoffLocked
        self.rolledToNextCandle = rolledToNextCandle
        self.isCutoffBlocked = isCutoffBlocked
        self.passesPayoutFloor = passesPayoutFloor
        self.effectiveExpiryMode = effectiveExpiryMode
        self.remainingSecondsToBoundary = remainingSecondsToBoundary
        self.uiDriftSeconds = uiDriftSeconds
        self.isUIAligned = isUIAligned
    }
}

// MARK: - 4. Quantitative Engine, Kalman/OU, Toxic Radar & Crowd-Trap Contracts

public enum MarketRegime: String, Sendable, Codable {
    case trending
    case meanReverting
    case chopOrRandomWalk
}

public enum TradingSession: String, Sendable, Codable {
    case asian
    case london
    case londonNYOverlap
    case lateNY
    case rolloverBlackout
}

public enum WarmupTier: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case cold
    case fastStart
    case standard
    case fullQuant
}

public struct RegimeSnapshot: Sendable, Equatable {
    public let regime: MarketRegime
    public let hurstH2: Double
    public let varianceRatio4: Double
    public let zStar4: Double
    public let chop14: Double
    /// Incremental sigma_ewma.
    public let ewmaVolatility: Double
    /// 0.0...1.0 (< 0.25 triggers Pin-Risk block).
    public let ewmaVolPercentile120: Double
    /// Bottom 25% vol OR >= 3/4 doji cluster.
    public let isPinRiskBlocked: Bool
    public let kalmanLevel: Double
    public let kalmanVelocity: Double
    public let kalmanInnovationZ: Double
    /// Valid mean reversion requires -1.0 < gamma < -0.10.
    public let ouGamma: Double?
    /// -log(2) / log(1 + gamma); reject reversal if > 6.0 or nil.
    public let ouHalfLifeBars: Double?
    public let session: TradingSession
    /// Normalized [0.5, 1.0] for RankScore.
    public let regimeWeight: Double
    public let warmupTier: WarmupTier

    public init(
        regime: MarketRegime,
        hurstH2: Double,
        varianceRatio4: Double,
        zStar4: Double,
        chop14: Double,
        ewmaVolatility: Double,
        ewmaVolPercentile120: Double,
        isPinRiskBlocked: Bool,
        kalmanLevel: Double,
        kalmanVelocity: Double,
        kalmanInnovationZ: Double,
        ouGamma: Double?,
        ouHalfLifeBars: Double?,
        session: TradingSession,
        regimeWeight: Double,
        warmupTier: WarmupTier = .fullQuant
    ) {
        self.regime = regime
        self.hurstH2 = hurstH2
        self.varianceRatio4 = varianceRatio4
        self.zStar4 = zStar4
        self.chop14 = chop14
        self.ewmaVolatility = ewmaVolatility
        self.ewmaVolPercentile120 = ewmaVolPercentile120
        self.isPinRiskBlocked = isPinRiskBlocked
        self.kalmanLevel = kalmanLevel
        self.kalmanVelocity = kalmanVelocity
        self.kalmanInnovationZ = kalmanInnovationZ
        self.ouGamma = ouGamma
        self.ouHalfLifeBars = ouHalfLifeBars
        self.session = session
        self.regimeWeight = regimeWeight
        self.warmupTier = warmupTier
    }
}

public enum ToxicBand: String, Sendable, Codable {
    case clean
    case caution
    case toxic
}

public struct ToxicRadarReading: Sendable, Equatable {
    public let symbol: String
    /// 0..100 (>= 65 auto-skip).
    public let score: Double
    public let l5rRate: Double
    public let wickBodyRatio: Double
    public let chop14: Double
    public let tickJitterCV: Double
    /// >= 5 percentage-point drop in 10m OR turboPayoutPct < 82%.
    public let payoutCompressionOverrideActive: Bool

    public init(
        symbol: String,
        score: Double,
        l5rRate: Double,
        wickBodyRatio: Double,
        chop14: Double,
        tickJitterCV: Double,
        payoutCompressionOverrideActive: Bool
    ) {
        self.symbol = symbol
        self.score = score
        self.l5rRate = l5rRate
        self.wickBodyRatio = wickBodyRatio
        self.chop14 = chop14
        self.tickJitterCV = tickJitterCV
        self.payoutCompressionOverrideActive = payoutCompressionOverrideActive
    }

    public var band: ToxicBand {
        if score >= 65 { return .toxic }
        if score >= 35 { return .caution }
        return .clean
    }
}

public struct CrowdTrapReading: Sendable, Equatable {
    public let symbol: String
    /// (1 - b) / (1 + b).
    public let safeSkewThreshold: Double
    /// Nil if broker does not stream sentiment.
    public let crowdCallRatio: Double?
    /// crowdCallRatio > 0.70.
    public let isSentimentVetoedForCall: Bool
    /// (1 - crowdCallRatio) > 0.70.
    public let isSentimentVetoedForPut: Bool
    /// L5R > 0.25 and within 0.15 * ATR(14) of .000/.500.
    public let isRoundNumberPinRisk: Bool

    public init(
        symbol: String,
        safeSkewThreshold: Double,
        crowdCallRatio: Double?,
        isSentimentVetoedForCall: Bool,
        isSentimentVetoedForPut: Bool,
        isRoundNumberPinRisk: Bool
    ) {
        self.symbol = symbol
        self.safeSkewThreshold = safeSkewThreshold
        self.crowdCallRatio = crowdCallRatio
        self.isSentimentVetoedForCall = isSentimentVetoedForCall
        self.isSentimentVetoedForPut = isSentimentVetoedForPut
        self.isRoundNumberPinRisk = isRoundNumberPinRisk
    }

    public func blocks(direction: TradeDirection, hasConfirmedSweepReclaimWick: Bool) -> Bool {
        if direction == .call && isSentimentVetoedForCall { return true }
        if direction == .put && isSentimentVetoedForPut { return true }
        if isRoundNumberPinRisk && !hasConfirmedSweepReclaimWick { return true }
        return false
    }
}

public struct CalibrationInput: Sendable, Equatable {
    public let labOOSWinRate: Double?
    public let labOOSTrades: Int
    public let forwardWins: Int
    public let forwardNonTie: Int
    public let payoutDecimal: Double

    public init(
        labOOSWinRate: Double?,
        labOOSTrades: Int,
        forwardWins: Int,
        forwardNonTie: Int,
        payoutDecimal: Double
    ) {
        self.labOOSWinRate = labOOSWinRate
        self.labOOSTrades = labOOSTrades
        self.forwardWins = forwardWins
        self.forwardNonTie = forwardNonTie
        self.payoutDecimal = payoutDecimal
    }
}

public struct SignalCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let bucket: StrategyBucketKey
    public let displayName: String
    public let tickSource: TickSource
    public let direction: TradeDirection
    public let entryMode: EntryMode
    public let candleOpenTime: TimeInterval
    public let targetExpiryTime: TimeInterval
    /// Captured at ARMING for late-tick slippage guard.
    public let armReferencePrice: Double?
    public let entryReferencePrice: Double
    public let payoutDecimal: Double
    /// 0..100 technical filter only.
    public let setupQualityScore: Double
    /// Beta-Binomial conservative 80% lower bound from own entryMode bucket.
    public let calibratedWinProb: Double
    /// (calibratedWinProb * payoutDecimal) - (1 - calibratedWinProb).
    public let expectedValue: Double
    /// 0 for Live.
    public let toxicScore: Double
    /// Exposed on signal card diagnostic metadata.
    public let ouHalfLifeBars: Double?
    /// Exposed on signal card diagnostic metadata.
    public let rollingBucketWinRate: Double?
    /// Exposed on signal card diagnostic metadata.
    public let rollingBucketSampleCount: Int
    public let regime: RegimeSnapshot
    public let rankScore: Double
    public let promotionStatus: StrategyPromotionStatus
    public let isShadowOnly: Bool

    public init(
        id: UUID = UUID(),
        bucket: StrategyBucketKey,
        displayName: String,
        tickSource: TickSource,
        direction: TradeDirection,
        entryMode: EntryMode,
        candleOpenTime: TimeInterval,
        targetExpiryTime: TimeInterval,
        armReferencePrice: Double?,
        entryReferencePrice: Double,
        payoutDecimal: Double,
        setupQualityScore: Double,
        calibratedWinProb: Double,
        expectedValue: Double,
        toxicScore: Double,
        ouHalfLifeBars: Double?,
        rollingBucketWinRate: Double?,
        rollingBucketSampleCount: Int,
        regime: RegimeSnapshot,
        rankScore: Double,
        promotionStatus: StrategyPromotionStatus,
        isShadowOnly: Bool
    ) {
        self.id = id
        self.bucket = bucket
        self.displayName = displayName
        self.tickSource = tickSource
        self.direction = direction
        self.entryMode = entryMode
        self.candleOpenTime = candleOpenTime
        self.targetExpiryTime = targetExpiryTime
        self.armReferencePrice = armReferencePrice
        self.entryReferencePrice = entryReferencePrice
        self.payoutDecimal = payoutDecimal
        self.setupQualityScore = setupQualityScore
        self.calibratedWinProb = calibratedWinProb
        self.expectedValue = expectedValue
        self.toxicScore = toxicScore
        self.ouHalfLifeBars = ouHalfLifeBars
        self.rollingBucketWinRate = rollingBucketWinRate
        self.rollingBucketSampleCount = rollingBucketSampleCount
        self.regime = regime
        self.rankScore = rankScore
        self.promotionStatus = promotionStatus
        self.isShadowOnly = isShadowOnly
    }

    public var isReferencePriced: Bool { tickSource == .derivReference }
    public var requiresIntrabarWarning: Bool { entryMode == .currentCandle }
}

public enum ArmingState: Sendable, Equatable {
    case idle
    case loadingHistory(loaded: Int, target: Int)
    case autoScrolling(attempt: Int)
    case manualScrollRequired(loaded: Int, target: Int)
    case scanning
    case scanningPhase(ScanPhase)
    case lockedSignal(LockedSignal)
    case noSignalFound(NoSignalReason)
    case blocked(BlockReason)
    /// Graceful "No Edge Found" Real mode (legacy compatibility).
    case disciplineTelemetryOnly(reason: String)
    case arming(candidate: SignalCandidate, secondsToClose: Int)
    case confirmed(signal: SignalCandidate, executionWindowEndsAt: TimeInterval)
    /// e.g. "pair changed", "settings changed", "Missed Entry — Skipped".
    case aborted(symbol: String, reason: String)
}

public protocol ExposureGuarding: Sendable {
    func filterAndSelectWinners(
        candidates: [SignalCandidate],
        scanMode: ScanMode,
        activeOpenTrades: [(symbol: String, direction: TradeDirection)],
        recentLogReturns: [String: ContiguousArray<Double>],
        signalTimeframe: Timeframe,
        minRequiredEV: Double
    ) -> [SignalCandidate]
}

// MARK: - 5. Anti-Tilt Session Risk Guard Contracts

public enum RiskLockReason: String, Sendable, Codable {
    case consecutiveLosses
    case antiMartingaleTiltBreaker
    case dailyStopLoss
    case dailyMaxTrades
    case dailyProfitTarget
    case profitGivebackGuard
    case recoveryStep1Failed
    case recoveryStep2TiltLockout
}

public struct LockoutAnchor: Sendable, Codable, Equatable {
    public let unlockServerEpoch: TimeInterval
    public let bootTimeSec: Int64
    public let startMonotonicSec: Double
    public let durationSec: Double
    public let reason: RiskLockReason

    public init(
        unlockServerEpoch: TimeInterval,
        bootTimeSec: Int64,
        startMonotonicSec: Double,
        durationSec: Double,
        reason: RiskLockReason
    ) {
        self.unlockServerEpoch = unlockServerEpoch
        self.bootTimeSec = bootTimeSec
        self.startMonotonicSec = startMonotonicSec
        self.durationSec = durationSec
        self.reason = reason
    }
}

public enum SessionRiskState: Sendable, Equatable {
    case active(recommendedStakeFraction: Double)
    case cautionHalfSize(recommendedStakeFraction: Double, minEVRequired: Double)
    case recoveryStep1Active(recommendedStakeFraction: Double, multiplier: Double, minEVRequired: Double, symbol: String)
    case cooldownLocked(anchor: LockoutAnchor)
    case dailyStopLocked(anchor: LockoutAnchor)
    case dailyProfitLocked(anchor: LockoutAnchor)
}

public protocol SessionRiskGuarding: Actor {
    func currentState(nowServerEpoch: TimeInterval?, healthState: TelemetryHealthState) -> SessionRiskState
    func evaluateStakeGuidance(winProb: Double, payoutDecimal: Double, nowServerEpoch: TimeInterval?, healthState: TelemetryHealthState) -> SessionRiskState
    func onPassiveOrderOpened(stake: Double, equity: Double, nowServerEpoch: TimeInterval?) async throws -> SessionRiskState
    func onPassiveOrderClosed(profit: Double, isWin: Bool, equity: Double, nowServerEpoch: TimeInterval?) async throws -> SessionRiskState
}

// MARK: - 6. Strategy Lab & PiP Contracts

public struct WalkForwardConfig: Sendable {
    public let pooledKey: PooledStrategyKey
    public let symbols: [String]
    public let signalTimeframe: Timeframe
    public let folds: Int
    public let tapLagSeconds: [Double]
    public let payoutTiers: [Double]
    public let bootstrapPaths: Int
    public let meanBlockLength: Double

    public init(
        pooledKey: PooledStrategyKey,
        symbols: [String],
        signalTimeframe: Timeframe,
        folds: Int = 5,
        tapLagSeconds: [Double] = [0.0, 0.5, 1.0, 2.0],
        payoutTiers: [Double] = [0.75, 0.80, 0.82, 0.85, 0.90],
        bootstrapPaths: Int = 10_000,
        meanBlockLength: Double = 8.0
    ) {
        self.pooledKey = pooledKey
        self.symbols = symbols
        self.signalTimeframe = signalTimeframe
        self.folds = folds
        self.tapLagSeconds = tapLagSeconds
        self.payoutTiers = payoutTiers
        self.bootstrapPaths = bootstrapPaths
        self.meanBlockLength = meanBlockLength
    }
}

public enum WalkForwardOutcome: Sendable, Equatable {
    case insufficientData(reason: String, oosTradeCount: Int)
    case completed(WalkForwardReport)
}

public struct WalkForwardReport: Sendable, Equatable {
    public let pooledKey: PooledStrategyKey
    public let effectiveExpiryHorizon: ExpiryHorizon
    public let oosTradeCount: Int
    public let oosWinRate: Double
    public let wilsonLower95: Double
    public let usedSyntheticPayouts: Bool
    public let skippedGatesNotice: [String]
    public let evByTapLag: [Double: Double]
    public let evByPayoutTier: [Double: Double]
    public let positiveFoldRatio: Double
    public let bootstrapP50MDD: Double
    public let bootstrapP95MDD: Double
    public let bootstrapP99MDD: Double
    public let bootstrapP99LossStreak: Int
    public let probabilityDD20Pct: Double
    public let passesDemoPromotionGate: Bool

    public init(
        pooledKey: PooledStrategyKey,
        effectiveExpiryHorizon: ExpiryHorizon,
        oosTradeCount: Int,
        oosWinRate: Double,
        wilsonLower95: Double,
        usedSyntheticPayouts: Bool,
        skippedGatesNotice: [String],
        evByTapLag: [Double: Double],
        evByPayoutTier: [Double: Double],
        positiveFoldRatio: Double,
        bootstrapP50MDD: Double,
        bootstrapP95MDD: Double,
        bootstrapP99MDD: Double,
        bootstrapP99LossStreak: Int,
        probabilityDD20Pct: Double,
        passesDemoPromotionGate: Bool
    ) {
        self.pooledKey = pooledKey
        self.effectiveExpiryHorizon = effectiveExpiryHorizon
        self.oosTradeCount = oosTradeCount
        self.oosWinRate = oosWinRate
        self.wilsonLower95 = wilsonLower95
        self.usedSyntheticPayouts = usedSyntheticPayouts
        self.skippedGatesNotice = skippedGatesNotice
        self.evByTapLag = evByTapLag
        self.evByPayoutTier = evByPayoutTier
        self.positiveFoldRatio = positiveFoldRatio
        self.bootstrapP50MDD = bootstrapP50MDD
        self.bootstrapP95MDD = bootstrapP95MDD
        self.bootstrapP99MDD = bootstrapP99MDD
        self.bootstrapP99LossStreak = bootstrapP99LossStreak
        self.probabilityDD20Pct = probabilityDD20Pct
        self.passesDemoPromotionGate = passesDemoPromotionGate
    }
}

public struct HUDRenderModel: Sendable, Equatable {
    public let accountIsDemo: Bool
    public let connectionIsLive: Bool
    public let healthState: TelemetryHealthState
    public let scanMode: ScanMode
    public let scanningSummaryLabel: String
    public let activeSymbol: String
    public let activeTickSource: TickSource
    public let armingState: ArmingState
    public let riskState: SessionRiskState
    public let countdownSeconds: Int?
    public let expiryMismatchWarning: Bool

    public init(
        accountIsDemo: Bool,
        connectionIsLive: Bool,
        healthState: TelemetryHealthState,
        scanMode: ScanMode,
        scanningSummaryLabel: String,
        activeSymbol: String,
        activeTickSource: TickSource,
        armingState: ArmingState,
        riskState: SessionRiskState,
        countdownSeconds: Int?,
        expiryMismatchWarning: Bool
    ) {
        self.accountIsDemo = accountIsDemo
        self.connectionIsLive = connectionIsLive
        self.healthState = healthState
        self.scanMode = scanMode
        self.scanningSummaryLabel = scanningSummaryLabel
        self.activeSymbol = activeSymbol
        self.activeTickSource = activeTickSource
        self.armingState = armingState
        self.riskState = riskState
        self.countdownSeconds = countdownSeconds
        self.expiryMismatchWarning = expiryMismatchWarning
    }
}

@MainActor
public protocol PiPHUDCoordinating: AnyObject {
    func startPiPIfReady()
    func stopPiPWithoutDestroyingLayer()
    func updateModel(_ model: HUDRenderModel)
    func applyThermalTier(_ state: ProcessInfo.ThermalState)
}

// MARK: - 7. KairOS v2 Core Domain Models

public enum ScanTimeframeSelection: Sendable, Codable, Hashable {
    case auto
    case manual(Timeframe)

    public var displayLabel: String {
        switch self {
        case .auto: return "AUTO"
        case .manual(let tf): return tf.displayLabel
        }
    }

    public var manualTimeframe: Timeframe? {
        if case .manual(let tf) = self { return tf }
        return nil
    }
}

public enum RecoveryPolicy: String, Sendable, Codable, CaseIterable, Hashable {
    case singleSniper
    case oneStepRecovery

    public var displayLabel: String {
        switch self {
        case .singleSniper: return "Single Sniper"
        case .oneStepRecovery: return "1-Step Recovery"
        }
    }
}

public enum RecoveryStep: Int, Sendable, Codable, Hashable {
    case base = 0
    case step1 = 1
}

public enum ConfirmationFamily: String, Sendable, Codable, CaseIterable, Hashable {
    case macroStructure = "F1"
    case quantVolatility = "F2"
    case dynamicSRPsychology = "F3"
    case htfMomentum = "F4"
    case microExhaustion = "F5"

    public var shortCode: String { rawValue }

    public var displayName: String {
        switch self {
        case .macroStructure: return "Macro Structure"
        case .quantVolatility: return "Quant Volatility"
        case .dynamicSRPsychology: return "Dynamic S/R + Psych"
        case .htfMomentum: return "HTF Momentum"
        case .microExhaustion: return "Micro / Exhaustion"
        }
    }
}

public enum ConfirmationStrength: String, Sendable, Codable, Hashable {
    case none
    case standard
    case strong
}

public struct ConfirmationItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { "\(family.rawValue)-\(label)" }
    public let family: ConfirmationFamily
    public let direction: TradeDirection
    public let strength: ConfirmationStrength
    /// Normalized quality contribution in [0.0, 1.0].
    public let quality: Double
    public let label: String
    public let detail: String

    public init(
        family: ConfirmationFamily,
        direction: TradeDirection,
        strength: ConfirmationStrength,
        quality: Double,
        label: String,
        detail: String = ""
    ) {
        self.family = family
        self.direction = direction
        self.strength = strength
        self.quality = max(0.0, min(1.0, quality))
        self.label = label
        self.detail = detail
    }
}

public enum ConfluenceTier: String, Sendable, Codable, CaseIterable, Hashable, Comparable {
    case high
    case higher
    case veryStrong
    case elite

    public var displayLabel: String {
        switch self {
        case .high: return "HIGH"
        case .higher: return "HIGHER"
        case .veryStrong: return "VERY STRONG"
        case .elite: return "ELITE"
        }
    }

    public var rangePct: ClosedRange<Int> {
        switch self {
        case .high: return 72...79
        case .higher: return 80...85
        case .veryStrong: return 86...91
        case .elite: return 92...96
        }
    }

    private var sortRank: Int {
        switch self {
        case .high: return 1
        case .higher: return 2
        case .veryStrong: return 3
        case .elite: return 4
        }
    }

    public static func < (lhs: ConfluenceTier, rhs: ConfluenceTier) -> Bool {
        lhs.sortRank < rhs.sortRank
    }
}

public struct ActiveLockScope: Sendable, Codable, Hashable {
    public let symbol: String
    public let timeframe: Timeframe
    public let expiryMode: ExpiryMode
    public let durationSec: Int
    public let sessionEpoch: UInt64

    public init(
        symbol: String,
        timeframe: Timeframe,
        expiryMode: ExpiryMode,
        durationSec: Int,
        sessionEpoch: UInt64
    ) {
        self.symbol = symbol
        self.timeframe = timeframe
        self.expiryMode = expiryMode
        self.durationSec = durationSec
        self.sessionEpoch = sessionEpoch
    }
}

public struct SignalKey: Sendable, Codable, Hashable {
    public let symbol: String
    public let marketKind: MarketKind
    public let timeframe: Timeframe
    public let expiryMode: ExpiryMode
    public let durationSec: Int
    /// `Int64(targetExpiryEpochSec)` for TIME, or `Int64(lockedAtEpochSec)` for TIMER.
    public let anchorEpochSec: Int64
    public let sessionEpoch: UInt64

    public init(
        symbol: String,
        marketKind: MarketKind,
        timeframe: Timeframe,
        expiryMode: ExpiryMode,
        durationSec: Int,
        anchorEpochSec: Int64,
        sessionEpoch: UInt64
    ) {
        self.symbol = symbol
        self.marketKind = marketKind
        self.timeframe = timeframe
        self.expiryMode = expiryMode
        self.durationSec = durationSec
        self.anchorEpochSec = anchorEpochSec
        self.sessionEpoch = sessionEpoch
    }

    public var scope: ActiveLockScope {
        ActiveLockScope(
            symbol: symbol,
            timeframe: timeframe,
            expiryMode: expiryMode,
            durationSec: durationSec,
            sessionEpoch: sessionEpoch
        )
    }
}

public enum SafeMarginState: Sendable, Codable, Equatable {
    case optimal
    case marginal(targetPrice: Double)
    case doNotChase
    case deepPullbackCaution
    case closingSoon(remainingSec: Int)
    case cutoffLocked
    case expiredWaitNext
    case invalidated

    public var isTerminal: Bool {
        switch self {
        case .invalidated, .cutoffLocked:
            return true
        default:
            return false
        }
    }

    public var badgeLabel: String {
        switch self {
        case .optimal: return "OPTIMAL ENTRY"
        case .marginal: return "MARGINAL — WAIT PULLBACK"
        case .doNotChase: return "DO NOT CHASE"
        case .deepPullbackCaution: return "DEEP PULLBACK CAUTION"
        case .closingSoon(let rem): return "CLOSING SOON (\(rem)s)"
        case .cutoffLocked: return "CUTOFF LOCKED"
        case .expiredWaitNext: return "EXPIRED — WAIT NEXT"
        case .invalidated: return "INVALIDATED"
        }
    }
}

public enum ScanPhase: String, Sendable, Codable, Hashable {
    case idle
    case warmingHistory
    case evaluatingQuant
    case checkingConfluence
    case verifyingRisk

    public var displayLabel: String {
        switch self {
        case .idle: return "Idle"
        case .warmingHistory: return "Loading History"
        case .evaluatingQuant: return "Quant Math"
        case .checkingConfluence: return "Confluence Scan"
        case .verifyingRisk: return "Risk & EV Check"
        }
    }
}

public struct DOMStateSnapshot: Sendable, Codable, Equatable {
    public let symbol: String?
    public let assetLabel: String?
    public let payoutPct: Double?
    public let expiryMode: ExpiryMode?
    public let expiryText: String?
    public let durationSec: Int?
    public let isDemo: Bool?
    public let balanceText: String?
    public let crowdCallRatio: Double?
    public let capturedAt: TimeInterval
    public let chartTimeframeSec: Int?
    public let domLivePrice: Double?
    public let candleCountdownSec: Int?

    public init(
        symbol: String? = nil,
        assetLabel: String? = nil,
        payoutPct: Double? = nil,
        expiryMode: ExpiryMode? = nil,
        expiryText: String? = nil,
        durationSec: Int? = nil,
        isDemo: Bool? = nil,
        balanceText: String? = nil,
        crowdCallRatio: Double? = nil,
        capturedAt: TimeInterval = Date().timeIntervalSince1970,
        chartTimeframeSec: Int? = nil,
        domLivePrice: Double? = nil,
        candleCountdownSec: Int? = nil
    ) {
        self.symbol = symbol
        self.assetLabel = assetLabel
        self.payoutPct = payoutPct
        self.expiryMode = expiryMode
        self.expiryText = expiryText
        self.durationSec = durationSec
        self.isDemo = isDemo
        self.balanceText = balanceText
        self.crowdCallRatio = crowdCallRatio
        self.capturedAt = capturedAt
        self.chartTimeframeSec = chartTimeframeSec
        self.domLivePrice = domLivePrice
        self.candleCountdownSec = candleCountdownSec
    }
}

public enum NoSignalReason: Sendable, Codable, Equatable {
    case insufficientConfluence(aligned: Int, required: Int)
    case opposingStructure
    case opposingStrongConfirmation
    case missingAnchorOrTrigger
    case hardVeto(String)
    case belowEVFloor(ev: Double, required: Double)
    case uncalibratedShadowOnly(samples: Int, required: Int)
    case regimeChopOrRandomWalk
    case latencyOrJitterExceeded(String)
    case payoutBelowFloor(actualPct: Double, requiredPct: Double)
    case riskLocked(String)
    case other(String)

    public var displayLabel: String {
        switch self {
        case .insufficientConfluence(let aligned, let req):
            return "NO SIGNAL FOUND (\(aligned)/\(req) confirmations)"
        case .opposingStructure:
            return "NO SIGNAL FOUND (Opposing HTF structure)"
        case .opposingStrongConfirmation:
            return "NO SIGNAL FOUND (Opposing strong family)"
        case .missingAnchorOrTrigger:
            return "NO SIGNAL FOUND (Missing anchor or trigger)"
        case .hardVeto(let reason):
            return "NO SIGNAL FOUND (\(reason))"
        case .belowEVFloor(let ev, let req):
            return String(format: "NO SIGNAL FOUND (EV %.1f%% < %.1f%%)", ev * 100.0, req * 100.0)
        case .uncalibratedShadowOnly(let samples, let req):
            return "Calibrating (N=\(samples)/\(req) • Shadow Only)"
        case .regimeChopOrRandomWalk:
            return "NO SIGNAL FOUND (Chop / Random Walk)"
        case .latencyOrJitterExceeded(let detail):
            return "NO SIGNAL FOUND (Feed \(detail))"
        case .payoutBelowFloor(let actual, let req):
            return String(format: "NO SIGNAL FOUND (Payout %.0f%% < %.0f%%)", actual, req)
        case .riskLocked(let reason):
            return "RISK LOCKED (\(reason))"
        case .other(let text):
            return text
        }
    }
}

public enum BlockReason: Sendable, Codable, Equatable {
    case telemetryUnhealthy(String)
    case clockUnsynced
    case cutoffBlocked(String)
    case payoutTooLow(actualPct: Double, minPct: Double)
    case rolloverBlackout
    case riskLocked(RiskLockReason)
    case toxicMarket(score: Double)
    case insufficientHistory(loaded: Int, required: Int)
    case latencyExceeded(String)

    public var displayLabel: String {
        switch self {
        case .telemetryUnhealthy(let reason): return "Telemetry: \(reason)"
        case .clockUnsynced: return "Syncing Server Clock"
        case .cutoffBlocked(let detail): return "Cutoff Blocked: \(detail)"
        case .payoutTooLow(let actual, let min):
            return String(format: "Payout %.0f%% < %.0f%% Floor", actual, min)
        case .rolloverBlackout: return "Rollover Blackout (21:55–22:10 UTC)"
        case .riskLocked(let reason): return "Risk Locked (\(reason.rawValue))"
        case .toxicMarket(let score): return String(format: "Toxic OTC (%.0f/100)", score)
        case .insufficientHistory(let loaded, let req): return "History \(loaded)/\(req) bars"
        case .latencyExceeded(let detail): return "Latency Guard: \(detail)"
        }
    }
}

public struct LockedSignal: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let key: SignalKey
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let timeframe: Timeframe
    public let direction: TradeDirection
    public let strategyID: StrategyID
    public let entryMode: EntryMode
    public let expiryMode: ExpiryMode
    public let expiryHorizon: ExpiryHorizon
    public let durationSec: Int
    public let lockedAtEpochSec: TimeInterval
    public let tradeStartEpochSec: TimeInterval
    public let targetExpiryEpochSec: TimeInterval
    public let referencePrice: Double
    public let atr14: Double
    public let payoutDecimal: Double
    public let tier: ConfluenceTier
    public let confluencePct: Int
    public let effectiveConfirmations: Int
    public let strongConfirmations: Int
    public let confirmations: [ConfirmationItem]
    public let estimatedWinRate: Double
    public let expectedValue: Double
    public let sampleCount: Int
    public let isDemoWarmupUncalibrated: Bool
    public let isRecoveryStep1: Bool
    public let recommendedStakeFraction: Double
    public let recoveryMultiplier: Double?
    public let regime: MarketRegime
    public var safeMargin: SafeMarginState
    public let tickSource: TickSource
    public let promotionStatus: StrategyPromotionStatus
    public let isShadowOnly: Bool
    public let rolledToNextCandle: Bool
    public let rationale: String
    public let legacyCandidate: SignalCandidate?
    public let warmupTier: WarmupTier

    public var scope: ActiveLockScope { key.scope }

    public init(
        id: UUID = UUID(),
        key: SignalKey,
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        timeframe: Timeframe,
        direction: TradeDirection,
        strategyID: StrategyID,
        entryMode: EntryMode,
        expiryMode: ExpiryMode,
        expiryHorizon: ExpiryHorizon,
        durationSec: Int,
        lockedAtEpochSec: TimeInterval,
        tradeStartEpochSec: TimeInterval,
        targetExpiryEpochSec: TimeInterval,
        referencePrice: Double,
        atr14: Double,
        payoutDecimal: Double,
        tier: ConfluenceTier,
        confluencePct: Int,
        effectiveConfirmations: Int,
        strongConfirmations: Int,
        confirmations: [ConfirmationItem],
        estimatedWinRate: Double,
        expectedValue: Double,
        sampleCount: Int,
        isDemoWarmupUncalibrated: Bool = false,
        isRecoveryStep1: Bool = false,
        recommendedStakeFraction: Double = 0.01,
        recoveryMultiplier: Double? = nil,
        regime: MarketRegime,
        safeMargin: SafeMarginState = .optimal,
        tickSource: TickSource = .sniffer,
        promotionStatus: StrategyPromotionStatus = .shadowOnly,
        isShadowOnly: Bool = false,
        rolledToNextCandle: Bool = false,
        rationale: String = "",
        legacyCandidate: SignalCandidate? = nil,
        warmupTier: WarmupTier = .fullQuant
    ) {
        self.id = id
        self.key = key
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.timeframe = timeframe
        self.direction = direction
        self.strategyID = strategyID
        self.entryMode = entryMode
        self.expiryMode = expiryMode
        self.expiryHorizon = expiryHorizon
        self.durationSec = durationSec
        self.lockedAtEpochSec = lockedAtEpochSec
        self.tradeStartEpochSec = tradeStartEpochSec
        self.targetExpiryEpochSec = targetExpiryEpochSec
        self.referencePrice = referencePrice
        self.atr14 = atr14
        self.payoutDecimal = payoutDecimal
        self.tier = tier
        self.confluencePct = confluencePct
        self.effectiveConfirmations = effectiveConfirmations
        self.strongConfirmations = strongConfirmations
        self.confirmations = confirmations
        self.estimatedWinRate = estimatedWinRate
        self.expectedValue = expectedValue
        self.sampleCount = sampleCount
        self.isDemoWarmupUncalibrated = isDemoWarmupUncalibrated
        self.isRecoveryStep1 = isRecoveryStep1
        self.recommendedStakeFraction = recommendedStakeFraction
        self.recoveryMultiplier = recoveryMultiplier
        self.regime = regime
        self.safeMargin = safeMargin
        self.tickSource = tickSource
        self.promotionStatus = promotionStatus
        self.isShadowOnly = isShadowOnly
        self.rolledToNextCandle = rolledToNextCandle
        self.rationale = rationale
        self.legacyCandidate = legacyCandidate
        self.warmupTier = warmupTier
    }
}
