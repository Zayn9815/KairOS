import Foundation

public struct FormingCandle: Sendable, Equatable {
    public let symbol: String
    public let timeframe: Timeframe
    public let openTime: TimeInterval
    public var open: Double
    public var high: Double
    public var low: Double
    public var close: Double
    public var priceAtT0: Double?
    public var priceAtT05: Double?
    public var priceAtT10: Double?
    public var priceAtT20: Double?
    public var second55Price: Double?
    public var tickCount: Int

    public func asPreviewClosedCandle(payoutPct: Double?, payoutSource: PayoutSource) -> ClosedCandle {
        ClosedCandle(
            symbol: symbol,
            timeframe: timeframe,
            openTime: openTime,
            open: open,
            high: high,
            low: low,
            close: close,
            payoutPct: payoutPct,
            payoutSource: payoutSource,
            priceAtT0: priceAtT0,
            priceAtT05: priceAtT05,
            priceAtT10: priceAtT10,
            priceAtT20: priceAtT20,
            second55Price: second55Price
        )
    }
}

/// Per-selected-pair actor enforcing zero-compute gating for disabled timeframes,
/// capturing real post-open checkpoints (`priceAtT0`, `t+0.5s`, `t+1.0s`, `t+2.0s`)
/// and `:55` snapshots (`second55Price` for OTC L5R Toxic Radar), and tracking inter-tick
/// arrival jitter CV.
public actor CandleAggregator {
    public let symbol: String
    private var enabledTimeframes: Set<Timeframe>
    private var formingByTimeframe: [Timeframe: FormingCandle] = [:]
    private var historyByTimeframe: [Timeframe: [ClosedCandle]] = [:]
    private var interTickIntervals: [Double] = []
    private var lastTickMonotonicSec: Double?
    private let maxCachedBarsPerTimeframe = 320

    public init(symbol: String, enabledTimeframes: Set<Timeframe>) {
        self.symbol = symbol
        self.enabledTimeframes = enabledTimeframes
    }

    public func updateEnabledTimeframes(_ timeframes: Set<Timeframe>) {
        self.enabledTimeframes = timeframes
        // Immediately purge disabled timeframes to enforce zero CPU/memory on disabled TFs
        for tf in Timeframe.allCases where !timeframes.contains(tf) {
            formingByTimeframe.removeValue(forKey: tf)
            historyByTimeframe.removeValue(forKey: tf)
        }
    }

    public func seedHistory(timeframe: Timeframe, bars: [ClosedCandle]) {
        guard enabledTimeframes.contains(timeframe) else { return }
        let sorted = bars.sorted { $0.openTime < $1.openTime }
        historyByTimeframe[timeframe] = Array(sorted.suffix(maxCachedBarsPerTimeframe))
    }

    /// Ingests one tick and returns any newly finalized closed candles across ONLY `enabledTimeframes`.
    public func ingestTick(
        _ tick: TickEvent,
        liveTurboPayoutPct: Double?,
        liveStandardPayoutPct: Double?
    ) -> [ClosedCandle] {
        guard tick.symbol == symbol, tick.price.isFinite, tick.price > 0 else { return [] }

        if let prevMono = lastTickMonotonicSec {
            let dt = tick.monotonicArrivalSec - prevMono
            if dt > 0.001 && dt < 30.0 {
                interTickIntervals.append(dt)
                if interTickIntervals.count > 120 {
                    interTickIntervals.removeFirst(interTickIntervals.count - 120)
                }
            }
        }
        lastTickMonotonicSec = tick.monotonicArrivalSec

        var newlyClosed: [ClosedCandle] = []

        for tf in enabledTimeframes {
            let width = TimeInterval(tf.rawValue)
            let bucketOpen = floor(tick.serverTimestamp / width) * width
            let elapsed = tick.serverTimestamp - bucketOpen

            if var current = formingByTimeframe[tf] {
                if bucketOpen > current.openTime + 0.5 {
                    let payout = (tf.rawValue <= 300) ? liveTurboPayoutPct : liveStandardPayoutPct
                    let finalized = current.asPreviewClosedCandle(
                        payoutPct: payout,
                        payoutSource: payout != nil ? .liveCaptured : .syntheticFallback
                    )
                    newlyClosed.append(finalized)
                    var hist = historyByTimeframe[tf] ?? []
                    hist.append(finalized)
                    if hist.count > maxCachedBarsPerTimeframe {
                        hist.removeFirst(hist.count - maxCachedBarsPerTimeframe)
                    }
                    historyByTimeframe[tf] = hist

                    formingByTimeframe[tf] = makeNewForming(
                        timeframe: tf,
                        openTime: bucketOpen,
                        price: tick.price,
                        elapsed: elapsed
                    )
                } else {
                    current.high = max(current.high, tick.price)
                    current.low = min(current.low, tick.price)
                    current.close = tick.price
                    current.tickCount += 1

                    if current.priceAtT0 == nil && elapsed >= 0.0 {
                        current.priceAtT0 = tick.price
                    }
                    if current.priceAtT05 == nil && elapsed >= 0.5 {
                        current.priceAtT05 = tick.price
                    }
                    if current.priceAtT10 == nil && elapsed >= 1.0 {
                        current.priceAtT10 = tick.price
                    }
                    if current.priceAtT20 == nil && elapsed >= 2.0 {
                        current.priceAtT20 = tick.price
                    }
                    // Capture second-55 snapshot on 1m bars (or final 5s of bar) for OTC L5R Toxic Radar
                    if current.second55Price == nil && elapsed >= (width - 5.0) {
                        current.second55Price = tick.price
                    }
                    formingByTimeframe[tf] = current
                }
            } else {
                formingByTimeframe[tf] = makeNewForming(
                    timeframe: tf,
                    openTime: bucketOpen,
                    price: tick.price,
                    elapsed: elapsed
                )
            }
        }

        return newlyClosed
    }

    public func closedCandles(for timeframe: Timeframe) -> [ClosedCandle] {
        guard enabledTimeframes.contains(timeframe) else { return [] }
        return historyByTimeframe[timeframe] ?? []
    }

    public func formingCandle(for timeframe: Timeframe) -> FormingCandle? {
        guard enabledTimeframes.contains(timeframe) else { return nil }
        return formingByTimeframe[timeframe]
    }

    public func recentLogReturns(for timeframe: Timeframe, maxCount: Int = 60) -> ContiguousArray<Double> {
        let bars = closedCandles(for: timeframe)
        guard bars.count >= 2 else { return [] }
        let start = max(1, bars.count - maxCount)
        var out = ContiguousArray<Double>()
        out.reserveCapacity(bars.count - start)
        for i in start..<bars.count {
            let prev = bars[i - 1].close
            let curr = bars[i].close
            if prev > 0 && curr > 0 {
                let r = log(curr / prev)
                if r.isFinite { out.append(r) }
            }
        }
        return out
    }

    /// Coefficient of variation (`std / mean`) of inter-tick arrival intervals for OTC Toxic Radar.
    public func tickJitterCV() -> Double {
        guard interTickIntervals.count >= 5 else { return 0.25 }
        let n = Double(interTickIntervals.count)
        let mean = interTickIntervals.reduce(0, +) / n
        guard mean > 1e-6 else { return 0.0 }
        let variance = interTickIntervals.reduce(0.0) { acc, v in
            let d = v - mean
            return acc + d * d
        } / n
        let cv = sqrt(max(0.0, variance)) / mean
        return cv.isFinite ? max(0.0, min(3.0, cv)) : 0.25
    }

    private func makeNewForming(
        timeframe: Timeframe,
        openTime: TimeInterval,
        price: Double,
        elapsed: TimeInterval
    ) -> FormingCandle {
        FormingCandle(
            symbol: symbol,
            timeframe: timeframe,
            openTime: openTime,
            open: price,
            high: price,
            low: price,
            close: price,
            priceAtT0: elapsed <= 0.45 ? price : nil,
            priceAtT05: elapsed >= 0.5 ? price : nil,
            priceAtT10: elapsed >= 1.0 ? price : nil,
            priceAtT20: elapsed >= 2.0 ? price : nil,
            second55Price: elapsed >= (TimeInterval(timeframe.rawValue) - 5.0) ? price : nil,
            tickCount: 1
        )
    }
}
