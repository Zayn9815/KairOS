import Darwin
import Foundation

/// Triple-Anchor tamper-resistant lockout evaluator combining:
/// 1. `kern.boottime` (`sysctlbyname`)
/// 2. `CLOCK_MONOTONIC` elapsed seconds
/// 3. Server-verified `unlockServerEpoch`
///
/// Same-boot lockouts evaluate strictly against `CLOCK_MONOTONIC` (100% immune to manual iOS
/// system clock edits). Across a device reboot (`currentBootTime != anchor.bootTimeSec`), fails
/// closed offline until Quotex or Deriv server clock verifies `serverNow >= unlockServerEpoch`.
public enum LockoutAnchorValidator {
    public static func currentBootTimeSeconds() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        let result = sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        guard result == 0 else { return 0 }
        return Int64(tv.tv_sec)
    }

    public static func makeAnchor(
        durationSec: Double,
        reason: RiskLockReason,
        nowServerEpoch: TimeInterval?,
        bootTimeSec: Int64 = LockoutAnchorValidator.currentBootTimeSeconds(),
        monotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> LockoutAnchor {
        let baseEpoch = nowServerEpoch ?? Date().timeIntervalSince1970
        return LockoutAnchor(
            unlockServerEpoch: baseEpoch + durationSec,
            bootTimeSec: bootTimeSec,
            startMonotonicSec: monotonicSec,
            durationSec: durationSec,
            reason: reason
        )
    }

    /// Returns `true` if the lockout is still active and trading alerts MUST remain locked.
    public static func isLocked(
        anchor: LockoutAnchor,
        nowServerEpoch: TimeInterval?,
        currentBootTimeSec: Int64 = LockoutAnchorValidator.currentBootTimeSeconds(),
        currentMonotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> Bool {
        if currentBootTimeSec == anchor.bootTimeSec && anchor.bootTimeSec > 0 {
            let elapsed = currentMonotonicSec - anchor.startMonotonicSec
            if elapsed < 0 { return true }
            return elapsed < anchor.durationSec
        }

        // Device rebooted since lock creation: fail closed offline until server clock verifies unlock
        guard let serverNow = nowServerEpoch else {
            return true
        }
        return serverNow < anchor.unlockServerEpoch
    }

    public static func remainingSeconds(
        anchor: LockoutAnchor,
        nowServerEpoch: TimeInterval?,
        currentBootTimeSec: Int64 = LockoutAnchorValidator.currentBootTimeSeconds(),
        currentMonotonicSec: Double = ServerClockSync.monotonicNowSeconds()
    ) -> TimeInterval? {
        if currentBootTimeSec == anchor.bootTimeSec && anchor.bootTimeSec > 0 {
            let elapsed = max(0.0, currentMonotonicSec - anchor.startMonotonicSec)
            return max(0.0, anchor.durationSec - elapsed)
        }
        guard let serverNow = nowServerEpoch else { return nil }
        return max(0.0, anchor.unlockServerEpoch - serverNow)
    }

    /// Seconds remaining until next 00:00 UTC daily rollover.
    public static func secondsUntilNextUTCRollover(from epoch: TimeInterval) -> TimeInterval {
        let daySeconds = 86_400.0
        let remainder = epoch.truncatingRemainder(dividingBy: daySeconds)
        let normalized = remainder < 0 ? remainder + daySeconds : remainder
        return max(60.0, daySeconds - normalized)
    }
}
