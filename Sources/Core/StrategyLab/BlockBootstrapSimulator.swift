import Foundation

/// Deterministic Xoshiro256** pseudo-random number generator for reproducible bootstrap simulations.
public struct Xoshiro256StarStar: RandomNumberGenerator, Sendable {
    private var state: (UInt64, UInt64, UInt64, UInt64)

    public init(seed: UInt64) {
        var z = seed
        func nextSplitMix64() -> UInt64 {
            z &+= 0x9E3779B97F4A7C15
            var r = z
            r = (r ^ (r >> 30)) &* 0xBF58476D1CE4E5B9
            r = (r ^ (r >> 27)) &* 0x94D049BB133111EB
            return r ^ (r >> 31)
        }
        self.state = (nextSplitMix64(), nextSplitMix64(), nextSplitMix64(), nextSplitMix64())
    }

    public mutating func next() -> UInt64 {
        let result = rotl(state.1 &* 5, 7) &* 9
        let t = state.1 << 17
        state.2 ^= state.0
        state.3 ^= state.1
        state.1 ^= state.2
        state.0 ^= state.3
        state.2 ^= t
        state.3 = rotl(state.3, 45)
        return result
    }

    public mutating func nextUnitDouble() -> Double {
        Double(next() >> 11) * (1.0 / Double(1 << 53))
    }

    private func rotl(_ x: UInt64, _ k: Int) -> UInt64 {
        (x << k) | (x >> (64 - k))
    }
}

public struct BootstrapDrawdownSummary: Sendable, Equatable {
    public let pathsSimulated: Int
    public let tradesPerPath: Int
    public let p50MaxDrawdown: Double
    public let p95MaxDrawdown: Double
    public let p99MaxDrawdown: Double
    public let p99MaxLosingStreak: Int
    public let probabilityDDAtLeast20Pct: Double
}

/// Politis-Romano Stationary Block Bootstrap simulator (`10,000` paths nominal, `2,500` fair,
/// `250` trades/path, mean block length `L = 6...10`) preserving autocorrelation & regime loss clustering.
public enum BlockBootstrapSimulator {
    public static func simulate(
        tradeReturns: [Double],
        paths: Int = 10_000,
        tradesPerPath: Int = 250,
        meanBlockLength: Double = 8.0,
        stakeFraction: Double = 0.02,
        seed: UInt64 = 0x4B41_4952_4F53_2026
    ) -> BootstrapDrawdownSummary {
        guard !tradeReturns.isEmpty, paths > 0, tradesPerPath > 0 else {
            return BootstrapDrawdownSummary(
                pathsSimulated: 0,
                tradesPerPath: tradesPerPath,
                p50MaxDrawdown: 1.0,
                p95MaxDrawdown: 1.0,
                p99MaxDrawdown: 1.0,
                p99MaxLosingStreak: tradesPerPath,
                probabilityDDAtLeast20Pct: 1.0
            )
        }

        let n = tradeReturns.count
        let clampedL = max(2.0, min(20.0, meanBlockLength))
        let restartProb = 1.0 / clampedL // Geometric block length parameter p = 1/L
        let clampedStake = max(0.001, min(0.05, stakeFraction))

        var rng = Xoshiro256StarStar(seed: seed)
        var maxDrawdowns = [Double](repeating: 0.0, count: paths)
        var maxStreaks = [Int](repeating: 0, count: paths)
        var dd20Count = 0

        for p in 0..<paths {
            var equity = 1.0
            var peak = 1.0
            var maxDD = 0.0
            var streak = 0
            var longestStreak = 0
            var cursor = Int(rng.next() % UInt64(n))

            for _ in 0..<tradesPerPath {
                if rng.nextUnitDouble() < restartProb {
                    cursor = Int(rng.next() % UInt64(n))
                } else {
                    cursor = (cursor + 1) % n
                }

                let r = tradeReturns[cursor]
                if r < 0 {
                    streak += 1
                    if streak > longestStreak { longestStreak = streak }
                } else if r > 0 {
                    streak = 0
                }

                equity = max(1e-6, equity * (1.0 + clampedStake * r))
                if equity > peak { peak = equity }
                let dd = (peak - equity) / peak
                if dd > maxDD { maxDD = dd }
            }

            maxDrawdowns[p] = maxDD
            maxStreaks[p] = longestStreak
            if maxDD >= 0.20 { dd20Count += 1 }
        }

        maxDrawdowns.sort()
        maxStreaks.sort()

        return BootstrapDrawdownSummary(
            pathsSimulated: paths,
            tradesPerPath: tradesPerPath,
            p50MaxDrawdown: quantile(sorted: maxDrawdowns, q: 0.50),
            p95MaxDrawdown: quantile(sorted: maxDrawdowns, q: 0.95),
            p99MaxDrawdown: quantile(sorted: maxDrawdowns, q: 0.99),
            p99MaxLosingStreak: maxStreaks[min(paths - 1, Int(Double(paths - 1) * 0.99))],
            probabilityDDAtLeast20Pct: Double(dd20Count) / Double(paths)
        )
    }

    private static func quantile(sorted: [Double], q: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
        return sorted[idx]
    }
}
