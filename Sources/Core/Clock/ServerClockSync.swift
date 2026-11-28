import Darwin
import Foundation
import Network

/// Hampel Min-Delay Upper Envelope server-clock synchronizer anchored to `CLOCK_MONOTONIC`.
///
/// - Stores a 60-sample ring buffer of `y_i = serverTimestamp - monotonicArrivalSec`.
/// - Computes rolling median `m` and scaled MAD `sigmaMAD = max(1.4826 * median(|y - m|), 0.005)`.
/// - Rejects future spikes above `m + 3.0 * sigmaMAD` and cellular stalls below `m - 3.5 * sigmaMAD`.
/// - Smooths the 95th percentile (P95) of clean samples with EWMA (`alpha = 0.08`) and adds
///   `minRTT / 2` from the lowest clean Engine.IO 2->3 ping over the preceding 10 minutes.
/// - Flushes buffer on `NWPathMonitor` interface change or background wake and blocks signals
///   behind `.unsynced` until 10 clean samples re-converge.
public actor ServerClockSync: ServerClockSyncing {
    public static let ringCapacity = 60
    public static let minimumCleanSamples = 10
    public static let ewmaAlpha = 0.08
    public static let rttWindowSeconds: Double = 600.0

    public static let tickLatencyEWMAAlpha = 0.20
    public static let maxStoredTickArrivalsPerSymbol = 240

    private var samples: [Double] = []
    private var rttSamples: [(monotonicSec: Double, rtt: Double)] = []
    private var smoothedOffset: Double?
    private var lastMADSeconds: Double = 0.05
    private var smoothedTickLatencyMs: Double?
    private var tickArrivalsBySymbol: [String: [Double]] = [:]
    private var pathMonitor: NWPathMonitor?
    private var lastInterfaceSignature: String?

    public init() {}

    /// Monotonic clock in seconds via `clock_gettime(CLOCK_MONOTONIC)`.
    public static func monotonicNowSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
    }

    public func startNetworkPathMonitoring() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaceSignature = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
                + "|\(path.status)"
            Task { [weak self] in
                await self?.handleNetworkPathSignature(ifaceSignature)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.kairos.clock.nwpath", qos: .utility))
        self.pathMonitor = monitor
    }

    public func stopNetworkPathMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleNetworkPathSignature(_ signature: String) {
        if let previous = lastInterfaceSignature, previous != signature {
            resetForNetworkChange()
        }
        lastInterfaceSignature = signature
    }

    public func ingestTick(serverTimestamp: TimeInterval, monotonicArrivalSec: Double) {
        ingestTick(symbol: nil, serverTimestamp: serverTimestamp, monotonicArrivalSec: monotonicArrivalSec)
    }

    public func ingestTick(symbol: String?, serverTimestamp: TimeInterval, monotonicArrivalSec: Double) {
        guard serverTimestamp.isFinite, monotonicArrivalSec.isFinite, serverTimestamp > 0 else {
            return
        }

        if let sym = symbol, !sym.isEmpty {
            var arrivals = tickArrivalsBySymbol[sym] ?? []
            if let last = arrivals.last, monotonicArrivalSec < last {
                // Keep non-decreasing arrival timestamps
                arrivals.append(last)
            } else {
                arrivals.append(monotonicArrivalSec)
            }
            if arrivals.count > Self.maxStoredTickArrivalsPerSymbol {
                arrivals.removeFirst(arrivals.count - Self.maxStoredTickArrivalsPerSymbol)
            }
            tickArrivalsBySymbol[sym] = arrivals
        }

        // Update EWMA feed tick latency when clock is already synced
        if let estServerNow = currentServerTime(atMonotonicSec: monotonicArrivalSec) {
            let rawLatencyMs = max(0.0, (estServerNow - serverTimestamp) * 1000.0)
            if rawLatencyMs <= 15_000.0 {
                if let prev = smoothedTickLatencyMs {
                    smoothedTickLatencyMs = (Self.tickLatencyEWMAAlpha * rawLatencyMs)
                        + ((1.0 - Self.tickLatencyEWMAAlpha) * prev)
                } else {
                    smoothedTickLatencyMs = rawLatencyMs
                }
            }
        }

        let y = serverTimestamp - monotonicArrivalSec
        samples.append(y)
        if samples.count > Self.ringCapacity {
            samples.removeFirst(samples.count - Self.ringCapacity)
        }

        let sorted = samples.sorted()
        let median = Self.percentile(sorted: sorted, p: 0.50)
        let absDevs = sorted.map { abs($0 - median) }.sorted()
        let mad = Self.percentile(sorted: absDevs, p: 0.50)
        let sigmaMAD = max(1.4826 * mad, 0.005)
        self.lastMADSeconds = sigmaMAD

        // Hampel filter: reject future spikes (> m + 3.0*sigma) & cellular stalls (< m - 3.5*sigma)
        let upperFence = median + 3.0 * sigmaMAD
        let lowerFence = median - 3.5 * sigmaMAD
        let clean = sorted.filter { $0 >= lowerFence && $0 <= upperFence }

        guard clean.count >= Self.minimumCleanSamples else {
            smoothedOffset = nil
            return
        }

        let p95 = Self.percentile(sorted: clean, p: 0.95)
        if let prev = smoothedOffset {
            smoothedOffset = (Self.ewmaAlpha * p95) + ((1.0 - Self.ewmaAlpha) * prev)
        } else {
            smoothedOffset = p95
        }
    }

    public func ingestPingRTT(_ rttSeconds: Double) {
        guard rttSeconds.isFinite, rttSeconds >= 0.001, rttSeconds <= 10.0 else { return }
        let now = Self.monotonicNowSeconds()
        rttSamples.append((now, rttSeconds))
        rttSamples.removeAll { now - $0.monotonicSec > Self.rttWindowSeconds }
    }

    public func resetForNetworkChange() {
        samples.removeAll(keepingCapacity: true)
        rttSamples.removeAll(keepingCapacity: true)
        smoothedOffset = nil
        smoothedTickLatencyMs = nil
    }

    public func pruneSymbol(_ symbol: String) {
        tickArrivalsBySymbol.removeValue(forKey: symbol)
    }

    public func currentServerTime() -> TimeInterval? {
        currentServerTime(atMonotonicSec: Self.monotonicNowSeconds())
    }

    public func currentServerTime(atMonotonicSec monotonicNow: Double) -> TimeInterval? {
        guard let offset = smoothedOffset else { return nil }
        let minRTT = currentMinRTT(nowMonotonic: monotonicNow)
        return monotonicNow + offset + (minRTT * 0.5)
    }

    /// Server clock offset relative to wall clock in milliseconds (`nil` while `.unsynced`).
    public func serverClockOffsetMs() -> Double? {
        guard let serverNow = currentServerTime() else { return nil }
        return (serverNow - Date().timeIntervalSince1970) * 1000.0
    }

    /// Most recent clean WebSocket ping RTT in milliseconds (`nil` when empty).
    public func wsRttMs() -> Double? {
        let now = Self.monotonicNowSeconds()
        let valid = rttSamples.filter { now - $0.monotonicSec <= Self.rttWindowSeconds }
        guard let latest = valid.last else { return nil }
        return latest.rtt * 1000.0
    }

    /// EWMA (`alpha = 0.20`) feed tick latency in milliseconds (`nil` before convergence).
    public func tickLatencyMs() -> Double? {
        smoothedTickLatencyMs
    }

    /// Coefficient of variation (`std / mean`) of inter-tick intervals for `symbol`.
    /// - Pass `windowSec` (`15.0` for `5s`, `30.0` for `30s`, or `nil` for up to 120 recent ticks).
    /// - Returns `nil` if fewer than 5 ticks exist in the window (callers can use `0.25` radar fallback).
    public func tickJitterCV(
        for symbol: String,
        windowSec: Double? = nil,
        nowMonotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> Double? {
        guard let allArrivals = tickArrivalsBySymbol[symbol], allArrivals.count >= 5 else {
            return nil
        }

        let slice: [Double]
        if let windowSec, windowSec > 0 {
            let cutoff = nowMonotonicSec - windowSec
            slice = allArrivals.filter { $0 >= cutoff }
        } else {
            slice = Array(allArrivals.suffix(121))
        }

        guard slice.count >= 5 else { return nil }

        var intervals: [Double] = []
        intervals.reserveCapacity(slice.count - 1)
        for i in 1..<slice.count {
            let dt = slice[i] - slice[i - 1]
            if dt > 0.0005 && dt < 30.0 {
                intervals.append(dt)
            }
        }
        guard intervals.count >= 4 else { return nil }

        let n = Double(intervals.count)
        let mean = intervals.reduce(0.0, +) / n
        guard mean > 1e-6 else { return 0.0 }
        let variance = intervals.reduce(0.0) { acc, v in
            let d = v - mean
            return acc + d * d
        } / n
        let cv = sqrt(max(0.0, variance)) / mean
        return cv.isFinite ? max(0.0, min(5.0, cv)) : nil
    }

    /// Number of ticks observed for `symbol` within the trailing `windowSec` monotonic seconds.
    public func tickCount(
        for symbol: String,
        windowSec: Double,
        nowMonotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> Int {
        guard let allArrivals = tickArrivalsBySymbol[symbol], windowSec > 0 else { return 0 }
        let cutoff = nowMonotonicSec - windowSec
        var count = 0
        for t in allArrivals.reversed() {
            if t >= cutoff {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    public func syncStatus() -> ClockSyncStatus {
        guard let offset = smoothedOffset else {
            return .unsynced(samplesCollected: samples.count)
        }
        let minRTT = currentMinRTT(nowMonotonic: Self.monotonicNowSeconds())
        let errorMs = max(1.0, (lastMADSeconds + minRTT * 0.5) * 1000.0)
        return .synced(
            offsetSeconds: offset + (minRTT * 0.5),
            minRTTSeconds: minRTT,
            estimatedErrorMs: errorMs
        )
    }

    private func currentMinRTT(nowMonotonic: Double) -> Double {
        let valid = rttSamples.filter { nowMonotonic - $0.monotonicSec <= Self.rttWindowSeconds }
        return valid.map(\.rtt).min() ?? 0.0
    }

    private static func percentile(sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        if sorted.count == 1 { return sorted[0] }
        let clampedP = max(0.0, min(1.0, p))
        let pos = clampedP * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = Int(ceil(pos))
        if lo == hi { return sorted[lo] }
        let frac = pos - Double(lo)
        return sorted[lo] + frac * (sorted[hi] - sorted[lo])
    }
}
