import Foundation

/// Fixed-capacity FIFO ring buffer with O(1) amortized append and deterministic chronological export.
public struct RingBuffer<Element: Sendable>: Sendable {
    public let capacity: Int
    private var storage: [Element?]
    private var head: Int = 0
    public private(set) var count: Int = 0

    public init(capacity: Int) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.storage = Array(repeating: nil, count: cap)
    }

    public var isEmpty: Bool { count == 0 }

    public var first: Element? {
        guard count > 0 else { return nil }
        return storage[head]
    }

    public var last: Element? {
        guard count > 0 else { return nil }
        let idx = (head + count - 1) % capacity
        return storage[idx]
    }

    public mutating func append(_ element: Element) {
        if count < capacity {
            let idx = (head + count) % capacity
            storage[idx] = element
            count += 1
        } else {
            storage[head] = element
            head = (head + 1) % capacity
        }
    }

    public mutating func replaceLast(_ element: Element) {
        guard count > 0 else {
            append(element)
            return
        }
        let idx = (head + count - 1) % capacity
        storage[idx] = element
    }

    public mutating func removeFirstWhile(_ predicate: (Element) -> Bool) {
        while count > 0, let item = storage[head], predicate(item) {
            storage[head] = nil
            head = (head + 1) % capacity
            count -= 1
        }
        if count == 0 { head = 0 }
    }

    public mutating func removeAll(keepingCapacity: Bool = true) {
        if keepingCapacity {
            for i in 0..<capacity { storage[i] = nil }
        } else {
            storage = Array(repeating: nil, count: capacity)
        }
        head = 0
        count = 0
    }

    public func elements() -> [Element] {
        guard count > 0 else { return [] }
        var out: [Element] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            if let item = storage[(head + i) % capacity] {
                out.append(item)
            }
        }
        return out
    }

    public func suffix(_ maxCount: Int) -> [Element] {
        guard count > 0, maxCount > 0 else { return [] }
        let take = min(count, maxCount)
        let startOffset = count - take
        var out: [Element] = []
        out.reserveCapacity(take)
        for i in startOffset..<count {
            if let item = storage[(head + i) % capacity] {
                out.append(item)
            }
        }
        return out
    }
}

/// Authoritative in-memory market-data buffer actor for KairOS v2.
///
/// Owns:
/// - `RingBuffer<ClosedCandle>` per `InstrumentKey` (cap 500 for `<= 1m`, cap 300 for `>= 2m`).
/// - Active `FormingCandle` per `InstrumentKey`.
/// - Rolling 180-second `RingBuffer<RawTick>` per symbol (cap 3600, pruned strictly by `monotonicArrivalSec`).
/// - Monotonic `sessionEpoch` context fencing so stale background writes never leak across symbol/account switches.
public actor LiveMarketBuffer {
    public static let tickRingCapacity = 3600
    public static let tickRetentionMonotonicSec: Double = 180.0

    public static func candleCapacity(for timeframe: Timeframe) -> Int {
        timeframe.rawValue <= 60 ? 500 : 300
    }

    private struct BufferKey: Hashable, Sendable {
        let symbol: String
        let timeframe: Timeframe

        init(_ key: InstrumentKey) {
            self.symbol = key.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
            self.timeframe = key.timeframe
        }

        init(symbol: String, timeframe: Timeframe) {
            self.symbol = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
            self.timeframe = timeframe
        }
    }

    private var activeSymbol: String = ""
    private var sessionEpoch: UInt64 = 0
    private var candlesByKey: [BufferKey: RingBuffer<ClosedCandle>] = [:]
    private var formingByKey: [BufferKey: FormingCandle] = [:]
    private var ticksBySymbol: [String: RingBuffer<RawTick>] = [:]

    public init() {}

    /// Switches active chart context and advances the epoch fence synchronously.
    public func switchContext(to symbol: String, epoch: UInt64) {
        if epoch >= sessionEpoch {
            sessionEpoch = epoch
            activeSymbol = symbol
        }
    }

    public func currentContext() -> (symbol: String, epoch: UInt64) {
        (activeSymbol, sessionEpoch)
    }

    /// Merges historical bars into the ring buffer, deduplicating by `openTime` and keeping chronological order.
    public func seedHistory(
        key: InstrumentKey,
        bars: [ClosedCandle],
        epoch: UInt64? = nil
    ) {
        if let epoch, epoch != sessionEpoch { return }
        guard !bars.isEmpty else { return }

        let bKey = BufferKey(key)
        var byOpenTime: [Int64: ClosedCandle] = [:]
        if let existing = candlesByKey[bKey] {
            for bar in existing.elements() {
                if bar.openTime.isFinite {
                    byOpenTime[Int64(bar.openTime.rounded())] = bar
                }
            }
        }
        for bar in bars {
            guard bar.openTime.isFinite,
                  bar.open.isFinite, bar.high.isFinite, bar.low.isFinite, bar.close.isFinite,
                  bar.open > 0, bar.high > 0, bar.low > 0, bar.close > 0
            else { continue }
            let tsKey = Int64(bar.openTime.rounded())
            if let prior = byOpenTime[tsKey] {
                // Preserve live-captured metadata (checkpoints, tickCount, lateWindow) over backfill
                if prior.payoutSource == .liveCaptured && bar.payoutSource != .liveCaptured {
                    continue
                }
                if prior.tickCount != nil && bar.tickCount == nil {
                    continue
                }
            }
            byOpenTime[tsKey] = bar
        }

        let sorted = byOpenTime.values.sorted { $0.openTime < $1.openTime }
        let cap = Self.candleCapacity(for: key.timeframe)
        var ring = RingBuffer<ClosedCandle>(capacity: cap)
        for bar in sorted.suffix(cap) {
            ring.append(bar)
        }
        candlesByKey[bKey] = ring
    }

    /// Ingests one `RawTick`, updates the 180s tick ring, advances forming candles for `timeframes`,
    /// and returns any newly finalized closed candles.
    public func ingestTick(
        _ tick: RawTick,
        marketKind: MarketKind,
        timeframes: Set<Timeframe>,
        liveTurboPayoutPct: Double?,
        liveStandardPayoutPct: Double?,
        epoch: UInt64? = nil
    ) -> [ClosedCandle] {
        if let epoch, epoch != sessionEpoch { return [] }
        guard tick.price.isFinite, tick.price > 0,
              tick.serverTimestamp.isFinite, tick.serverTimestamp > 0,
              tick.monotonicArrivalSec.isFinite
        else { return [] }

        // 1. Update 180s monotonic tick ring buffer (cap 3600)
        let normSym = tick.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        var tickRing = ticksBySymbol[normSym] ?? RingBuffer<RawTick>(capacity: Self.tickRingCapacity)
        tickRing.append(tick)
        let cutoffMono = tick.monotonicArrivalSec - Self.tickRetentionMonotonicSec
        tickRing.removeFirstWhile { $0.monotonicArrivalSec < cutoffMono }
        ticksBySymbol[normSym] = tickRing

        // 2. Advance forming candles across requested timeframes
        var finalizedBars: [ClosedCandle] = []
        for tf in timeframes {
            let bKey = BufferKey(symbol: normSym, timeframe: tf)
            let transition = CandleAggregator.applyTick(
                tick,
                timeframe: tf,
                current: formingByKey[bKey],
                liveTurboPayoutPct: liveTurboPayoutPct,
                liveStandardPayoutPct: liveStandardPayoutPct
            )
            if let updated = transition.updatedForming {
                formingByKey[bKey] = updated
            }
            if let closed = transition.finalized {
                finalizedBars.append(closed)
                var ring = candlesByKey[bKey] ?? RingBuffer<ClosedCandle>(capacity: Self.candleCapacity(for: tf))
                if let last = ring.last, Int64(last.openTime.rounded()) == Int64(closed.openTime.rounded()) {
                    ring.replaceLast(closed)
                } else {
                    ring.append(closed)
                }
                candlesByKey[bKey] = ring
            }
        }
        return finalizedBars
    }

    public func closedCandles(for key: InstrumentKey) -> [ClosedCandle] {
        candlesByKey[BufferKey(key)]?.elements() ?? []
    }

    public func formingCandle(for key: InstrumentKey) -> FormingCandle? {
        formingByKey[BufferKey(key)]
    }

    public func candleCount(for key: InstrumentKey) -> Int {
        candlesByKey[BufferKey(key)]?.count ?? 0
    }

    public func oldestCandleTimestamp(for key: InstrumentKey) -> TimeInterval? {
        candlesByKey[BufferKey(key)]?.first?.openTime
    }

    public func recentTicks(
        for symbol: String,
        withinMonotonicSec windowSec: Double = LiveMarketBuffer.tickRetentionMonotonicSec,
        nowMonotonicSec: Double? = nil
    ) -> [RawTick] {
        let normSym = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ring = ticksBySymbol[normSym], !ring.isEmpty else { return [] }
        let all = ring.elements()
        let refMono = nowMonotonicSec ?? (all.last?.monotonicArrivalSec ?? ServerClockSync.monotonicNowSeconds())
        let cutoff = refMono - max(0.0, windowSec)
        return all.filter { $0.monotonicArrivalSec >= cutoff }
    }

    public func latestTick(for symbol: String) -> RawTick? {
        let normSym = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        return ticksBySymbol[normSym]?.last
    }

    public func pruneSymbol(_ symbol: String) {
        let normSym = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        ticksBySymbol.removeValue(forKey: normSym)
        for key in candlesByKey.keys where key.symbol == normSym {
            candlesByKey.removeValue(forKey: key)
        }
        for key in formingByKey.keys where key.symbol == normSym {
            formingByKey.removeValue(forKey: key)
        }
    }
}
