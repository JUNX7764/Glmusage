import Foundation

extension GLMStartPlanUsage {
    /// 面板可识别的非敏感错误，不暴露路径或 SQLite 细节。
    static let readFailureMessage = "本机用量读取失败"

    static func merge(_ usage: ModelUsage, daily: [GLMDayBucket]?, from: Date, to: Date,
                      local: Result<Snapshot, Error>) -> (ModelUsage?, [GLMDayBucket]?, String?) {
        switch local {
        case .success(let snapshot):
            return (snapshot.merging(usage, from: from, to: to),
                    daily.map { snapshot.merging($0) }, nil)
        case .failure:
            return (nil, nil, readFailureMessage)
        }
    }
}

/// 三个网络回调共享一次本机查询；等待者通过回调接收结果，不占用回调线程。
final class GLMStartPlanPreload {
    typealias LoadResult = Result<GLMStartPlanUsage.Snapshot, Error>
    private let lock = NSLock()
    private var result: LoadResult?
    private var waiters: [(LoadResult) -> Void] = []

    /// 手动套餐与环境变量可能属于其他账号，不读取本机赠送用量。
    static func forRefresh(now: Date, savedConnection: Bool) -> GLMStartPlanPreload? {
        guard !savedConnection, !CredStore.hasEnvironmentKey else { return nil }
        return GLMStartPlanPreload {
            try GLMStartPlanUsage.load(from: GLMLocalModelStats.Period.thirtyDays.windowStart(now: now), to: now)
        }
    }

    init(timeout: TimeInterval = 15, load: @escaping () throws -> GLMStartPlanUsage.Snapshot) {
        DispatchQueue.global(qos: .utility).async { [self] in
            complete(Result { try load() })
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in
            self?.complete(.failure(GLMStartPlanUsage.ReadFailure()))
        }
    }

    private func complete(_ loaded: LoadResult) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = loaded
        let callbacks = waiters
        waiters.removeAll()
        lock.unlock()
        callbacks.forEach { $0(loaded) }
    }

    func get(_ completion: @escaping (LoadResult) -> Void) {
        lock.lock()
        if let result {
            lock.unlock()
            completion(result)
        } else {
            waiters.append(completion)
            lock.unlock()
        }
    }
}
