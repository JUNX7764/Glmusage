import Foundation

/// status.json 写盘器（运行状态自诊断文件；内容只有渲染行/剩余比例/错误文案/时间戳，无凭据）。
///
/// 2026-11-21 写盘加固（原实现：updateUI 每 10s 主线程同步写盘，仅 1s 限频、`data.write` 无 .atomic）：
/// - 主线程只构造不可变快照并提交；序列化、去重判定与落盘全部在专用串行队列。
///   上一轮写盘进行中到来的新快照合并为「待写最新快照」（pending 单槽覆盖 + 单排空块），不排队多次。
/// - 同目录原子替换，读侧不会看到半截 JSON；写失败保留旧文件与旧时间戳（与旧 `try?` 行为
///   一致，不崩溃），下一次提交按原内容重试。
/// - 内容去重 + 60s 心跳：只在比较时忽略逐轮变化的尝试时间和正常额度成功时间，
///   按 sortedKeys 稳定序列化后与上次成功写盘内容逐字节比对。相同且距
///   上次成功写盘 <60s → 跳过。距上次成功写盘 ≥60s 强制心跳写一次（以最新快照刷新时间戳
///   字段与文件 mtime）。活性信号保留：部署验收靠 status.json 的 updatedAt/文件 mtime 确认
///   进程存活；稳态写盘从 ~8640 次/天降到 ~1440 次/天 + 变化驱动。
final class GLMStatusWriter {
    /// 一次待写快照：payload 已含 updatedAt/lastAttemptAt，由调用方（主线程）构造，提交后不可变。
    struct Snapshot {
        let payload: [String: Any]
    }

    /// 去重比对剔除的「逐周期时间戳」字段：每轮刷新必变，不代表诊断内容变化；
    /// 真实写盘（变化驱动/心跳）时以最新快照值刷新到文件。
    static let writeMomentKeys: Set<String> = ["updatedAt", "lastAttemptAt"]

    private let directory: String
    private let fileName: String
    private let heartbeatInterval: TimeInterval
    private let clock: () -> Date
    private let performWrite: (Data, URL) throws -> Void
    private let serialQueue: DispatchQueue
    private let writes = DispatchGroup()

    // 以下状态仅在 serialQueue 上访问
    private var pending: Snapshot?
    private var flushScheduled = false
    private var lastWrittenNormalized: Data?
    private var lastWriteAt: Date?

    /// - Parameters:
    ///   - directory: status.json 所在目录（不存在时写盘前自动创建）。
    ///   - heartbeatInterval: 距上次成功写盘超过该秒数后，即使内容未变也强制心跳写一次。
    ///   - clock: 队列内取「当前时刻」；self-test 注入固定时钟做确定性验证。
    ///   - performWrite: 实际落盘；self-test 可注入记录/抛错实现。
    init(directory: String,
         fileName: String = "status.json",
         heartbeatInterval: TimeInterval = 60,
         queue: DispatchQueue = DispatchQueue(label: "GlmUsage.status-writer"),
         clock: @escaping () -> Date = { Date() },
         performWrite: @escaping (Data, URL) throws -> Void = { data, url in
             try GLMPrivateFile.write(data, to: url, synchronize: false)
         }) {
        self.directory = directory
        self.fileName = fileName
        self.heartbeatInterval = heartbeatInterval
        self.serialQueue = queue
        self.clock = clock
        self.performWrite = performWrite
    }

    /// 主线程入口：只登记最新快照并确保有一个排空块在队列上；不序列化、不触盘、不阻塞。
    func submit(_ snapshot: Snapshot) {
        serialQueue.async(group: writes) { [weak self] in
            guard let self else { return }
            self.pending = snapshot
            guard !self.flushScheduled else { return }   // 已有排空块会带走 pending，不重复排块
            self.flushScheduled = true
            self.serialQueue.async(group: self.writes) { [weak self] in self?.flush() }
        }
    }

    /// 登记和排空都计入同一组。写入卡住时，调用线程仍能在指定期限内退出。
    func waitForIdle(timeout: TimeInterval = 5) -> Bool {
        writes.wait(timeout: .now() + max(0, timeout)) == .success
    }

    /// 排空 pending（仅 serialQueue）：写盘中新提交的快照在下一轮循环带走，队列上永远不积压多次写盘。
    private func flush() {
        flushScheduled = false
        while let snapshot = pending {
            pending = nil
            writeOnce(snapshot)
        }
    }

    private func writeOnce(_ snapshot: Snapshot) {
        let now = clock()
        guard let normalized = Self.normalizedData(of: snapshot.payload) else { return }   // 序列化失败不写（与旧 try? 一致）
        if let last = lastWrittenNormalized, normalized == last,
           let lastWrite = lastWriteAt, now >= lastWrite, now.timeIntervalSince(lastWrite) < heartbeatInterval {
            return   // 内容未变且心跳窗口内：跳过（文件保持上次成功写盘的时间戳/mtime）
        }
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: snapshot.payload,
                                                  options: [.prettyPrinted, .sortedKeys])
            try performWrite(data, URL(fileURLWithPath: directory + "/" + fileName))
            lastWrittenNormalized = normalized
            lastWriteAt = now
        } catch {
            // 写失败静默保留旧文件（不崩，与旧 try? 行为一致）；指纹/心跳时刻不更新，下次提交重试
        }
    }

    /// 规范化 payload：剔除逐周期时间戳字段后按 sortedKeys 稳定序列化，作为去重指纹。
    static func normalizedData(of payload: [String: Any]) -> Data? {
        var normalized = payload
        for key in writeMomentKeys { normalized.removeValue(forKey: key) }
        // 5H / 7D 每 10 秒都会刷新 lastSuccess。保留首次成功、失败时的原时间及所有慢项变化。
        if var success = payload["lastSuccess"] as? [String: String] {
            let errors = payload["errors"] as? [String: String]
            let warnings = payload["warnings"] as? [String: String]
            let stale = payload["stale"] as? [String: Bool]
            for key in ["fiveHour", "week"] where success[key]?.isEmpty == false
                && errors?[key]?.isEmpty != false && warnings?[key]?.isEmpty != false && stale?[key] != true {
                success[key] = "present"
            }
            normalized["lastSuccess"] = success
        }
        return try? JSONSerialization.data(withJSONObject: normalized, options: [.sortedKeys])
    }
}
