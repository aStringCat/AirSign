import Foundation

enum RefreshScheduler {
    static let window: TimeInterval = 48 * 3600

    static func isDue(_ record: AppRecord, now: Date) -> Bool {
        if let retry = record.retryAt, retry > now { return false }
        if record.failure != nil { return true }
        guard let expiration = record.expiration else { return false }
        return expiration.timeIntervalSince(now) < window
    }

    static func failed(_ record: AppRecord, reason: String, now: Date, offline: Bool) {
        record.failure = reason
        if offline {
            record.retryAt = now.addingTimeInterval(300)
        } else {
            record.attempts = min(record.attempts + 1, 7)
            let delay = 300 * (1 << (record.attempts - 1))
            record.retryAt = now.addingTimeInterval(TimeInterval(delay))
        }
    }

    static func confirmed(_ record: AppRecord, expiration: Date, now: Date) {
        record.extended = record.expiration.map { expiration > $0 }
        record.installedAt = now
        record.expiration = expiration
        record.failure = nil
        record.attempts = 0
        record.retryAt = nil
    }
}
