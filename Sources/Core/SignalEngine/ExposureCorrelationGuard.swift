import Foundation

/// Two-layer currency-factor & 60-bar `vDSP` correlation exposure guard.
///
/// - **Focus Mode**: Checks currency-factor conflicts strictly against passively observed
///   open Quotex trades (`orders/opened`).
/// - **Watchlist Mode**: Runs full 9-currency factor decomposition (`USD`, `EUR`, `GBP`, `JPY`,
///   `CHF`, `CAD`, `AUD`, `NZD`, `XAU`; `BASE = +sign`, `QUOTE = -sign`) against both concurrent
///   Watchlist candidates and open Quotex trades, plus rolling 60-bar log-return Pearson correlation
///   clustering whenever `sign_i * sign_j * rho_ij >= +0.65`.
/// - Selects the single top winner per cluster (and single global winner on 1m) ranked by
///   `netEV * toxicPenalty * regime.regimeWeight`.
public struct ExposureCorrelationGuard: ExposureGuarding, Sendable {
    public static let trackedCurrencies: Set<String> = [
        "USD", "EUR", "GBP", "JPY", "CHF", "CAD", "AUD", "NZD", "XAU",
    ]
    public static let correlationClusterThreshold = 0.65

    public init() {}

    public func filterAndSelectWinners(
        candidates: [SignalCandidate],
        scanMode: ScanMode,
        activeOpenTrades: [(symbol: String, direction: TradeDirection)],
        recentLogReturns: [String: ContiguousArray<Double>],
        signalTimeframe: Timeframe,
        minRequiredEV: Double
    ) -> [SignalCandidate] {
        // 1. Hard pre-ranking vetoes (exempt S4 Squeeze Breakout from low-vol pin-risk compression block)
        let eligible = candidates.filter { cand in
            let isS4Exempt = cand.bucket.strategyID == .s4SqueezeBreakout
            guard !cand.regime.isPinRiskBlocked || isS4Exempt else { return false }
            guard cand.regime.chop14 <= 61.8 else { return false }
            if cand.bucket.marketKind == .otc && cand.toxicScore >= OTCToxicPairRadar.toxicAutoSkipThreshold {
                return false
            }
            guard cand.expectedValue >= minRequiredEV else { return false }
            return true
        }

        guard !eligible.isEmpty else { return [] }

        // 2. Sort descending by v1.3 RankScore
        let ranked = eligible.sorted { lhs, rhs in
            if lhs.rankScore != rhs.rankScore { return lhs.rankScore > rhs.rankScore }
            return lhs.expectedValue > rhs.expectedValue
        }

        // 3. Build existing currency exposure signs from open Quotex trades
        var openFactorDirections: [String: Set<Double>] = [:]
        for trade in activeOpenTrades {
            for (currency, sign) in factorExposures(symbol: trade.symbol, direction: trade.direction) {
                openFactorDirections[currency, default: []].insert(sign)
            }
        }

        var selected: [SignalCandidate] = []

        for cand in ranked {
            // Check currency factor conflict against passively observed open trades (both Focus & Watchlist)
            let candFactors = factorExposures(symbol: cand.bucket.symbol, direction: cand.direction)
            let conflictsWithOpenTrade = candFactors.contains { currency, sign in
                if let existing = openFactorDirections[currency] {
                    // Block stacking identical factor exposure OR hedging opposite exposure on same currency
                    return existing.contains(sign) || existing.contains(-sign)
                }
                return false
            }
            if conflictsWithOpenTrade { continue }

            if scanMode == .watchlist {
                // Check currency factor overlap & 60-bar directional correlation cluster against already-selected winners
                let conflictsWithWinner = selected.contains { winner in
                    let winnerFactors = factorExposures(symbol: winner.bucket.symbol, direction: winner.direction)
                    let sharedFactor = candFactors.keys.contains { winnerFactors[$0] != nil }
                    if sharedFactor { return true }

                    if let r1 = recentLogReturns[cand.bucket.symbol],
                       let r2 = recentLogReturns[winner.bucket.symbol]
                    {
                        let rho = VectorIndicators.pearsonCorrelation(r1, r2)
                        let directionalCorr = cand.direction.sign * winner.direction.sign * rho
                        if directionalCorr >= Self.correlationClusterThreshold {
                            return true
                        }
                    }
                    return false
                }
                if conflictsWithWinner { continue }
            }

            selected.append(cand)

            // Single global winner on 1m or in Focus Mode
            if signalTimeframe == .m1 || scanMode == .focus {
                break
            }
        }

        return selected
    }

    public func factorExposures(symbol: String, direction: TradeDirection) -> [String: Double] {
        let clean = ExternalFeedsClient.cleanCurrencyPair(symbol)
        guard clean.count >= 6 else { return [:] }
        let base = String(clean.prefix(3))
        let quote = String(clean.dropFirst(3).prefix(3))
        var exposures: [String: Double] = [:]
        if Self.trackedCurrencies.contains(base) {
            exposures[base] = direction.sign
        }
        if Self.trackedCurrencies.contains(quote) {
            exposures[quote] = -direction.sign
        }
        return exposures
    }
}
