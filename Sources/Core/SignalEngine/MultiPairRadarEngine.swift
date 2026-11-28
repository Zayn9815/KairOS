import Foundation

public enum RadarFreshnessTier: String, Sendable, Codable, Equatable {
    /// Active WKWebView chart or Watchlist Live FX/XAU with >= 30 closed bars.
    case liveScored
    /// Instrument from `instruments/list` without live bar depth yet (1-tap `switchChartToAsset`).
    case payoutOnlyUnscanned
}

public enum PairQualityBand: String, Sendable, Codable, Equatable {
    /// Score >= 78 (standard N_eff >= 3 eligible).
    case prime
    /// Score 65...77 (elevated N_eff >= 4 required).
    case watchlist
    /// Score < 65 (avoid / auto-skip).
    case avoid
    /// Unscanned (payout-only listing).
    case unscanned
}

public struct PairRadarEntry: Sendable, Equatable, Identifiable {
    public var id: String { symbol }
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let freshnessTier: RadarFreshnessTier
    public let isOpen: Bool
    public let payoutPct: Double
    /// 0...100 for `.liveScored`; `nil` for `.payoutOnlyUnscanned`.
    public let pairQualityScore: Int?
    public let qualityBand: PairQualityBand
    public let rankScore: Double
    public let regime: MarketRegime?
    public let effectiveConfirmations: Int
    public let signalDirection: TradeDirection?
    public let confluenceTier: ConfluenceTier?
    public let barsLoaded: Int
    public let tickSource: TickSource?

    public init(
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        freshnessTier: RadarFreshnessTier,
        isOpen: Bool,
        payoutPct: Double,
        pairQualityScore: Int?,
        qualityBand: PairQualityBand,
        rankScore: Double,
        regime: MarketRegime? = nil,
        effectiveConfirmations: Int = 0,
        signalDirection: TradeDirection? = nil,
        confluenceTier: ConfluenceTier? = nil,
        barsLoaded: Int = 0,
        tickSource: TickSource? = nil
    ) {
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.freshnessTier = freshnessTier
        self.isOpen = isOpen
        self.payoutPct = payoutPct
        self.pairQualityScore = pairQualityScore
        self.qualityBand = qualityBand
        self.rankScore = rankScore
        self.regime = regime
        self.effectiveConfirmations = effectiveConfirmations
        self.signalDirection = signalDirection
        self.confluenceTier = confluenceTier
        self.barsLoaded = barsLoaded
        self.tickSource = tickSource
    }
}

public struct LiveScoredPairInput: Sendable {
    public let instrument: InstrumentInfo
    public let barsLoaded: Int
    public let tickSource: TickSource
    public let regime: RegimeSnapshot
    public let quant: QuantMathSnapshot
    public let toxicScore: Double
    public let walkForwardSampleCount: Int
    public let walkForwardWinRate: Double?
    public let confluence: ConfluenceEvaluation?
    public let candidate: SignalCandidate?

    public init(
        instrument: InstrumentInfo,
        barsLoaded: Int,
        tickSource: TickSource,
        regime: RegimeSnapshot,
        quant: QuantMathSnapshot,
        toxicScore: Double,
        walkForwardSampleCount: Int,
        walkForwardWinRate: Double?,
        confluence: ConfluenceEvaluation?,
        candidate: SignalCandidate?
    ) {
        self.instrument = instrument
        self.barsLoaded = barsLoaded
        self.tickSource = tickSource
        self.regime = regime
        self.quant = quant
        self.toxicScore = toxicScore
        self.walkForwardSampleCount = walkForwardSampleCount
        self.walkForwardWinRate = walkForwardWinRate
        self.confluence = confluence
        self.candidate = candidate
    }
}

/// KairOS v2 Multi-Pair Opportunity Radar Engine.
///
/// Ranks instruments across two freshness tiers:
/// - **Live-Scored**: Active chart + Watchlist Live FX/XAU with `>= 30` bars (`0–100` PairQualityScore:
///   Prime `>= 78`, Watchlist `65–77` requiring `N_eff >= 4`, Avoid `< 65`, neutral `10/20` WF prior for `N < 30`).
/// - **Payout-Only / Unscanned**: Open `instruments/list` pairs sorted by payout for 1-tap `switchChartToAsset`.
/// Enforces 3-minute per-symbol alert cooldown, 30-second currency-cluster deduplication, and `ExposureCorrelationGuard`.
public actor MultiPairRadarEngine {
    public static let primeThreshold = 78
    public static let watchlistThreshold = 65
    public static let symbolAlertCooldownSec: TimeInterval = 180.0
    public static let clusterDedupWindowSec: TimeInterval = 30.0

    private let exposureGuard: ExposureCorrelationGuard
    private var lastAlertEpochBySymbol: [String: TimeInterval] = [:]
    private var lastClusterAlertEpochByCurrency: [String: TimeInterval] = [:]

    public init(exposureGuard: ExposureCorrelationGuard = ExposureCorrelationGuard()) {
        self.exposureGuard = exposureGuard
    }

    /// Computes the deterministic 0–100 `PairQualityScore` for a Live-Scored instrument (`barsLoaded >= 30`).
    /// Breakdown: Payout (25) + Regime Clarity (25) + Volatility/Entropy Cleanliness (15)
    /// + OTC Cleanliness / Live Liquidity (15) + Walk-Forward Edge (20, neutral 10/20 when N < 30).
    public static func computePairQualityScore(
        payoutPct: Double,
        minPayoutPct: Double,
        marketKind: MarketKind,
        regime: RegimeSnapshot,
        quant: QuantMathSnapshot,
        toxicScore: Double,
        walkForwardSampleCount: Int,
        walkForwardWinRate: Double?
    ) -> Int {
        // 1. Payout Score (0...25)
        let payoutScore: Double
        if payoutPct < minPayoutPct {
            payoutScore = max(0.0, 12.0 * (payoutPct / max(1.0, minPayoutPct)))
        } else {
            payoutScore = min(25.0, 15.0 + ((payoutPct - minPayoutPct) / 12.0) * 10.0)
        }

        // 2. Regime Clarity (0...25)
        let regimeScore: Double
        switch regime.regime {
        case .trending:
            regimeScore = regime.chop14 < 38.2 ? 25.0 : 20.0
        case .meanReverting:
            regimeScore = (regime.ouHalfLifeBars ?? 10.0) <= 5.0 ? 24.0 : 19.0
        case .chopOrRandomWalk:
            regimeScore = 8.0
        }

        // 3. Volatility / Entropy Cleanliness (0...15)
        var cleanScore = 15.0
        if quant.volatility.isVolatilityKillSwitch || quant.entropy.isHardVetoed {
            cleanScore = 0.0
        } else {
            if quant.volatility.vrr > 1.80 { cleanScore -= 6.0 }
            if quant.volatility.vrr < 0.65 { cleanScore -= 3.0 }
            if quant.entropy.normalizedEntropy > 0.86 { cleanScore -= 4.0 }
            if regime.isPinRiskBlocked { cleanScore -= 6.0 }
        }
        cleanScore = max(0.0, cleanScore)

        // 4. OTC Cleanliness / Live Session Quality (0...15)
        let marketScore: Double
        if marketKind == .otc {
            marketScore = max(0.0, 15.0 * (1.0 - min(1.0, toxicScore / 75.0)))
        } else {
            switch regime.session {
            case .londonNYOverlap: marketScore = 15.0
            case .london, .lateNY: marketScore = 13.0
            case .asian: marketScore = 11.0
            case .rolloverBlackout: marketScore = 0.0
            }
        }

        // 5. Walk-Forward Edge (0...20; neutral 10/20 prior when N < 30)
        let wfScore: Double
        if walkForwardSampleCount < StatisticalCalibration.minCalibratedSampleCount {
            wfScore = 10.0
        } else if let wr = walkForwardWinRate, wr.isFinite {
            let pBE = 1.0 / (1.0 + max(0.01, payoutPct / 100.0))
            let edge = wr - pBE
            wfScore = max(0.0, min(20.0, 10.0 + edge * 100.0))
        } else {
            wfScore = 10.0
        }

        let total = payoutScore + regimeScore + cleanScore + marketScore + wfScore
        return max(0, min(100, Int(total.rounded())))
    }

    public static func qualityBand(for score: Int) -> PairQualityBand {
        if score >= primeThreshold { return .prime }
        if score >= watchlistThreshold { return .watchlist }
        return .avoid
    }

    /// Builds the ranked radar snapshot separating Live-Scored pairs from Payout-Only/Unscanned pairs.
    public func buildRadarEntries(
        liveScoredInputs: [LiveScoredPairInput],
        allInstruments: [InstrumentInfo],
        minPayoutRatio: Double = BinaryExpiryCalculator.defaultMinPayoutRatio,
        horizonForPayout: ExpiryHorizon = .s60,
        fastStartMinBars: Int = 15
    ) -> [PairRadarEntry] {
        let minBars = max(10, min(20, fastStartMinBars))
        let minPayoutPct = minPayoutRatio * 100.0
        var scoredSymbols: Set<String> = []
        var liveEntries: [PairRadarEntry] = []

        for input in liveScoredInputs where input.barsLoaded >= minBars {
            let sym = input.instrument.symbol
            scoredSymbols.insert(sym)
            let payoutPct = horizonForPayout.usesTurboPayout
                ? input.instrument.turboPayoutPct
                : input.instrument.standardPayoutPct

            let qScore = Self.computePairQualityScore(
                payoutPct: payoutPct,
                minPayoutPct: minPayoutPct,
                marketKind: input.instrument.marketKind,
                regime: input.regime,
                quant: input.quant,
                toxicScore: input.toxicScore,
                walkForwardSampleCount: input.walkForwardSampleCount,
                walkForwardWinRate: input.walkForwardWinRate
            )
            let band = Self.qualityBand(for: qScore)
            let rank = input.candidate?.rankScore ?? (Double(qScore) / 1000.0)

            liveEntries.append(
                PairRadarEntry(
                    symbol: sym,
                    displayName: input.instrument.displayName,
                    marketKind: input.instrument.marketKind,
                    freshnessTier: .liveScored,
                    isOpen: input.instrument.isOpen,
                    payoutPct: payoutPct,
                    pairQualityScore: qScore,
                    qualityBand: band,
                    rankScore: rank,
                    regime: input.regime.regime,
                    effectiveConfirmations: input.confluence?.effectiveConfirmations ?? 0,
                    signalDirection: input.confluence?.direction,
                    confluenceTier: input.confluence?.tier,
                    barsLoaded: input.barsLoaded,
                    tickSource: input.tickSource
                )
            )
        }

        // Sort Live-Scored descending by (PairQualityScore, rankScore)
        liveEntries.sort { lhs, rhs in
            let lScore = lhs.pairQualityScore ?? -1
            let rScore = rhs.pairQualityScore ?? -1
            if lScore != rScore { return lScore > rScore }
            if lhs.rankScore != rhs.rankScore { return lhs.rankScore > rhs.rankScore }
            return lhs.symbol < rhs.symbol
        }

        // Build Payout-Only / Unscanned entries from remaining instruments
        var unscannedEntries: [PairRadarEntry] = []
        for inst in allInstruments where !scoredSymbols.contains(inst.symbol) && inst.isOpen {
            let payoutPct = horizonForPayout.usesTurboPayout ? inst.turboPayoutPct : inst.standardPayoutPct
            unscannedEntries.append(
                PairRadarEntry(
                    symbol: inst.symbol,
                    displayName: inst.displayName,
                    marketKind: inst.marketKind,
                    freshnessTier: .payoutOnlyUnscanned,
                    isOpen: inst.isOpen,
                    payoutPct: payoutPct,
                    pairQualityScore: nil,
                    qualityBand: .unscanned,
                    rankScore: 0.0
                )
            )
        }
        unscannedEntries.sort { lhs, rhs in
            if lhs.payoutPct != rhs.payoutPct { return lhs.payoutPct > rhs.payoutPct }
            return lhs.symbol < rhs.symbol
        }

        return liveEntries + unscannedEntries
    }

    /// Selects alert-eligible winners after sorting by `(PairQualityScore, rankScore)`, enforcing:
    /// - Watchlist band (`65...77`) requires `N_eff >= 4`; Avoid (`< 65`) is dropped;
    /// - 3-minute per-symbol alert cooldown (`180s`);
    /// - 30-second currency-cluster deduplication (`30s`);
    /// - `ExposureCorrelationGuard` factor + 60-bar Pearson correlation filtering.
    public func selectAlertableWinners(
        scoredCandidates: [(candidate: SignalCandidate, pairQualityScore: Int, effectiveConfirmations: Int)],
        scanMode: ScanMode,
        activeOpenTrades: [(symbol: String, direction: TradeDirection)],
        recentLogReturns: [String: ContiguousArray<Double>],
        signalTimeframe: Timeframe,
        minRequiredEV: Double,
        nowServerEpoch: TimeInterval
    ) -> [SignalCandidate] {
        // 1. Quality-band & cooldown / cluster-dedup pre-filter sorted by (PairQualityScore, rankScore)
        let preSorted = scoredCandidates
            .filter { entry in
                if entry.pairQualityScore < Self.watchlistThreshold { return false }
                if entry.pairQualityScore < Self.primeThreshold && entry.effectiveConfirmations < 4 { return false }
                if let lastSym = lastAlertEpochBySymbol[entry.candidate.bucket.symbol],
                   (nowServerEpoch - lastSym) < Self.symbolAlertCooldownSec
                {
                    return false
                }
                let factors = exposureGuard.factorExposures(
                    symbol: entry.candidate.bucket.symbol,
                    direction: entry.candidate.direction
                )
                for currency in factors.keys {
                    if let lastCluster = lastClusterAlertEpochByCurrency[currency],
                       (nowServerEpoch - lastCluster) < Self.clusterDedupWindowSec
                    {
                        return false
                    }
                }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.pairQualityScore != rhs.pairQualityScore {
                    return lhs.pairQualityScore > rhs.pairQualityScore
                }
                if lhs.candidate.rankScore != rhs.candidate.rankScore {
                    return lhs.candidate.rankScore > rhs.candidate.rankScore
                }
                return lhs.candidate.expectedValue > rhs.candidate.expectedValue
            }

        guard !preSorted.isEmpty else { return [] }

        // 2. Apply ExposureCorrelationGuard factor & 60-bar correlation cluster filtering
        let winners = exposureGuard.filterAndSelectWinners(
            candidates: preSorted.map(\.candidate),
            scanMode: scanMode,
            activeOpenTrades: activeOpenTrades,
            recentLogReturns: recentLogReturns,
            signalTimeframe: signalTimeframe,
            minRequiredEV: minRequiredEV
        )

        // 3. Record cooldown & cluster dedup timestamps for selected winners
        for win in winners {
            lastAlertEpochBySymbol[win.bucket.symbol] = nowServerEpoch
            let factors = exposureGuard.factorExposures(symbol: win.bucket.symbol, direction: win.direction)
            for currency in factors.keys {
                lastClusterAlertEpochByCurrency[currency] = nowServerEpoch
            }
        }
        return winners
    }

    public func pruneSymbol(_ symbol: String) {
        lastAlertEpochBySymbol.removeValue(forKey: symbol)
    }

    public func resetCooldowns() {
        lastAlertEpochBySymbol.removeAll(keepingCapacity: true)
        lastClusterAlertEpochByCurrency.removeAll(keepingCapacity: true)
    }
}
