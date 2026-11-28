import Foundation

/// Lazy per-selected-pair 220-bar history warm-start coordinator.
///
/// Strategy (Sniffer-Reuse First):
/// 1. Listens passively for `history/load` responses the Quotex page already fetches when opening a chart,
///    persisting closed bars with `payoutSource = .syntheticFallback` and `payoutPct = nil`.
/// 2. If local GRDB holds < 220 closed bars for an enabled higher timeframe (5m/30m/1h), deterministically
///    resamples verified local 1m bars and persists them.
/// 3. Only if outbound market-data requests are explicitly opted in (`enableExperimentalMarketDataSubscriptions`),
///    dispatches up to 2 concurrent `history/load` workers keyed by `(symbol, index)`.
public actor DeepHistoryPaginator {
    public static let warmStartTargetBars = 220
    public static let maxConcurrentWorkers = 2

    private let marketDataStore: MarketDataStore
    private let socketActor: QuotexSocketActor
    private var inFlightKeys: Set<String> = []

    public init(marketDataStore: MarketDataStore, socketActor: QuotexSocketActor) {
        self.marketDataStore = marketDataStore
        self.socketActor = socketActor
    }

    /// Persists passively captured `history/load` chunks from the sniffer and triggers
    /// higher-timeframe resampling if helpful.
    public func ingestPassiveHistoryChunk(
        symbol: String,
        timeframe: Timeframe,
        bars: [ClosedCandle]
    ) async throws {
        guard !bars.isEmpty else { return }
        try await marketDataStore.upsertCandles(bars)
    }

    /// Ensures a newly selected pair has up to 220 closed bars across its enabled timeframes
    /// using local resampling first and opt-in paginated requests second.
    public func warmStartPairIfNeeded(
        symbol: String,
        enabledTimeframes: Set<Timeframe>,
        allowOutboundHistoryRequests: Bool
    ) async {
        for tf in enabledTimeframes.sorted() {
            let existing = (try? await marketDataStore.candleCount(symbol: symbol, timeframe: tf)) ?? 0
            if existing >= Self.warmStartTargetBars {
                continue
            }

            // Resample from verified local 1m candles first (zero network overhead)
            if tf.rawValue > Timeframe.m1.rawValue {
                if let m1Bars = try? await marketDataStore.fetchCandles(symbol: symbol, timeframe: .m1, limit: 25_000),
                   !m1Bars.isEmpty
                {
                    let resampled = Self.resampleM1Candles(m1Bars, into: tf)
                    if !resampled.isEmpty {
                        try? await marketDataStore.upsertCandles(resampled)
                    }
                }
            }

            let afterResample = (try? await marketDataStore.candleCount(symbol: symbol, timeframe: tf)) ?? 0
            if afterResample >= Self.warmStartTargetBars || !allowOutboundHistoryRequests {
                continue
            }

            let key = "\(symbol):\(tf.rawValue)"
            guard !inFlightKeys.contains(key), inFlightKeys.count < Self.maxConcurrentWorkers else {
                continue
            }
            inFlightKeys.insert(key)

            let offset = Self.defaultOffsetSeconds(for: tf)
            let centisecondsIndex = Int64(Date().timeIntervalSince1970 * 100.0)
            await socketActor.requestHistoryChunk(
                symbol: symbol,
                periodSeconds: tf.rawValue,
                offsetSeconds: offset,
                indexCentiseconds: centisecondsIndex,
                enabledByUser: allowOutboundHistoryRequests
            )

            inFlightKeys.remove(key)
        }
    }

    public static func defaultOffsetSeconds(for timeframe: Timeframe) -> Int {
        switch timeframe {
        case .s5: return 600
        case .s30: return 1_800
        case .m1: return 3_600
        case .m2: return 7_200
        case .m3: return 10_800
        case .m5: return 15_000
        case .m10: return 30_000
        case .m30: return 90_000
        case .h1: return 180_000
        }
    }

    /// Deterministically resamples chronological 1m closed candles into a higher timeframe bucket.
    public static func resampleM1Candles(_ m1Bars: [ClosedCandle], into target: Timeframe) -> [ClosedCandle] {
        guard target.rawValue > Timeframe.m1.rawValue, !m1Bars.isEmpty else { return [] }
        let bucketWidth = TimeInterval(target.rawValue)
        let requiredM1Count = target.rawValue / 60

        var grouped: [TimeInterval: [ClosedCandle]] = [:]
        for bar in m1Bars {
            let bucketStart = floor(bar.openTime / bucketWidth) * bucketWidth
            grouped[bucketStart, default: []].append(bar)
        }

        var result: [ClosedCandle] = []
        for bucketStart in grouped.keys.sorted() {
            guard let chunk = grouped[bucketStart]?.sorted(by: { $0.openTime < $1.openTime }),
                  chunk.count >= max(1, requiredM1Count / 2),
                  let first = chunk.first,
                  let last = chunk.last
            else {
                continue
            }
            let high = chunk.map(\.high).max() ?? first.high
            let low = chunk.map(\.low).min() ?? first.low
            result.append(
                ClosedCandle(
                    symbol: first.symbol,
                    timeframe: target,
                    openTime: bucketStart,
                    open: first.open,
                    high: high,
                    low: low,
                    close: last.close,
                    payoutPct: nil,
                    payoutSource: .syntheticFallback
                )
            )
        }
        return result
    }
}
