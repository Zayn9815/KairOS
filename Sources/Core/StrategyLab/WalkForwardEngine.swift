import Foundation
import GRDB

/// On-device Purged & Embargoed Walk-Forward Strategy Lab engine.
///
/// Runs off-main over a lock-free GRDB WAL snapshot (`marketDBPool.makeSnapshotPool()`):
/// - Cross-symbol pooling across all selected symbols sharing `PooledStrategyKey`.
/// - Grades strictly on resolved `effectiveExpiryHorizon` inside runtime `verifiedExpirySlots`.
/// - Surfaces explicit `"Gates skipped in replay"` transparency notice.
/// - Hard-gates `"Insufficient data"` whenever OOS trades `< 200` OR `CURRENT_CANDLE` lacks
///   real recorded post-open tick checkpoints (`priceAtT0..T20`).
/// - Evaluates `[0.0, 0.5, 1.0, 2.0]` tap-lag seconds and `[0.75, 0.80, 0.82, 0.85, 0.90]`
///   payout tiers + Politis-Romano Stationary Block Bootstrap (`P95 MDD <= 25%`).
public actor WalkForwardEngine {
    public static let minimumOOSTrades = 200
    public static let maxAllowedBootstrapP95MDD = 0.25
    public static let skippedReplayGates: [String] = [
        "ForexFactory news blackout",
        "Deriv/OANDA anomaly veto",
        "OTC crowd sentiment",
    ]

    private let databasePools: DatabasePools

    public init(databasePools: DatabasePools) {
        self.databasePools = databasePools
    }

    public func run(
        config: WalkForwardConfig,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) async throws -> WalkForwardOutcome {
        let effectiveHorizon = config.pooledKey.expiryHorizon.resolved(against: verifiedExpirySlots)
        let snapshotPool = try databasePools.makeMarketSnapshotPool()

        // Load candles per symbol from lock-free snapshot
        var candlesBySymbol: [String: [ClosedCandle]] = [:]
        for symbol in config.symbols {
            let rows = try snapshotPool.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                    SELECT symbol, timeframe_sec, open_time, open, high, low, close,
                           payout_pct, payout_source,
                           price_at_t0, price_at_t05, price_at_t10, price_at_t20, second_55_price
                    FROM closed_candles
                    WHERE symbol = ? AND timeframe_sec = ?
                    ORDER BY open_time ASC
                    """,
                    arguments: [symbol, config.signalTimeframe.rawValue]
                )
            }
            let decoded: [ClosedCandle] = rows.compactMap { row in
                guard
                    let tf = Timeframe(rawValue: row["timeframe_sec"] as Int),
                    let ps = PayoutSource(rawValue: row["payout_source"] as String)
                else { return nil }
                return ClosedCandle(
                    symbol: row["symbol"],
                    timeframe: tf,
                    openTime: row["open_time"],
                    open: row["open"],
                    high: row["high"],
                    low: row["low"],
                    close: row["close"],
                    payoutPct: row["payout_pct"],
                    payoutSource: ps,
                    priceAtT0: row["price_at_t0"],
                    priceAtT05: row["price_at_t05"],
                    priceAtT10: row["price_at_t10"],
                    priceAtT20: row["price_at_t20"],
                    second55Price: row["second_55_price"]
                )
            }
            if !decoded.isEmpty {
                candlesBySymbol[symbol] = decoded
            }
        }

        return Self.evaluatePooledCandles(
            candlesBySymbol: candlesBySymbol,
            config: config,
            effectiveHorizon: effectiveHorizon
        )
    }

    /// Pure deterministic evaluation core (directly testable without SQLite).
    public static func evaluatePooledCandles(
        candlesBySymbol: [String: [ClosedCandle]],
        config: WalkForwardConfig,
        effectiveHorizon: ExpiryHorizon
    ) -> WalkForwardOutcome {
        let expirySteps = max(1, effectiveHorizon.rawValue / config.signalTimeframe.rawValue)
        let purgeBars = max(1, effectiveHorizon.purgeBarsOnM1 / max(1, config.signalTimeframe.rawValue / 60))
        let embargoBars = max(purgeBars, 10)
        let folds = max(2, config.folds)

        struct SimulatedTrade {
            let foldIndex: Int
            let direction: TradeDirection
            let payoutDecimal: Double
            let usedSyntheticPayout: Bool
            let entryByLag: [Double: Double]
            let expiryClose: Double
        }

        var allTrades: [SimulatedTrade] = []
        var anySynthetic = false
        var missingCheckpointsCount = 0
        var totalCandidateBarsChecked = 0

        let htfSynth = HTFSynthesizer()

        for (_, rawCandles) in candlesBySymbol.sorted(by: { $0.key < $1.key }) {
            guard rawCandles.count >= 240 else { continue }
            let total = rawCandles.count
            let foldSpan = max(20, (total - 200) / folds)

            for fold in 0..<folds {
                let testStart = 200 + fold * foldSpan + purgeBars
                let testEnd = min(total - expirySteps - 1, 200 + (fold + 1) * foldSpan - embargoBars)
                guard testStart < testEnd else { continue }

                for idx in testStart..<testEnd {
                    let prefix = Array(rawCandles[0...idx])
                    let regime = RegimeClassifier.classify(
                        candles: prefix,
                        timeframe: config.signalTimeframe,
                        marketKind: config.pooledKey.marketKind
                    )
                    guard !regime.isPinRiskBlocked else { continue }

                    let htfMap: [Timeframe: [ClosedCandle]]
                    if config.signalTimeframe == .m1 {
                        let bundle = htfSynth.synthesizeStandardHTFs(
                            symbol: rawCandles[idx].symbol,
                            m1Bars: prefix,
                            serverNow: rawCandles[idx].openTime + Double(config.signalTimeframe.rawValue)
                        )
                        htfMap = bundle.barsByTimeframe
                    } else {
                        htfMap = [:]
                    }

                    let proposal: TechnicalSetupProposal?
                    switch config.pooledKey.marketKind {
                    case .live:
                        proposal = LiveStrategyEngine.evaluate(
                            candles: prefix,
                            timeframe: config.signalTimeframe,
                            regime: regime,
                            htfCandlesByTimeframe: htfMap
                        )
                    case .otc:
                        let toxic = OTCToxicPairRadar.evaluate(
                            symbol: rawCandles[idx].symbol,
                            candles: prefix,
                            chop14: regime.chop14,
                            tickJitterCV: 0.25,
                            currentTurboPayoutPct: rawCandles[idx].payoutPct ?? 85.0,
                            recentPayoutCapturesLast10m: []
                        )
                        let atr = VectorIndicators.wilderATR(candles: prefix, period: 14).last ?? 0.0005
                        let crowd = OTCCrowdTrapShield.evaluate(
                            symbol: rawCandles[idx].symbol,
                            payoutDecimal: (rawCandles[idx].payoutPct ?? 85.0) / 100.0,
                            crowdCallRatio: nil,
                            currentPrice: rawCandles[idx].close,
                            atr14: atr,
                            l5rRate: toxic.l5rRate
                        )
                        proposal = OTCStrategyEngine.evaluate(
                            candles: prefix,
                            timeframe: config.signalTimeframe,
                            regime: regime,
                            toxicReading: toxic,
                            crowdTrapReading: crowd,
                            htfCandlesByTimeframe: htfMap
                        )
                    }

                    guard let prop = proposal, prop.strategyID == config.pooledKey.strategyID else {
                        continue
                    }

                    totalCandidateBarsChecked += 1
                    let entryBar = rawCandles[idx + (config.pooledKey.entryMode == .nextCandle ? 1 : 0)]
                    let expiryBar = rawCandles[min(total - 1, idx + expirySteps)]

                    if config.pooledKey.entryMode == .currentCandle && !entryBar.hasIntrabarCheckpoints {
                        missingCheckpointsCount += 1
                        continue
                    }

                    let p0 = entryBar.priceAtT0 ?? entryBar.open
                    let p05 = entryBar.priceAtT05 ?? p0
                    let p10 = entryBar.priceAtT10 ?? p05
                    let p20 = entryBar.priceAtT20 ?? p10

                    let payoutDec: Double
                    let isSynth: Bool
                    if let livePct = entryBar.payoutPct, entryBar.payoutSource == .liveCaptured {
                        payoutDec = livePct / 100.0
                        isSynth = false
                    } else {
                        payoutDec = config.pooledKey.marketKind == .otc ? 0.85 : 0.82
                        isSynth = true
                        anySynthetic = true
                    }

                    allTrades.append(
                        SimulatedTrade(
                            foldIndex: fold,
                            direction: prop.direction,
                            payoutDecimal: payoutDec,
                            usedSyntheticPayout: isSynth,
                            entryByLag: [0.0: p0, 0.5: p05, 1.0: p10, 2.0: p20],
                            expiryClose: expiryBar.close
                        )
                    )
                }
            }
        }

        if config.pooledKey.entryMode == .currentCandle && allTrades.isEmpty && missingCheckpointsCount > 0 {
            return .insufficientData(
                reason: "Insufficient data: CURRENT_CANDLE replay requires recorded post-open tick checkpoints (priceAtT0..T20).",
                oosTradeCount: 0
            )
        }

        guard allTrades.count >= Self.minimumOOSTrades else {
            return .insufficientData(
                reason: "Insufficient data: \(allTrades.count) pooled regime-gated OOS trades collected (minimum \(Self.minimumOOSTrades) required).",
                oosTradeCount: allTrades.count
            )
        }

        // Compute tap-lag EV grid
        var evByTapLag: [Double: Double] = [:]
        for lag in config.tapLagSeconds {
            var totalEV = 0.0
            var nonTie = 0
            for t in allTrades {
                let entry = t.entryByLag[lag] ?? t.entryByLag[0.0] ?? t.expiryClose
                let delta = t.expiryClose - entry
                if abs(delta) <= 1e-12 { continue }
                nonTie += 1
                let won = (t.direction == .call) ? (delta > 0) : (delta < 0)
                totalEV += won ? t.payoutDecimal : -1.0
            }
            evByTapLag[lag] = nonTie > 0 ? totalEV / Double(nonTie) : -1.0
        }

        // Compute payout stress matrix at benchmark lag (1.0s for <=300s, 2.0s for >=600s)
        let benchmarkLag: Double = effectiveHorizon.rawValue <= 300 ? 1.0 : 2.0
        var winsAtBenchmark = 0
        var nonTieAtBenchmark = 0
        var benchmarkReturns: [Double] = []
        benchmarkReturns.reserveCapacity(allTrades.count)
        var foldReturns: [Int: [Double]] = [:]

        for t in allTrades {
            let entry = t.entryByLag[benchmarkLag] ?? t.entryByLag[0.0] ?? t.expiryClose
            let delta = t.expiryClose - entry
            if abs(delta) <= 1e-12 { continue }
            nonTieAtBenchmark += 1
            let won = (t.direction == .call) ? (delta > 0) : (delta < 0)
            if won { winsAtBenchmark += 1 }
            let ret = won ? t.payoutDecimal : -1.0
            benchmarkReturns.append(ret)
            foldReturns[t.foldIndex, default: []].append(ret)
        }

        let oosWinRate = nonTieAtBenchmark > 0 ? Double(winsAtBenchmark) / Double(nonTieAtBenchmark) : 0.0
        let wilson = ShadowSignalStore.wilson95Interval(wins: winsAtBenchmark, trials: nonTieAtBenchmark)

        var evByPayoutTier: [Double: Double] = [:]
        for tier in config.payoutTiers {
            evByPayoutTier[tier] = (oosWinRate * tier) - (1.0 - oosWinRate)
        }

        let positiveFolds = foldReturns.values.filter { arr in
            guard !arr.isEmpty else { return false }
            return (arr.reduce(0, +) / Double(arr.count)) > 0
        }.count
        let positiveFoldRatio = foldReturns.isEmpty ? 0.0 : Double(positiveFolds) / Double(foldReturns.count)

        let bootstrap = BlockBootstrapSimulator.simulate(
            tradeReturns: benchmarkReturns,
            paths: config.bootstrapPaths,
            tradesPerPath: 250,
            meanBlockLength: config.meanBlockLength
        )

        let requiredLagEV: Double = StatisticalCalibration.normalMinEV
        let actualLagEV = evByTapLag[benchmarkLag] ?? -1.0
        let passesGate = nonTieAtBenchmark >= Self.minimumOOSTrades
            && actualLagEV >= requiredLagEV
            && bootstrap.p95MaxDrawdown <= Self.maxAllowedBootstrapP95MDD

        return .completed(
            WalkForwardReport(
                pooledKey: config.pooledKey,
                effectiveExpiryHorizon: effectiveHorizon,
                oosTradeCount: nonTieAtBenchmark,
                oosWinRate: oosWinRate,
                wilsonLower95: wilson.lower,
                usedSyntheticPayouts: anySynthetic,
                skippedGatesNotice: Self.skippedReplayGates,
                evByTapLag: evByTapLag,
                evByPayoutTier: evByPayoutTier,
                positiveFoldRatio: positiveFoldRatio,
                bootstrapP50MDD: bootstrap.p50MaxDrawdown,
                bootstrapP95MDD: bootstrap.p95MaxDrawdown,
                bootstrapP99MDD: bootstrap.p99MaxDrawdown,
                bootstrapP99LossStreak: bootstrap.p99MaxLosingStreak,
                probabilityDD20Pct: bootstrap.probabilityDDAtLeast20Pct,
                passesDemoPromotionGate: passesGate
            )
        )
    }

    /// Formats a Strategy Lab report as CSV ready for `Documents/Exports/`.
    public static func exportCSV(report: WalkForwardReport) -> String {
        var lines: [String] = []
        lines.append("metric,value")
        lines.append("strategy,\(report.pooledKey.strategyID.rawValue)")
        lines.append("market,\(report.pooledKey.marketKind.rawValue)")
        lines.append("effective_expiry,\(report.effectiveExpiryHorizon.displayLabel)")
        lines.append("entry_mode,\(report.pooledKey.entryMode.rawValue)")
        lines.append("oos_trades,\(report.oosTradeCount)")
        lines.append("oos_win_rate,\(String(format: "%.4f", report.oosWinRate))")
        lines.append("wilson_lower_95,\(String(format: "%.4f", report.wilsonLower95))")
        lines.append("used_synthetic_payouts,\(report.usedSyntheticPayouts)")
        lines.append("positive_fold_ratio,\(String(format: "%.4f", report.positiveFoldRatio))")
        lines.append("bootstrap_p50_mdd,\(String(format: "%.4f", report.bootstrapP50MDD))")
        lines.append("bootstrap_p95_mdd,\(String(format: "%.4f", report.bootstrapP95MDD))")
        lines.append("bootstrap_p99_mdd,\(String(format: "%.4f", report.bootstrapP99MDD))")
        lines.append("bootstrap_p99_loss_streak,\(report.bootstrapP99LossStreak)")
        lines.append("prob_dd_ge_20pct,\(String(format: "%.4f", report.probabilityDD20Pct))")
        lines.append("passes_demo_gate,\(report.passesDemoPromotionGate)")
        for lag in report.evByTapLag.keys.sorted() {
            lines.append("ev_lag_\(lag)s,\(String(format: "%.5f", report.evByTapLag[lag] ?? 0))")
        }
        for tier in report.evByPayoutTier.keys.sorted() {
            lines.append("ev_payout_\(Int(tier * 100))pct,\(String(format: "%.5f", report.evByPayoutTier[tier] ?? 0))")
        }
        return lines.joined(separator: "\n")
    }
}
