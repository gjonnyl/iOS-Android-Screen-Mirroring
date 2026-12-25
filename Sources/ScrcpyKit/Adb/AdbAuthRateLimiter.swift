import Foundation

/// Rate limiter for ADB authentication and wireless pairing attempts to prevent unbounded brute-force retries.
public final class AdbAuthRateLimiter: @unchecked Sendable {
    public static let shared = AdbAuthRateLimiter()

    public let maxAttempts: Int
    public let lockoutWindowSeconds: TimeInterval

    private struct Record {
        var failureTimestamps: [Date] = []
        var lockedUntil: Date?
    }

    private var records: [String: Record] = [:]
    private let lock = NSLock()

    public init(maxAttempts: Int = 5, lockoutWindowSeconds: TimeInterval = 300) {
        self.maxAttempts = maxAttempts
        self.lockoutWindowSeconds = lockoutWindowSeconds
    }

    /// Returns remaining lockout seconds if blocked, or nil if allowed.
    public func remainingLockoutSeconds(for key: String, now: Date = Date()) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }

        guard var rec = records[key] else { return nil }
        if let until = rec.lockedUntil {
            let remaining = until.timeIntervalSince(now)
            if remaining > 0 {
                return remaining
            }
            rec.lockedUntil = nil
            rec.failureTimestamps.removeAll()
            records[key] = rec
        }
        return nil
    }

    /// Returns remaining allowed attempts before lockout.
    public func remainingAttempts(for key: String, now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now.addingTimeInterval(-lockoutWindowSeconds)
        let recent = (records[key]?.failureTimestamps ?? []).filter { $0 > cutoff }
        return max(0, maxAttempts - recent.count)
    }

    /// Records a failed auth/pairing attempt and returns true if the target is now locked.
    @discardableResult
    public func recordFailure(for key: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let cutoff = now.addingTimeInterval(-lockoutWindowSeconds)
        var rec = records[key] ?? Record()
        rec.failureTimestamps = rec.failureTimestamps.filter { $0 > cutoff }
        rec.failureTimestamps.append(now)

        if rec.failureTimestamps.count >= maxAttempts {
            rec.lockedUntil = now.addingTimeInterval(lockoutWindowSeconds)
            records[key] = rec
            return true
        }
        records[key] = rec
        return false
    }

    /// Clears failure counter upon successful auth/pairing.
    public func recordSuccess(for key: String) {
        lock.lock()
        defer { lock.unlock() }
        records.removeValue(forKey: key)
    }

    /// Explicitly resets lockout for a target (user-initiated).
    public func reset(for key: String) {
        lock.lock()
        defer { lock.unlock() }
        records.removeValue(forKey: key)
    }

    public func resetAll() {
        lock.lock()
        defer { lock.unlock() }
        records.removeAll()
    }
}
