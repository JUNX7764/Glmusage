import Foundation

/// 纯假数据回归，供离线自检调用；不访问凭据、网络或用户数据库。
enum GLMStartPlanRegression {
    struct Failure: Error { let message: String }

    static func run(root: URL? = nil) throws {
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw Failure(message: message) }
        }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let before = now.addingTimeInterval(-60)
        let oldTime = now.addingTimeInterval(-300)
        let server = ModelUsage(totalTokens: 10, totalCalls: 1, byModel: [("glm", 10)])
        let old = ModelUsage(totalTokens: 99, totalCalls: 4, byModel: [("old", 99)])
        let day = Calendar.current.startOfDay(for: now)
        let oldDaily = [GLMDayBucket(day: day, tokens: 99)]
        let daily = [GLMDayBucket(day: day, tokens: 10)]
        let failure = GLMStartPlanUsage.merge(server, daily: daily, from: before, to: now,
                                              local: .failure(GLMStartPlanUsage.ReadFailure()))
        try expect(failure.0 == nil && failure.1 == nil && failure.2 == GLMStartPlanUsage.readFailureMessage,
                   "local failure must reject incomplete server usage and daily data")
        for _ in 0..<3 {
            let retained = GLMFreshness.apply(fresh: failure.0, failure: failure.2, old: old,
                                              oldLastOK: oldTime, oldError: nil, now: now)
            try expect(retained.value?.totalTokens == 99 && retained.value?.byModel.first?.name == "old"
                       && retained.lastOK == oldTime && retained.error == GLMStartPlanUsage.readFailureMessage,
                       "window failure must preserve old model usage and success time")
        }
        let retainedDaily = GLMFreshness.apply(fresh: failure.1, failure: failure.2, old: oldDaily,
                                               oldLastOK: oldTime, oldError: nil, now: now)
        try expect(retainedDaily.value == oldDaily && retainedDaily.lastOK == oldTime,
                   "local failure must preserve daily chart and success time")
        let first = GLMFreshness.apply(fresh: failure.0, failure: failure.2, old: Optional<ModelUsage>.none,
                                       oldLastOK: nil, oldError: nil, now: now)
        try expect(first.value == nil && first.lastOK == nil && first.error == GLMStartPlanUsage.readFailureMessage,
                   "first failure must not invent a value or success time")
        let local = GLMStartPlanUsage.Snapshot(records: [.init(startedAt: now, model: "glm", tokens: 5)])
        let recovered = GLMStartPlanUsage.merge(server, daily: daily, from: before, to: now, local: .success(local))
        let applied = GLMFreshness.apply(fresh: recovered.0, failure: recovered.2, old: old,
                                         oldLastOK: oldTime, oldError: failure.2, now: now)
        try expect(applied.value?.totalTokens == 15 && applied.value?.byModel.first?.tokens == 15
                   && applied.lastOK == now && applied.error == nil && recovered.1?.first?.tokens == 15,
                   "recovery must merge once and clear error")
        let empty = GLMStartPlanUsage.merge(server, daily: daily, from: before, to: now,
                                           local: .success(.init(records: [])))
        try expect(empty.0?.totalTokens == 10 && empty.1 == daily && empty.2 == nil,
                   "missing optional data must leave server data intact")
        if let root {
            let fixture = root.appendingPathComponent("start-plan-path-fixture", isDirectory: true)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
            let absent = try GLMStartPlanUsage.load(from: before, to: now,
                                                     databasePath: fixture.appendingPathComponent("absent.sqlite").path)
            try expect(absent.records.isEmpty, "a genuinely missing database must remain optional")
            // 速度和缓存卡与 Start Plan 共用同一路径；读不到目录不能当作没有用量。
            func expectStatsReadFailure(_ path: String) throws {
                let single = try? GLMLocalModelStats.load(from: before, to: now, databasePath: path)
                let batch = try? GLMLocalModelStats.loadAll(now: now, databasePath: path)
                try expect(batch == nil, "unreadable stats path replaced all periods with empty snapshots")
                try expect(single == nil, "unreadable stats path produced an empty snapshot")
            }
            let notDirectory = fixture.appendingPathComponent("not-a-directory")
            try Data().write(to: notDirectory)
            let invalidPath = notDirectory.appendingPathComponent("db.sqlite").path
            try expectStatsReadFailure(invalidPath)
            var rejected = false
            do { _ = try GLMStartPlanUsage.load(from: before, to: now, databasePath: invalidPath) }
            catch { rejected = true }
            try expect(rejected, "path errors other than ENOENT must not become empty usage")
            let lockedDirectory = fixture.appendingPathComponent("unsearchable", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedDirectory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedDirectory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDirectory.path) }
            let inaccessible = lockedDirectory.appendingPathComponent("db.sqlite").path
            var info = stat()
            if lstat(inaccessible, &info) != 0 && errno == EACCES {
                try expectStatsReadFailure(inaccessible)
                var denied = false
                do { _ = try GLMStartPlanUsage.load(from: before, to: now, databasePath: inaccessible) }
                catch { denied = true }
                try expect(denied, "permission failure must not become empty usage")
            }
        }
        try expect(GLMRefreshGuard.isCurrent(startGeneration: 4, currentGeneration: 4, credentialMatches: true),
                   "current connection must accept results")
        try expect(!GLMRefreshGuard.isCurrent(startGeneration: 4, currentGeneration: 5, credentialMatches: true),
                   "A-to-B-to-A must reject the old generation even when credentials match again")
        try expect(!GLMRefreshGuard.isCurrent(startGeneration: 4, currentGeneration: 4, credentialMatches: false),
                   "changed credentials must reject old results")

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        let lock = NSLock()
        var loads = 0
        var callbacks = 0
        let preload = GLMStartPlanPreload {
            lock.lock(); loads += 1; lock.unlock()
            entered.signal()
            _ = release.wait(timeout: .now() + 3)
            return local
        }
        try expect(entered.wait(timeout: .now() + 3) == .success, "preload did not start")
        for _ in 0..<3 {
            finished.enter()
            preload.get { result in
                if case .success = result { lock.lock(); callbacks += 1; lock.unlock() }
                finished.leave()
            }
        }
        // get() must have returned before releasing the loader; a blocking provider would deadlock here.
        release.signal()
        try expect(finished.wait(timeout: .now() + 3) == .success, "preload callbacks did not finish")
        lock.lock(); let observedLoads = loads; let observedCallbacks = callbacks; lock.unlock()
        try expect(observedLoads == 1 && observedCallbacks == 3, "windows did not share one query")

        let slowStarted = DispatchSemaphore(value: 0)
        let unblockSlow = DispatchSemaphore(value: 0)
        let timeoutDelivered = DispatchSemaphore(value: 0)
        let duplicate = DispatchSemaphore(value: 0)
        let slow = GLMStartPlanPreload(timeout: 0.05) {
            slowStarted.signal()
            _ = unblockSlow.wait(timeout: .now() + 3)
            return local
        }
        try expect(slowStarted.wait(timeout: .now() + 3) == .success, "slow preload did not start")
        let resultLock = NSLock()
        var timeoutCalls = 0
        var sawFailure = false
        slow.get { result in
            resultLock.lock()
            timeoutCalls += 1
            if case .failure = result { sawFailure = true }
            let calls = timeoutCalls
            resultLock.unlock()
            if calls == 1 { timeoutDelivered.signal() } else { duplicate.signal() }
        }
        try expect(timeoutDelivered.wait(timeout: .now() + 3) == .success, "preload timeout did not finish")
        resultLock.lock(); let timedOut = sawFailure; resultLock.unlock()
        try expect(timedOut, "preload timeout must report failure")
        var lateSubscriberFailed = false
        slow.get { result in if case .failure = result { lateSubscriberFailed = true } }
        try expect(lateSubscriberFailed, "subscriber after timeout must see the same failure")
        unblockSlow.signal()
        try expect(duplicate.wait(timeout: .now() + 0.2) == .timedOut,
                   "late loader result must not deliver a second callback")
    }
}
