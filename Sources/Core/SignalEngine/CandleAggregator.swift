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
    public var lateWindowStartPrice: Double?
    public var lateWindowDurationSec: Double?
    public var tickCount: Int

    public init(
        symbol: String,
        timeframe: Timeframe,
        openTime: TimeInterval,
        open: Double,
        high: Double,
        low: Double,
        close: Double,
        priceAtT0: Double? = nil,
        priceAtT05: Double? = nil,
        priceAtT10: Double? = nil,
        priceAtT20: Double? = nil,
        second55Price: Double? = nil,
        lateWindowStartPrice: Double? = nil,
        lateWindowDurationSec: Double? = nil,
        tickCount: Int = 1
    ) {
        self.symbol = symbol
        self.timeframe = timeframe
        self.openTime = openTime
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.priceAtT0 = priceAtT0
        self.priceAtT05 = priceAtT05
        self.priceAtT10 = priceAtT10
        self.priceAtT20 = priceAtT20
        self.second55Price = second55Price
        self.lateWindowStartPrice = lateWindowStartPrice
        self.lateWindowDurationSec = lateWindowDurationSec
        self.tickCount = tickCount
    }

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
            second55Price: second55Price,
            tickCount: tickCount,
            lateWindowStartPrice: lateWindowStartPrice,
            lateWindowDurationSec: lateWindowDurationSec
        )
    }
}

/// Per-selected-pair candle aggregation helper enforcing zero-compute gating for disabled timeframes,
/// strict out-of-order tick protection (`bucketOpen >= current.openTime`), real post-open checkpoints
/// (`priceAtT0..T20`), `:55` snapshots (`second55Price`), and late-second window tracking
/// (`lateWindowStartPrice`, `lateWindowDurationSec`, `tickCount`).
public actor CandleAggregator {
    public let symbol: String
    private var enabledTimeframes: Set<Timeframe>
    private var formingByTimeframe: [Timeframe: FormingCandle] = [:]
    private var historyByTimeframe: [Timeframe: [ClosedCandle]] = [:]
    private var interTickIntervals: [Double] = []
    private var lastTickMonotonicSec: Double?
    private let maxCachedBarsPerTimeframe = 500

    public init(symbol: String, enabledTimeframes: Set<Timeframe>) {
        self.symbol = symbol
        self.enabledTimeframes = enabledTimeframes
    }

    public static func lateWindowDuration(for timeframe: Timeframe) -> Double {
        timeframe == .s5 ? 1.5 : 3.0
    }

    /// Pure deterministic single-timeframe candle transition helper shared with `LiveMarketBuffer`.
    /// Rejects out-of-order ticks whose bucket precedes `current.openTime`.
    public static func applyTick(
        _ tick: TickEvent,
        timeframe: Timeframe,
        current: FormingCandle?,
        liveTurboPayoutPct: Double?,
        liveStandardPayoutPct: Double?
    ) -> (updatedForming: FormingCandle?, finalized: ClosedCandle?) {
        guard tick.price.isFinite, tick.price > 0, tick.serverTimestamp.isFinite, tick.serverTimestamp > 0 else {
            return (current, nil)
        }

        let width = TimeInterval(timeframe.rawValue)
        let bucketOpen = floor(tick.serverTimestamp / width) * width
        let elapsed = max(0.0, tick.serverTimestamp - bucketOpen)
        let lateWinSec = lateWindowDuration(for: timeframe)

        if var forming = current {
            // Strict out-of-order tick guard: never corrupt current forming bar with stale ticks
            guard bucketOpen >= forming.openTime - 0.5 else {
                return (forming, nil)
            }

            if bucketOpen > forming.openTime + 0.5 {
                let payout = (timeframe.rawValue <= 300) ? liveTurboPayoutPct : liveStandardPayoutPct
                let closed = forming.asPreviewClosedCandle(
                    payoutPct: payout,
                    payoutSource: payout != nil ? .liveCaptured : .syntheticFallback
                )
                let nextForming = makeFormingCandle(
                    symbol: tick.symbol,
                    timeframe: timeframe,
                    openTime: bucketOpen,
                    price: tick.price,
                    elapsed: elapsed,
                    lateWindowDurationSec: lateWinSec
                )
                return (nextForming, closed)
            }

            forming.high = max(forming.high, tick.price)
            forming.low = min(forming.low, tick.price)
            forming.close = tick.price
            forming.tickCount += 1

            if forming.priceAtT0 == nil && elapsed <= 0.45 {
                forming.priceAtT0 = tick.price
            }
            if forming.priceAtT05 == nil && elapsed >= 0.5 {
                forming.priceAtT05 = tick.price
            }
            if forming.priceAtT10 == nil && elapsed >= 1.0 {
                forming.priceAtT10 = tick.price
            }
            if forming.priceAtT20 == nil && elapsed >= 2.0 {
                forming.priceAtT20 = tick.price
            }
            if forming.second55Price == nil && elapsed >= max(0.0, width - 5.0) {
                forming.second55Price = tick.price
            }
            if forming.lateWindowStartPrice == nil && elapsed >= max(0.0, width - lateWinSec) {
                forming.lateWindowStartPrice = tick.price
                forming.lateWindowDurationSec = lateWinSec
            }
            return (forming, nil)
        } else {
            let fresh = makeFormingCandle(
                symbol: tick.symbol,
                timeframe: timeframe,
                openTime: bucketOpen,
                price: tick.price,
                elapsed: elapsed,
                lateWindowDurationSec: lateWinSec
            )
            return (fresh, nil)
        }
    }

    public static func makeFormingCandle(
        symbol: String,
        timeframe: Timeframe,
        openTime: TimeInterval,
        price: Double,
        elapsed: TimeInterval,
        lateWindowDurationSec: Double
    ) -> FormingCandle {
        let width = TimeInterval(timeframe.rawValue)
        let enteredLateWindow = elapsed >= max(0.0, width - lateWindowDurationSec)
        return FormingCandle(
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
            second55Price: elapsed >= max(0.0, width - 5.0) ? price : nil,
            lateWindowStartPrice: enteredLateWindow ? price : nil,
            lateWindowDurationSec: enteredLateWindow ? lateWindowDurationSec : nil,
            tickCount: 1
        )
    }

    public func updateEnabledTimeframes(_ timeframes: Set<Timeframe>) {
        self.enabledTimeframes = timeframes
        for tf in Timeframe.allCases where !timeframes.contains(tf) {
            formingByTimeframe.removeValue(forKey: tf)
            historyByTimeframe.removeValue(forKey: tf)
        }
    }

    public func seedHistory(timeframe: Timeframe, bars: [ClosedCandle]) {
        guard enabledTimeframes.contains(timeframe), !bars.isEmpty else { return }

        var byOpenTime: [Int64: ClosedCandle] = [:]
        if let existing = historyByTimeframe[timeframe] {
            for bar in existing where bar.openTime.isFinite {
                byOpenTime[Int64(bar.openTime.rounded())] = bar
            }
        }

        for bar in bars {
            guard bar.openTime.isFinite,
                  bar.open.isFinite, bar.high.isFinite, bar.low.isFinite, bar.close.isFinite,
                  bar.open > 0, bar.high > 0, bar.low > 0, bar.close > 0
            else { continue }
            let tsKey = Int64(bar.openTime.rounded())
            if let prior = byOpenTime[tsKey] {
                if prior.payoutSource == .liveCaptured && bar.payoutSource != .liveCaptured {
                    continue
                }
                let merged = ClosedCandle(
                    symbol: bar.symbol,
                    timeframe: bar.timeframe,
                    openTime: Double(tsKey),
                    open: prior.payoutSource == .liveCaptured ? prior.open : bar.open,
                    high: prior.payoutSource == .liveCaptured ? prior.high : max(bar.open, bar.close, bar.high, bar.low),
                    low: prior.payoutSource == .liveCaptured ? prior.low : min(bar.open, bar.close, bar.high, bar.low),
                    close: prior.payoutSource == .liveCaptured ? prior.close : bar.close,
                    payoutPct: prior.payoutSource == .liveCaptured ? prior.payoutPct : (bar.payoutPct ?? prior.payoutPct),
                    payoutSource: (prior.payoutSource == .liveCaptured || bar.payoutSource == .liveCaptured) ? .liveCaptured : bar.payoutSource,
                    priceAtT0: prior.priceAtT0 ?? bar.priceAtT0,
                    priceAtT05: prior.priceAtT05 ?? bar.priceAtT05,
                    priceAtT10: prior.priceAtT10 ?? bar.priceAtT10,
                    priceAtT20: prior.priceAtT20 ?? bar.priceAtT20,
                    second55Price: prior.second55Price ?? bar.second55Price,
                    tickCount: prior.tickCount ?? bar.tickCount,
                    lateWindowStartPrice: prior.lateWindowStartPrice ?? bar.lateWindowStartPrice,
                    lateWindowDurationSec: prior.lateWindowDurationSec ?? bar.lateWindowDurationSec
                )
                byOpenTime[tsKey] = merged
            } else {
                byOpenTime[tsKey] = ClosedCandle(
                    symbol: bar.symbol,
                    timeframe: bar.timeframe,
                    openTime: Double(tsKey),
                    open: bar.open,
                    high: max(bar.open, bar.close, bar.high, bar.low),
                    low: min(bar.open, bar.close, bar.high, bar.low),
                    close: bar.close,
                    payoutPct: bar.payoutPct,
                    payoutSource: bar.payoutSource,
                    priceAtT0: bar.priceAtT0,
                    priceAtT05: bar.priceAtT05,
                    priceAtT10: bar.priceAtT10,
                    priceAtT20: bar.priceAtT20,
                    second55Price: bar.second55Price,
                    tickCount: bar.tickCount,
                    lateWindowStartPrice: bar.lateWindowStartPrice,
                    lateWindowDurationSec: bar.lateWindowDurationSec
                )
            }
        }

        let sorted = byOpenTime.values.sorted { $0.openTime < $1.openTime }
        let cap = timeframe.rawValue <= 60 ? 500 : 300
        historyByTimeframe[timeframe] = Array(sorted.suffix(min(maxCachedBarsPerTimeframe, cap)))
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
            let transition = Self.applyTick(
                tick,
                timeframe: tf,
                current: formingByTimeframe[tf],
                liveTurboPayoutPct: liveTurboPayoutPct,
                liveStandardPayoutPct: liveStandardPayoutPct
            )
            if let updated = transition.updatedForming {
                formingByTimeframe[tf] = updated
            }
            if let finalized = transition.finalized {
                newlyClosed.append(finalized)
                var hist = historyByTimeframe[tf] ?? []
                if hist.last?.openTime == finalized.openTime {
                    hist[hist.count - 1] = finalized
                } else {
                    hist.append(finalized)
                }
                let cap = tf.rawValue <= 60 ? 500 : 300
                if hist.count > cap {
                    hist.removeFirst(hist.count - cap)
                }
                historyByTimeframe[tf] = hist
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
}
