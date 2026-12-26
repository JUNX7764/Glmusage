import Foundation

enum GLMFreshness {
    static func isStale(lastSuccess: Date?, hasData: Bool, now: Date, after: TimeInterval) -> Bool {
        guard hasData else { return false }
        guard let lastSuccess = lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) > after
    }

    static func isUsageStale(lastSuccess: Date?, hasData: Bool, now: Date, after: TimeInterval,
                             calendar: Calendar = .current) -> Bool {
        guard hasData, let lastSuccess else { return hasData }
        return !calendar.isDate(lastSuccess, inSameDayAs: now) || now.timeIntervalSince(lastSuccess) > after
    }

    static func availableCards(_ cards: [Date], now: Date) -> [Date] {
        cards.filter { $0 > now }.sorted()
    }

    /// 纯函数：fresh 成功 → 新值+新成功时间+清错误；仅失败 → 保留旧值/旧成功时间+记录错误；
    /// 两者皆无 → 原样返回。调用处对结果做顺序赋值——不要把 self 的多个子字段同时作为
    /// inout 实参传入一个调用（同一存储属性的并发独占访问会触发 Swift 运行时崩溃）。
    static func apply<T>(fresh: T?, failure: String?, old: T?, oldLastOK: Date?, oldError: String?,
                         now: Date) -> (value: T?, lastOK: Date?, error: String?) {
        if let fresh = fresh {
            return (fresh, now, nil)
        }
        if let failure = failure {
            return (old, oldLastOK, failure)
        }
        return (old, oldLastOK, oldError)
    }
}

enum GLMSubscriptionFreshness {
    static func apply(fresh: SubscriptionInfo?, succeeded: Bool, failure: String?, old: SubscriptionInfo?,
                      oldLastOK: Date?, oldError: String?, now: Date) -> (SubscriptionInfo?, Date?, String?) {
        if succeeded { return (fresh, now, nil) }
        if let failure = failure { return (old, oldLastOK, failure) }
        return (old, oldLastOK, oldError)
    }
}

enum GLMRefreshGuard {
    static func isCurrent(startGeneration: UInt64, currentGeneration: UInt64, credentialMatches: Bool) -> Bool {
        credentialMatches && startGeneration == currentGeneration
    }
}

enum GLMRefreshDispatch {
    static func start(slowDue: Bool, quota: () -> Void, slow: () -> Void) {
        quota()
        if slowDue { slow() }
    }
}

enum GLMRefreshSchedule {
    static func windowChanged(since startOfDay: Date?, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let startOfDay else { return false }
        return startOfDay != calendar.startOfDay(for: now)
    }

    static func slowItemsDue(cycle: Int, every: Int = 5, manual: Bool) -> Bool {
        manual || (every > 0 && cycle % every == 0)
    }
}

struct ResetCardsResult {
    var fiveHour: [Date]?
    var week: [Date]?
    var fiveHourError: String?
    var weekError: String?
}

/// Each network callback serializes its merge through this accumulator before leaving the group.
final class RefreshAccumulator {
    private let lock = NSLock()
    private var value = UsageData()

    func update(_ body: (inout UsageData) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&value)
    }

    func snapshot() -> UsageData {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

final class RefreshGate {
    private let lock = NSLock()
    private var active = false
    private var queuedManual = false

    func begin(manual: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !active else { if manual { queuedManual = true }; return false }
        active = true
        return true
    }

    /// Returns true when one queued manual full refresh should start; in that case the gate stays held.
    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if queuedManual { queuedManual = false; return true }
        active = false
        return false
    }
}

enum GLMConnectionRecovery {
    enum Action { case none, unlock, settings }
    static func action(quotaError: String?, resetError: String?) -> Action {
        if quotaError == CredStore.keychainUnavailableMessage || quotaError == CredStore.v2LockedMessage
            || resetError == CredStore.v2LockedMessage { return .unlock }
        if let error = quotaError, [CredStore.newCredentialMessage, CredStore.missingPlanMessage,
                                  "HTTP 401", "HTTP 403"].contains(error) { return .settings }
        return .none
    }
}

enum GLMPlanConnection {
    enum Outcome { case invalid, saveFailed, unknown, connected }
    static func commit(_ result: UsageData, key: String, save: (String) -> GLMPlanKeychain.Change) -> Outcome {
        guard result.quotaError == nil, result.fiveHour != nil, result.week != nil else { return .invalid }
        switch save(key) {
        case .confirmed: return .connected
        case .failed: return .saveFailed
        case .unknown: return .unknown
        }
    }
}

enum GLMHistoryAdapter {
    static func operationResult(_ outcome: ResetUseOutcome) -> GLMQuotaOperationResult {
        outcome.used ? .confirmedUsed : (outcome.retryable ? .unknown : .rejected)
    }
    static func observation(_ fresh: UsageData, requestStartedAt: Date, observedAt: Date) -> GLMQuotaObservation? {
        guard fresh.weekError == nil, fresh.weekWarning == nil, let week = fresh.week, let reset = week.reset else { return nil }
        let observation = GLMQuotaObservation(requestStartedAt: requestStartedAt, observedAt: observedAt,
            limitCredits: week.limit, reportedUsedCredits: week.used, remainingCredits: week.remaining,
            resetAt: reset, planLevel: fresh.level)
        return observation.isValid ? observation : nil
    }
}
