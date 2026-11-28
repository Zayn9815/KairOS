import Foundation

/// Deterministic bundle of synthesized higher-timeframe closed candles anchored to UTC `Int64` buckets.
public struct HTFSynthesisBundle: Sendable, Equatable {
    public let symbol: String
    public let sessionEpoch: UInt64
    public let barsByTimeframe: [Timeframe: [ClosedCandle]]

    public init(
        symbol: String,
        sessionEpoch: UInt64,
        barsByTimeframe: [Timeframe: [ClosedCandle]]
    ) {
        self.symbol = symbol
        self.sessionEpoch = sessionEpoch
        self.barsByTimeframe = barsByTimeframe
    }

    public func bars(for timeframe: Timeframe) -> [ClosedCandle] {
        barsByTimeframe[timeframe] ?? []
    }
}

/// Pure `Sendable` deterministic UTC candle synthesizer.
///
/// Invariants:
/// - All bucket math uses integer `Int64` seconds anchored to UTC epoch (`bucketOpen = (ts / width) * width`).
/// - Strictly enforces `target.rawValue > source.rawValue && target.rawValue % source.rawValue == 0`.
/// - Emits ONLY strictly closed HTF buckets satisfying `bucketClose <= activeHTFBucket`
///   where `activeHTFBucket = (Int64(floor(serverNow)) / targetSec) * targetSec`.
/// - Always synthesizes `2m / 3m / 5m / 10m / 30m` independent of user `enabledTimeframes`,
///   merging hydrated `MarketDataStore` `5m`/`30m` bars underneath live rollups so `30m` reaches `>= 25` bars.
public struct HTFSynthesizer: Sendable {
    public static let alwaysSynthesizedTimeframes: [Timeframe] = [.m2, .m3, .m5, .m10, .m30]

    public init() {}

    /// Deterministically rolls up chronological `sourceBars` of `sourceTimeframe` into `targetTimeframe`.
    /// Merges any `hydratedBaseBars` (e.g., from `MarketDataStore`) underneath live rollups so
    /// fresh rollups overwrite overlapping buckets while older hydrated history is preserved.
    public func synthesize(
        sourceBars: [ClosedCandle],
        sourceTimeframe: Timeframe,
        into targetTimeframe: Timeframe,
        hydratedBaseBars: [ClosedCandle] = [],
        serverNow: TimeInterval? = nil,
        maxBars: Int = 300
    ) -> [ClosedCandle] {
        let sourceSec = Int64(sourceTimeframe.rawValue)
        let targetSec = Int64(targetTimeframe.rawValue)
        guard targetSec > sourceSec, targetSec % sourceSec == 0 else {
            return hydratedBaseBars
        }

        let effectiveNowSec: Int64
        if let serverNow, serverNow.isFinite, serverNow > 0 {
            effectiveNowSec = Int64(floor(serverNow))
        } else if let lastOpen = sourceBars.last?.openTime {
            effectiveNowSec = Int64(floor(lastOpen)) + sourceSec
        } else {
            return Array(hydratedBaseBars.sorted { $0.openTime < $1.openTime }.suffix(maxBars))
        }

        let activeHTFBucket = (effectiveNowSec / targetSec) * targetSec
        let expectedSubBars = Int(targetSec / sourceSec)
        let minSubBarsRequired = max(1, (expectedSubBars + 1) / 2)

        // Seed map with hydrated bars strictly closed before activeHTFBucket
        var mergedByOpenSec: [Int64: ClosedCandle] = [:]
        for bar in hydratedBaseBars {
            let openSec = (Int64(floor(bar.openTime)) / targetSec) * targetSec
            let closeSec = openSec + targetSec
            guard closeSec <= activeHTFBucket else { continue }
            mergedByOpenSec[openSec] = bar
        }

        // Group source bars into integer UTC HTF buckets
        var grouped: [Int64: [ClosedCandle]] = [:]
        for bar in sourceBars where bar.timeframe == sourceTimeframe {
            guard bar.open.isFinite, bar.high.isFinite, bar.low.isFinite, bar.close.isFinite,
                  bar.open > 0, bar.high > 0, bar.low > 0, bar.close > 0
            else { continue }
            let barOpenSec = Int64(floor(bar.openTime))
            let bucketOpenSec = (barOpenSec / targetSec) * targetSec
            let bucketCloseSec = bucketOpenSec + targetSec
            guard bucketCloseSec <= activeHTFBucket else { continue }
            grouped[bucketOpenSec, default: []].append(bar)
        }

        for bucketOpenSec in grouped.keys.sorted() {
            guard let chunk = grouped[bucketOpenSec]?.sorted(by: { $0.openTime < $1.openTime }),
                  chunk.count >= minSubBarsRequired,
                  let first = chunk.first,
                  let last = chunk.last
            else {
                continue
            }

            var hi = first.high
            var lo = first.low
            var totalTicks = 0
            var hasTicks = false
            for b in chunk {
                if b.high > hi { hi = b.high }
                if b.low < lo { lo = b.low }
                if let tc = b.tickCount {
                    totalTicks += tc
                    hasTicks = true
                }
            }

            let synthesized = ClosedCandle(
                symbol: first.symbol,
                timeframe: targetTimeframe,
                openTime: TimeInterval(bucketOpenSec),
                open: first.open,
                high: max(first.open, last.close, hi),
                low: min(first.open, last.close, lo),
                close: last.close,
                payoutPct: last.payoutPct,
                payoutSource: last.payoutSource,
                priceAtT0: first.priceAtT0,
                priceAtT05: first.priceAtT05,
                priceAtT10: first.priceAtT10,
                priceAtT20: first.priceAtT20,
                second55Price: last.second55Price,
                tickCount: hasTicks ? totalTicks : nil,
                lateWindowStartPrice: last.lateWindowStartPrice,
                lateWindowDurationSec: last.lateWindowDurationSec
            )
            mergedByOpenSec[bucketOpenSec] = synthesized
        }

        let ordered = mergedByOpenSec.keys.sorted().compactMap { mergedByOpenSec[$0] }
        return Array(ordered.suffix(max(1, maxBars)))
    }

    /// Synthesizes the canonical `2m / 3m / 5m / 10m / 30m` HTF set from 1m bars,
    /// merging hydrated `MarketDataStore` `5m`/`30m` bars underneath live rollups.
    public func synthesizeStandardHTFs(
        symbol: String,
        m1Bars: [ClosedCandle],
        hydratedByTimeframe: [Timeframe: [ClosedCandle]] = [:],
        serverNow: TimeInterval? = nil,
        sessionEpoch: UInt64 = 0
    ) -> HTFSynthesisBundle {
        var result: [Timeframe: [ClosedCandle]] = [:]
        for target in Self.alwaysSynthesizedTimeframes {
            let hydrated = hydratedByTimeframe[target] ?? []
            result[target] = synthesize(
                sourceBars: m1Bars,
                sourceTimeframe: .m1,
                into: target,
                hydratedBaseBars: hydrated,
                serverNow: serverNow,
                maxBars: LiveMarketBuffer.candleCapacity(for: target)
            )
        }

        // If 30m still has fewer bars than possible from hydrated 5m bars, also roll up 5m -> 30m
        let current30m = result[.m30] ?? []
        if let bars5m = result[.m5], !bars5m.isEmpty {
            let from5m = synthesize(
                sourceBars: bars5m,
                sourceTimeframe: .m5,
                into: .m30,
                hydratedBaseBars: current30m,
                serverNow: serverNow,
                maxBars: LiveMarketBuffer.candleCapacity(for: .m30)
            )
            if from5m.count >= current30m.count {
                result[.m30] = from5m
            }
        }

        return HTFSynthesisBundle(
            symbol: symbol,
            sessionEpoch: sessionEpoch,
            barsByTimeframe: result
        )
    }
}
