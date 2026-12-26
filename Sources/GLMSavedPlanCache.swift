import Foundation

/// 一次刷新会解读多项 ZCode 字段。静默读取失败后短暂合并重复查询，避免同一轮
/// 在主线程反复等待 XPC。交互解锁随时生效，并优先于更早发起的后台读取。
final class GLMZCodeKeyCache {
    private let lock = NSLock()
    private var key: Data?
    private var reading = false
    private var retryAfter: TimeInterval = 0

    var isUnlocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return key != nil
    }

    func unlock(_ value: Data) {
        lock.lock(); defer { lock.unlock() }
        key = value
    }

    func allowRetry() {
        lock.lock(); defer { lock.unlock() }
        retryAfter = 0
    }

    func read(clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
              lookup: () -> Data?) -> Data? {
        lock.lock()
        if let key { lock.unlock(); return key }
        guard !reading, clock() >= retryAfter else { lock.unlock(); return nil }
        reading = true
        lock.unlock()

        let value = lookup()
        lock.lock(); defer { lock.unlock() }
        reading = false
        if key == nil {
            key = value
            if value == nil { retryAfter = clock() + 5 }
        }
        return key
    }
}

/// 只缓存本进程的套餐读取状态。钥匙串查询始终在锁外，显式连接/断开优先于在途结果。
final class GLMSavedPlanCache {
    typealias Result = GLMKeychainReadResult
    private let lock = NSLock()
    private var cached: Result?
    private var revision: UInt64 = 0
    private var retrying = false
    private var retryAfter: TimeInterval = 0
    private var failures = 0
    private static let delays: [TimeInterval] = [10, 30, 60, 300]

    var readIssue: String? {
        lock.lock(); defer { lock.unlock() }
        guard case .unavailable(let status) = cached else { return nil }
        return status.map { "OSStatus \($0)" } ?? "interactionGuardFailed"
    }

    func replace(with result: Result?) {
        lock.lock(); defer { lock.unlock() }
        revision &+= 1
        cached = result
        failures = 0
        retryAfter = 0
    }

    func read(now: TimeInterval = ProcessInfo.processInfo.systemUptime, lookup: () -> Result) -> Result {
        lock.lock()
        if let cached { lock.unlock(); return cached }
        let version = revision
        lock.unlock()

        let result = lookup()
        lock.lock(); defer { lock.unlock() }
        if version == revision && cached == nil { record(result, now: now) }
        return cached ?? .unavailable(nil)
    }

    /// 失败时仅在到期后的下一次刷新中再试，手动刷新可提前。不会创建新的定时器。
    func retryIfDue(manual: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                    lookup: () -> Result) -> Bool {
        lock.lock()
        guard case .unavailable = cached, !retrying, manual || now >= retryAfter else {
            lock.unlock()
            return false
        }
        let version = revision
        retrying = true
        lock.unlock()

        let result = lookup()
        lock.lock(); defer { retrying = false; lock.unlock() }
        guard version == revision else { return false }
        record(result, now: now)
        if case .unavailable = result { return false }
        // 仅明确的 itemNotFound 允许恢复到原来的自动读取路径。
        return true
    }

    /// 调用方持锁。
    private func record(_ result: Result, now: TimeInterval) {
        cached = result
        guard case .unavailable = result else { return }
        retryAfter = now + Self.delays[failures]
        failures = min(failures + 1, Self.delays.count - 1)
    }
}
