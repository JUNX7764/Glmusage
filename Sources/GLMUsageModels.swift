import Cocoa
import SQLite3

// MARK: - 用量数据模型

/// quota/limit 返回的一条窗口限制（credit 额度）
struct LimitEntry {
    var label: String          // "5 小时窗口" / "7 天额度"
    var isFiveHour: Bool
    var limit: Double          // usage 字段 = 窗口总额度（credits）
    var used: Double           // currentValue
    var remaining: Double
    var usedRatio: Double      // 0..1（由 usage / remaining 推导，保证与剩余 credits 一致）
    var reset: Date?
    var usedRemainingRatio: Double { max(0, min(1, 1 - usedRatio)) }  // 剩余比例
}

/// model-usage 返回的时间窗统计
struct ModelUsage {
    var totalTokens: Double
    var totalCalls: Double
    var byModel: [(name: String, tokens: Double)]
    var startTokens: Double = 0
    var startCalls: Int = 0
}

/// Token 板块按模型明细：按用量降序、过滤 0，平局按名称排序保证稳定
enum TokenModelList {
    static func visible(_ models: [(name: String, tokens: Double)]) -> [(name: String, tokens: Double)] {
        var totals: [String: (name: String, tokens: Double)] = [:]
        for model in models where model.tokens > 0 {
            let name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = name.lowercased()
            let old = totals[key]
            totals[key] = (old?.name ?? name, (old?.tokens ?? 0) + model.tokens)
        }
        return totals.values.sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.name < $1.name }
    }
}

/// 单日用量桶：tokens=nil 表示该自然日无任何记录（缺失），与「有记录的零日」严格区分，
/// 缺失日不参与比较（不得当 0 合成）。
struct GLMDayBucket: Equatable {
    let day: Date
    let tokens: Double?
}

/// fileExists 无法区分缺库与权限、目录等错误。只有 ENOENT 可以返回空快照，
/// 其余错误沿用各读取器的失败处理，避免空快照覆盖上次成功的统计。
private func usageDatabaseExists(at path: String, orThrow failure: Error) throws -> Bool {
    var info = stat()
    if lstat(path, &info) == 0 { return true }
    if errno == ENOENT { return false }
    throw failure
}

/// Start Plan 通过 ZCode 自有网关计量，未进入 Coding Plan 的 model-usage。
/// balance 仅有额度桶累计值，周期统计必须使用本机逐次请求记录。
enum GLMStartPlanUsage {
    struct ReadFailure: Error {}

    struct Record {
        let startedAt: Date
        let model: String
        let tokens: Double
    }

    struct Snapshot {
        let records: [Record]
        // 同一 SQLite 读事务内取得性能样本。字段不可用时不影响用量本身。
        var performance: [GLMLocalModelStats.Period: GLMLocalModelStats.Snapshot]? = [:]

        func merging(_ usage: ModelUsage, from: Date, to: Date) -> ModelUsage {
            let included = records.filter { $0.startedAt >= from && $0.startedAt <= to }
            let models = TokenModelList.visible(usage.byModel + included.map { (name: $0.model, tokens: $0.tokens) })
            let extra = included.reduce(0) { $0 + $1.tokens }
            return ModelUsage(totalTokens: usage.totalTokens + extra,
                              totalCalls: usage.totalCalls + Double(included.count),
                              byModel: models, startTokens: extra, startCalls: included.count)
        }

        func merging(_ buckets: [GLMDayBucket], calendar: Calendar = .current) -> [GLMDayBucket] {
            var totals: [Date: Double] = [:]
            for record in records {
                totals[calendar.startOfDay(for: record.startedAt), default: 0] += record.tokens
            }
            // 官方缺失日仍为未知，不能用局部的赠送记录冒充完整日统计。
            return buckets.map { bucket in
                GLMDayBucket(day: bucket.day, tokens: bucket.tokens.map { $0 + (totals[bucket.day] ?? 0) })
            }
        }
    }

    static func load(from: Date, to: Date, databasePath: String = NSHomeDirectory()
                     + "/.zcode/cli/db/db.sqlite", calendar: Calendar = .current) throws -> Snapshot {
        guard try usageDatabaseExists(at: databasePath, orThrow: ReadFailure()) else {
            return Snapshot(records: [])
        }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 1_000)

        // 在 WAL 持续写入期间，赠送用量和性能卡也必须看到同一个数据库版本。
        guard sqlite3_exec(database, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw ReadFailure() }
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
        // 每个主键对应一次实际请求尝试。重试产生的额外消耗保留，付费订阅不重复计入。
        // provider_total_tokens 已包含缓存输入，不能再累加 cache_read_input_tokens。
        let query = """
            SELECT started_at, model_id, COALESCE(provider_total_tokens, computed_total_tokens)
            FROM model_usage
            WHERE provider_id IN ('account:bigmodel-start-plan', 'builtin:bigmodel-start-plan')
              AND started_at >= ? AND started_at <= ? AND status != 'running'
              AND COALESCE(provider_total_tokens, computed_total_tokens) > 0
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            // 较早的 ZCode 尚未保存逐次请求表，保留原有服务端统计。
            if String(cString: sqlite3_errmsg(database)) == "no such table: model_usage" {
                return Snapshot(records: [])
            }
            throw ReadFailure()
        }
        // 日图的首日沿用官方自然日口径，周期总量再按精确的窗口起点筛选。
        sqlite3_bind_double(statement, 1, calendar.startOfDay(for: from).timeIntervalSince1970 * 1_000)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970 * 1_000)
        var records: [Record] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  let rawModel = sqlite3_column_text(statement, 1),
                  sqlite3_column_type(statement, 2) == SQLITE_INTEGER else { throw ReadFailure() }
            let tokens = sqlite3_column_double(statement, 2)
            let model = String(cString: rawModel).trimmingCharacters(in: .whitespacesAndNewlines)
            guard tokens.isFinite, tokens > 0, !model.isEmpty else { throw ReadFailure() }
            records.append(Record(startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0) / 1_000),
                                  model: model, tokens: tokens))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw ReadFailure() }
        let samples = try? GLMLocalModelStats.planWindows(now: to, calendar: calendar, database: database)
        return Snapshot(records: records, performance: samples)
    }
}

/// 模型速度卡 + 缓存命中卡的本机只读统计（一次窗口查询同时产出两组数据）。
/// 数据事实（2026-11-15 实测，docs/plans/2026-11-15-speed-cache-cards.md）：
/// - 表 `model_usage` 每行 = 一次实际请求尝试（重试各占一行），时间戳为毫秒。
/// - 近 7 天 decode 速度基线：glm-5.3-flashx 153.2 tok/s/首字 2.3s、GLM-5.3-Flash 58.1/3.9s、
///   k3.1-pro 39.7/8.7s、claude-sonnet-5-5 130.6/6.4s；GLM-5.3-Flash 有 2354 请求仅 1712 个
///   有效速度样本（73%）——tok/s 只基于有效速度样本计算，非流式/失败的请求不参与。
/// - `input_tokens` 即总输入、已包含缓存部分（cache_read_input_tokens ⊆ input_tokens，
///   13739 行含缓存样本中 cache_read > input 反例为 0）；`cache_creation_input_tokens`
///   本机当前全为 0，但实现不得假设恒为 0，按字段语义并入输入侧理解。
/// - 近 7 天缓存基线：GLM-5.3-Flash 96%（316.3M/328.4M）、k3.1-pro 98%、glm-5.3-flashx 97%、
///   claude-sonnet-5-5 76%（24.0M/31.8M）；个别模型整窗无缓存 → 显示 `—` 而非 0%。
/// 口径（实现逐条对齐计划，不得自行发挥）：
/// - 剔除行：`cancelled_by_user = 1`、`status = 'running'`；模型按小写分组，显示名保留
///   首次（最早）出现的大小写（对齐 GLMStartPlanUsage.merging 约定）。
/// - decode 速度 = 1000 × SUM(output_tokens) / SUM(completed_at − first_token_at)，按模型
///   分组加权汇总，不做单请求平均；有效样本 = first_token_at 非空且 completed_at > first_token_at
///   且 output_tokens > 0。
/// - TTFT = AVG(time_to_first_token_ms)，仅统计 > 0 的行；显示一位小数秒，tok/s 显示整数。
/// - 命中率 = SUM(cache_read)/SUM(input)（input 为含缓存的总输入，整体行 = 全模型合计比值）；
///   缺少读取计量、读取量超过总输入或计数非法的行不进缓存分母；整窗均无读取或写入活动的模型
///   命中率为 nil（界面显示 `—`，与真实 0% 严格区分）。
/// - 缺表/库不存在 → 空快照（旧版 ZCode 合法状态）；schema 不识别（缺列/字段类型异常）→
///   ReadFailure 明确异常态，绝不静默置零。
/// - 2026-11-15 视觉对齐修订：明细行统计文案拆为两列右对齐（速度「tok/s|首字」、
///   缓存「命中|输入」），不再以 " · " 连接整串；仅文案函数返回形态变化，口径不变。
enum GLMLocalModelStats {
    struct ReadFailure: Error {}

    /// 两卡共享的统计周期；窗口起点日界对齐 Start Plan 读取器（本地自然日 0 点起算）
    enum Period: Int, CaseIterable {
        case today = 0, sevenDays = 1, thirtyDays = 2

        var label: String {
            switch self {
            case .today: return "今天"
            case .sevenDays: return "近 7 天"
            case .thirtyDays: return "近 30 天"
            }
        }

        /// 含今天的 1 / 7 / 30 个本地自然日。跨夏令时按日历移动，不按秒数倒推。
        func windowStart(now: Date, calendar: Calendar = .current) -> Date {
            let today = calendar.startOfDay(for: now)
            let offset = self == .today ? 0 : (self == .sevenDays ? -6 : -29)
            return calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: today) ?? today)
        }

        /// 空窗口文案（计划 UI 规格）：今天周期显示「今日样本不足」/「今日暂无数据」，均不算异常；
        /// 非 today 周期用通用文案，不把别的周期误标成「今日」。
        var emptySpeedText: String { self == .today ? "今日样本不足" : "样本不足" }
        var emptyCacheText: String { self == .today ? "今日暂无数据" : "暂无数据" }
    }

    /// 单个模型（或缓存卡「整体」行）在一个窗口内的统计
    struct ModelRow: Equatable {
        var name: String              // 首次出现的显示名（大小写保留）
        let requests: Int             // 通用剔除后的请求总数（有效样本占比的排障参考）
        let decodeSamples: Int        // 有效速度样本数
        let decodeTps: Double?        // 1000×Σ输出/Σ毫秒；无有效样本 → nil
        let avgTtftMs: Double?        // AVG(time_to_first_token_ms)，仅统计 > 0；无 → nil
        let outputTokens: Double      // 窗口内全部纳入行的输出合计（速度卡排序依据）
        let inputTokens: Double       // input_tokens>0 行的输入合计（已含缓存；缓存卡排序依据）
        let cacheReadTokens: Double   // input_tokens>0 行的缓存读取合计
        let cacheHitRate: Double?     // Σcache_read/Σinput；无缓存活动 → nil（显示 —）
    }

    struct Snapshot: Equatable {
        let rows: [ModelRow]
        let overall: ModelRow?

        /// 用量卡已完成去重、过滤和排序。无本机样本仍保留该行，不造 0% 或 0 tok/s。
        static func aligned(names: [String], samples: Snapshot?) -> Snapshot {
            var byName: [String: ModelRow] = [:]
            for row in samples?.rows ?? [] { byName[row.name.lowercased()] = row }
            let rows = names.map { name -> ModelRow in
                if var row = byName[name.lowercased()] {
                    row.name = name
                    return row
                }
                return ModelRow(name: name, requests: 0, decodeSamples: 0, decodeTps: nil,
                                avgTtftMs: nil, outputTokens: 0, inputTokens: 0, cacheReadTokens: 0, cacheHitRate: nil)
            }
            // 只用当前清单中有缓存计量的输入，按 Token 加权；没有缓存字段的模型不稀释命中率。
            let measured = rows.filter { $0.inputTokens > 0 && $0.cacheHitRate != nil }
            let input = measured.reduce(0.0) { $0 + $1.inputTokens }
            let cached = measured.reduce(0.0) { $0 + $1.cacheReadTokens }
            let overall = input > 0 ? ModelRow(name: "本机样本", requests: measured.reduce(0) { $0 + $1.requests },
                decodeSamples: 0, decodeTps: nil, avgTtftMs: nil, outputTokens: 0,
                inputTokens: input, cacheReadTokens: cached, cacheHitRate: cached / input) : nil
            return Snapshot(rows: rows, overall: overall)
        }
    }

    /// 速度卡行统计文案，拆两列返回，等宽数字字体下各列在 statsLine 固定列宽内右对齐成列。
    /// 列A = "153 tok/s"（无有效样本 → "—"）；列B = "首字2.3s"（无 TTFT → "—"）。
    /// tok/s 只基于有效速度样本；decodeSamples 保留在读取器输出中供排障与回归使用。
    static func speedStat(_ row: ModelRow) -> (speed: String, ttft: String) {
        let speed = row.decodeTps.flatMap { Int(exactly: $0.rounded()) }.map { "\($0) tok/s" } ?? "—"
        let ttft = row.avgTtftMs.flatMap { $0.isFinite ? String(format: "首字%.1fs", $0 / 1_000) : nil } ?? "—"
        return (speed, ttft)
    }

    /// 缓存卡行统计文案，拆两列：列A = "96% 命中"（无缓存活动模型 → "— 命中"，与 0% 区分）；
    /// 列B = "输入328M"
    static func cacheStat(_ row: ModelRow) -> (hit: String, input: String) {
        guard row.inputTokens > 0 else { return ("—", "—") }
        let hit = row.cacheHitRate.map { Fmt.pct($0) + " 命中" } ?? "— 命中"
        return (hit, "输入\(Fmt.compactTokens(row.inputTokens))")
    }

    /// 读取一个时间窗的统计（两卡共享一次查询）。只读打开 + busy timeout 1s；
    /// 库文件不存在或 model_usage 缺表 → 空快照（旧版 ZCode 合法状态）；表存在但缺列或
    /// 字段类型不识别 → ReadFailure（明确异常态，绝不静默置零）。
    static func load(from: Date, to: Date,
                     databasePath: String = NSHomeDirectory() + "/.zcode/cli/db/db.sqlite",
                     calendar: Calendar = .current) throws -> Snapshot {
        guard try usageDatabaseExists(at: databasePath, orThrow: ReadFailure()) else {
            return Snapshot(rows: [], overall: nil)
        }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 1_000)
        let startMs = calendar.startOfDay(for: from).timeIntervalSince1970 * 1_000
        return try queryWindows(windows: [(0, startMs)], to: to, database: database)[0]
            ?? Snapshot(rows: [], overall: nil)
    }

    /// 一次刷新的三个周期共用一个只读连接与单次 SQLite 查询（按近 30 天最大窗口扫描一次，
    /// 游标单次遍历按 started_at 同时累计到三个独立累加器）。每个周期各自维护独立的 order 与
    /// displayName，确保与逐周期独立 load 逐字节等价。
    static func loadAll(now: Date,
                        databasePath: String = NSHomeDirectory() + "/.zcode/cli/db/db.sqlite",
                        calendar: Calendar = .current) throws -> [Period: Snapshot] {
        guard try usageDatabaseExists(at: databasePath, orThrow: ReadFailure()) else {
            return Dictionary(uniqueKeysWithValues: Period.allCases.map { ($0, Snapshot(rows: [], overall: nil)) })
        }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 1_000)
        return try planWindows(now: now, calendar: calendar, database: database)
    }

    fileprivate static func planWindows(now: Date, calendar: Calendar, database: OpaquePointer?) throws -> [Period: Snapshot] {
        let windows = Period.allCases.map { period in
            (period, period.windowStart(now: now, calendar: calendar).timeIntervalSince1970 * 1_000)
        }
        return try queryWindows(windows: windows, to: now, database: database)
    }

    private struct Accum {
        var displayName: String
        var requests = 0
        var samples = 0
        var outputTokens: Double = 0
        var sampleOutput: Double = 0
        var sampleDurationMs: Double = 0
        var ttftSum: Double = 0
        var ttftCount = 0
        var inputTokens: Double = 0
        var cacheReadTokens: Double = 0
        var hasCacheActivity = false
    }

    private struct WindowAccumulator {
        let startMs: Double
        var order: [String] = []
        var accums: [String: Accum] = [:]

        mutating func add(key: String, model: String, output: Double,
                          firstToken: Double?, completed: Double?, ttft: Double?,
                          input: Double, cacheRead: Double?, cacheCreation: Double) {
            if accums[key] == nil { order.append(key); accums[key] = Accum(displayName: model) }
            var accum = accums[key]!
            accum.requests += 1
            accum.outputTokens += output
            // 有效速度样本：first_token_at 非空且 completed_at > first_token_at 且 output_tokens > 0
            if let firstToken, let completed, completed > firstToken, output > 0 {
                accum.samples += 1
                accum.sampleOutput += output
                accum.sampleDurationMs += completed - firstToken
            }
            // TTFT 仅统计 > 0 的行
            if let ttft, ttft > 0 { accum.ttftSum += ttft; accum.ttftCount += 1 }
            // input 已含缓存。非法计量不能拉低/抬高命中率，也不能把其他缺样本的行变成 0%。
            if input > 0, let cacheRead, cacheRead >= 0, cacheRead <= input, cacheCreation >= 0 {
                if cacheRead > 0 || cacheCreation > 0 { accum.hasCacheActivity = true }
                accum.inputTokens += input
                accum.cacheReadTokens += cacheRead
            }
            accums[key] = accum
        }

        func buildSnapshot() -> Snapshot {
            let rows = order.map { key -> ModelRow in
                let a = accums[key]!
                return ModelRow(name: a.displayName,
                                requests: a.requests,
                                decodeSamples: a.samples,
                                decodeTps: a.samples > 0 ? 1_000 * a.sampleOutput / a.sampleDurationMs : nil,
                                avgTtftMs: a.ttftCount > 0 ? a.ttftSum / Double(a.ttftCount) : nil,
                                outputTokens: a.outputTokens,
                                inputTokens: a.inputTokens,
                                cacheReadTokens: a.cacheReadTokens,
                                cacheHitRate: a.hasCacheActivity && a.inputTokens > 0
                                    ? a.cacheReadTokens / a.inputTokens : nil)
            }
            if rows.isEmpty { return Snapshot(rows: [], overall: nil) }
            let totalInput = rows.reduce(0.0) { $0 + $1.inputTokens }
            let totalCacheRead = rows.reduce(0.0) { $0 + $1.cacheReadTokens }
            let anyActivity = order.contains { accums[$0]!.hasCacheActivity }
            let overall = ModelRow(name: "整体",
                                   requests: rows.reduce(0) { $0 + $1.requests },
                                   decodeSamples: rows.reduce(0) { $0 + $1.decodeSamples },
                                   decodeTps: nil, avgTtftMs: nil,
                                   outputTokens: rows.reduce(0.0) { $0 + $1.outputTokens },
                                   inputTokens: totalInput,
                                   cacheReadTokens: totalCacheRead,
                                   cacheHitRate: anyActivity && totalInput > 0 ? totalCacheRead / totalInput : nil)
            return Snapshot(rows: rows, overall: overall)
        }
    }

    /// 单次 SQL 扫描驱动单个或多个时间窗的聚合（按 started_at ASC 升序读取，
    /// 每个窗口各自维护独立的 order 与 displayName，保证首现大小写口径与独立查询一致）。
    private static func queryWindows<Key: Hashable>(
        windows: [(Key, Double)],
        to: Date,
        database: OpaquePointer?
    ) throws -> [Key: Snapshot] {
        guard let minStartMs = windows.map(\.1).min() else { return [:] }
        // 通用剔除（计划口径）：cancelled_by_user=1 与 status='running' 的行不进任何统计；
        // 按时间升序读取，保证模型显示名保留首次（最早）出现的大小写。
        let query = """
            SELECT started_at, model_id, status, cancelled_by_user, output_tokens,
                   first_token_at, completed_at, time_to_first_token_ms,
                   input_tokens, cache_read_input_tokens, cache_creation_input_tokens
            FROM model_usage
            WHERE started_at >= ? AND started_at <= ?
              AND provider_id IN ('account:bigmodel-start-plan', 'builtin:bigmodel-start-plan',
                                  'account:bigmodel-individual-coding-plan', 'builtin:bigmodel-individual-coding-plan')
              AND COALESCE(cancelled_by_user, 0) != 1
              AND COALESCE(status, '') != 'running'
            ORDER BY started_at ASC
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            // 尚无逐次请求表的旧版 ZCode → 空态；表结构不识别（缺列）→ 明确失败，不静默造 0
            if String(cString: sqlite3_errmsg(database)) == "no such table: model_usage" {
                return Dictionary(uniqueKeysWithValues: windows.map { ($0.0, Snapshot(rows: [], overall: nil)) })
            }
            throw ReadFailure()
        }
        // 日界对齐 Start Plan 读取器：窗口首日按本地自然日 0 点准入
        sqlite3_bind_double(statement, 1, minStartMs)
        sqlite3_bind_double(statement, 2, to.timeIntervalSince1970 * 1_000)
        var buckets = windows.map { WindowAccumulator(startMs: $0.1) }
        func cell(_ index: Int32) throws -> Double? {
            switch sqlite3_column_type(statement, index) {
            case SQLITE_INTEGER, SQLITE_FLOAT:
                let value = sqlite3_column_double(statement, index)
                return value.isFinite ? value : nil
            case SQLITE_NULL: return nil
            default: throw ReadFailure()   // 字段类型不识别 = schema 守卫，不静默造 0
            }
        }
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  let rawModel = sqlite3_column_text(statement, 1) else { throw ReadFailure() }
            let startedAtMs = sqlite3_column_double(statement, 0)
            let model = String(cString: rawModel).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty else { throw ReadFailure() }
            let output = max(0, try cell(4) ?? 0)
            let firstToken = try cell(5)
            let completed = try cell(6)
            let ttft = try cell(7)
            let input = try cell(8) ?? 0
            let cacheRead = try cell(9)
            let cacheCreation = try cell(10) ?? 0
            let key = model.lowercased()
            for i in buckets.indices where startedAtMs >= buckets[i].startMs {
                buckets[i].add(key: key, model: model, output: output,
                               firstToken: firstToken, completed: completed, ttft: ttft,
                               input: input, cacheRead: cacheRead, cacheCreation: cacheCreation)
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw ReadFailure() }
        var results: [Key: Snapshot] = [:]
        for (i, window) in windows.enumerated() {
            results[window.0] = buckets[i].buildSnapshot()
        }
        return results
    }
}

// MARK: - 每日用量（近 30 天，含今日未走完的部分累计）
//
// 数据来源：30 天慢刷新的 model-usage 响应 + 本机 Start Plan 逐次用量，不新增请求/定时器。
// 真实接口口径（2026-11-06 只读验收，主会话探针，与 totalUsage 逐日求和精确配平）：
// granularity=daily，x_time 为本地自然日 "yyyy-MM-dd" 标签（30 天窗返回 31 个、
// 严格递增、零缺口、首标签=请求起点日），modelDataList[].tokensUsage 与标签按下标对齐。
// 2026-11-07 起窗口含今日（对齐 KimiUsage/CodexUsage 的「今日」口径），不再止于昨日：
// 今日柱随当日用量增长，比较条同口径（今日 vs 昨日、含今日的 7 日 vs 再前 7 日）。
// 公开实现（CodexBar zai.js）的小时粒度假设与真实响应不符——以验收口径为准。
// 字段依据公开实现交叉证实（CodexBar Sources/CodexBarCore/Resources/Plugins/zai.js：
// data.x_time 时间标签数组 + data.modelDataList[].tokensUsage 与其按下标对齐）；
// 官方 glm-plan-usage 插件对同一响应只 dump 不解析，官方 schema 未公开——
// 真实接口 Gate 未验证，字段缺失/畸形时生产界面显示明确空态（暂不可用/数据不足），绝不造 0。

enum GLMDailyUsage {
    /// 真实接口 Gate：已于 2026-11-06 主会话只读验收确认（本机凭据一次 GET model-usage，
    /// 30 天窗）：HTTP/code 200，data.granularity=daily，x_time 为本地自然日 "yyyy-MM-dd"
    /// 标签（31 个、严格递增、零缺口、首标签=请求起点日、含今日部分累计），
    /// modelDataList[].tokensUsage 与标签按下标对齐且无 null/负值/重名模型，
    /// 逐日求和与 totalUsage.totalTokensUsage 精确配平。此前官方插件对响应只 dump
    /// 不解析、公开实现的小时粒度假设与真实不符，故当时保持空态直到验收。
    /// 解析失败/口径漂移时上层整体拒绝进入空态，绝不造 0。
    static let productionGateConfirmed = true

    /// 严格解析出的日序列：times 与 totals 等长且按时间严格递增
    struct Timeline {
        let times: [Date]
        let totals: [Double]
    }

    /// model-usage 响应 → 日序列。任一异常整体拒绝（返回 nil）：
    /// 标签缺失/非字符串/格式不符/时间重复乱序、tokensUsage 缺失/长度不齐/
    /// null/负值/非有限值、modelDataList 缺失或为空——未知日不得当 0。
    /// 标签为日粒度 "yyyy-MM-dd"（2026-11-06 只读验收口径，granularity=daily）；
    /// 解析失败即整体拒绝进入空态，不猜测。
    static func parseTimeline(_ data: [String: Any], timeZone: TimeZone = .current) -> Timeline? {
        guard let rawLabels = data["x_time"] as? [Any], !rawLabels.isEmpty else { return nil }
        guard let rawModels = data["modelDataList"] as? [[String: Any]], !rawModels.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = timeZone
        // 日标签指整个自然日。先用正午解析，再取当日首个实际存在的时刻。
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        formatter.defaultDate = calendar.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: 12))
        var times: [Date] = []
        times.reserveCapacity(rawLabels.count)
        for raw in rawLabels {
            // round-trip 校验：ICU 对分隔符/补零宽松（"2026/11/05" 也能被 "yyyy-MM-dd" 解析），
            // 必须反向格式化后与原文全等，确保标签确实是规定格式，不靠猜
            guard let text = raw as? String, let noon = formatter.date(from: text),
                  formatter.string(from: noon) == text else { return nil }
            let date = calendar.startOfDay(for: noon)
            if let last = times.last, date <= last { return nil }   // 严格递增：重复/乱序直接拒绝
            times.append(date)
        }
        var totals = [Double](repeating: 0, count: times.count)
        var seenModelNames = Set<String>()
        for model in rawModels {
            guard let values = model["tokensUsage"] as? [Any], values.count == times.count else { return nil }
            // 同名模型重复行可能把同一用量计入两次（与 totalUsage 配不平且无法归因），整体拒绝
            let name = model["modelName"] as? String ?? "?"
            guard seenModelNames.insert(name).inserted else { return nil }
            for (index, raw) in values.enumerated() {
                guard let number = GLMNumber.finite(raw), number >= 0 else { return nil }
                let next = totals[index] + number
                guard next.isFinite else { return nil }   // 求和溢出（inf）按无效序列拒绝
                totals[index] = next
            }
        }
        return Timeline(times: times, totals: totals)
    }

    /// 日序列 → 最近 days 个自然日桶（旧→新，含今日未走完的部分累计；
    /// 2026-11-07 起不再止于昨日，对齐 KimiUsage/CodexUsage 的「今日」口径）。
    /// 日粒度直映射（2026-11-06 只读验收确认服务端按本地自然日汇总，无需本地小时网格/DST 推断）：
    /// - 桶范围 = today-(days-1) ... today；今日柱为当日部分累计（随用时增长）；窗口外的标签丢弃；
    /// - coverageStart（请求窗口起点）所在日按自然日对齐后准入——服务端日标签
    ///   即该自然日的汇总（今日为部分累计），不再按小时覆盖率判缺失；
    /// - 桶范围内序列缺失的日期 → tokens=nil（数据不足），绝不补 0。
    /// 注意：timeline 求和与响应 totalUsage（周期表数字）不承诺配平，两者来源独立。
    static func frame(from timeline: Timeline, calendar: Calendar = .current,
                      now: Date, days: Int = 30, coverageStart: Date? = nil) -> [GLMDayBucket]? {
        guard days > 0, timeline.times.count == timeline.totals.count else { return nil }
        let todayStart = calendar.startOfDay(for: now)
        guard let first = calendar.date(byAdding: .day, value: -(days - 1), to: todayStart) else { return nil }
        let oldest = max(calendar.startOfDay(for: first), coverageStart.map { calendar.startOfDay(for: $0) } ?? .distantPast)
        var sums: [Date: Double] = [:]
        for (index, raw) in timeline.times.enumerated() {
            guard timeline.totals[index].isFinite, timeline.totals[index] >= 0 else { return nil }
            let day = calendar.startOfDay(for: raw)
            if day >= oldest && day <= todayStart { sums[day] = timeline.totals[index] }
        }
        var buckets: [GLMDayBucket] = []
        buckets.reserveCapacity(days)
        for offset in 0..<days {
            guard let date = calendar.date(byAdding: .day, value: offset - (days - 1), to: todayStart) else { return nil }
            // 某些时区在午夜切换夏令时，当天的 01:00 不是其他日期的日界。
            let day = calendar.startOfDay(for: date)
            buckets.append(GLMDayBucket(day: day, tokens: sums[day]))
        }
        return buckets
    }
}

/// 每日两项比较的纯逻辑（PRD §6.3，实现规则不进界面脚注）：
/// 百分比 = (当前 − 基期) / 基期 × 100%，一位小数；双方 0 或 |pct|<0.05 → 持平；
/// 基期 0 且当前 > 0 → 「新增 N」；任一必要日缺失 → 「数据不足」。
enum GLMUsageComparison {
    enum Direction { case increase, decrease, neutral }
    enum Outcome: Equatable {
        case percent(String)   // "+7.4%" / "-3.2%"（中性展示，不暗示增减好坏）
        case flat              // 持平
        case added(String)     // 新增 1.2K
        case insufficient      // 数据不足

        var text: String {
            switch self {
            case .percent(let value), .added(let value): return value
            case .flat: return "持平"
            case .insufficient: return "数据不足"
            }
        }

        /// 非数值结果（持平/数据不足）在比较条中用弱化色，数值结果用正常强调色
        var isMuted: Bool {
            switch self {
            case .percent, .added: return false
            case .flat, .insufficient: return true
            }
        }

        var direction: Direction {
            switch self {
            case .percent(let value): return value.hasPrefix("-") ? .decrease : .increase
            case .added: return .increase
            case .flat, .insufficient: return .neutral
            }
        }
    }

    /// 窗口求和：任一日缺失（tokens=nil）→ nil（缺失不能当 0 参与比较）
    static func sum(_ buckets: [GLMDayBucket]) -> Double? {
        guard !buckets.isEmpty else { return nil }
        var total: Double = 0
        for bucket in buckets {
            guard let tokens = bucket.tokens else { return nil }
            total += tokens
        }
        return total
    }

    static func outcome(current: Double?, base: Double?) -> Outcome {
        guard let current = current, let base = base else { return .insufficient }
        if current == 0 && base == 0 { return .flat }
        if base == 0 { return .added("新增 \(Fmt.tokens(current))") }
        let pct = (current - base) / base * 100
        if abs(pct) < 0.05 { return .flat }   // |pct|<0.05 归持平：一位小数下防显示 "-0.0%"
        return .percent(String(format: "%+.1f%%", pct))
    }

    /// 面板两项比较：D=最后一日（今日，未走完的部分累计，与柱图末端一致）；
    /// 较昨日 = 今日 vs 昨日；较前 7 天 = 含今日的 7 日 vs 再前 7 日（14 日全覆盖才比较）
    static func dailyPair(buckets: [GLMDayBucket]) -> (dayOnDay: Outcome, weekOnWeek: Outcome) {
        let dayOnDay = outcome(current: buckets.last?.tokens,
                               base: buckets.count >= 2 ? buckets[buckets.count - 2].tokens : nil)
        let weekCurrent = buckets.count >= 7 ? sum(Array(buckets.suffix(7))) : nil
        let weekBase = buckets.count >= 14 ? sum(Array(buckets.suffix(14).prefix(7))) : nil
        return (dayOnDay, outcome(current: weekCurrent, base: weekBase))
    }
}

struct ToolUsage {
    var networkSearch: Double
    var webRead: Double
}

/// 重置卡（官方名：额度重置卡）：按窗口类型分组的未过期卡到期时间（已过滤 expire_at <= now）
struct ResetCards {
    var fiveHour: [Date]?
    var week: [Date]?

    func availableCount(now: Date) -> Int? {
        guard let fiveHour = fiveHour, let week = week else { return nil }
        return GLMFreshness.availableCards(fiveHour, now: now).count
            + GLMFreshness.availableCards(week, now: now).count
    }
}

/// 重置卡类型（服务器 reset_type 取值）
enum ResetCardType: String {
    case fiveHour = "FIVE_HOUR"
    case week = "WEEK"
    var displayName: String { self == .fiveHour ? "5 小时重置卡" : "周重置卡" }
}

/// 使用重置卡的结果：retryable=true 表示结果未知（网络/5xx/响应不完整），保留同一幂等 key 重试不会重复扣卡
struct ResetUseOutcome {
    var used: Bool
    var error: String?
    var retryable: Bool
}


// 套餐身份仅来自明确的服务端名称或额度等级；颜色与用量告警相互独立。
enum GLMPlanTier: Equatable {
    case free, trial, lite, pro, max, teamStandard, teamAdvanced, unknown

    var title: String? {
        switch self {
        case .free: return "Free"
        case .trial: return "Trial"
        case .lite: return "Lite"
        case .pro: return "Pro"
        case .max: return "Max"
        case .teamStandard: return "Team Standard"
        case .teamAdvanced: return "Team Advanced"
        case .unknown: return nil
        }
    }
    static func subscription(_ name: String?) -> GLMPlanTier {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return .unknown }
        let normalized = name.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        switch normalized {
        case "free", "glm coding free", "glm coding plan free": return .free
        case "start", "trial", "glm coding start", "glm coding trial", "glm coding plan start", "glm coding plan trial": return .trial
        case "lite", "glm coding lite", "glm coding plan lite", "glm coding lite v1", "glm coding lite v2", "v1 lite", "v2 lite", "glm coding v1 lite", "glm coding v2 lite": return .lite
        case "pro", "glm coding pro", "glm coding plan pro", "glm coding pro v1", "glm coding pro v2", "v1 pro", "v2 pro", "glm coding v1 pro", "glm coding v2 pro": return .pro
        case "max", "glm coding max", "glm coding plan max", "glm coding max v1", "glm coding max v2", "v1 max", "v2 max", "glm coding v1 max", "glm coding v2 max": return .max
        case "team standard", "glm coding team standard", "glm coding plan team standard": return .teamStandard
        case "team advanced", "glm coding team advanced", "glm coding plan team advanced": return .teamAdvanced
        default: return .unknown
        }
    }
    static func quota(_ level: String?) -> GLMPlanTier {
        switch level?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "lite": return .lite
        case "pro": return .pro
        case "max": return .max
        default: return .unknown
        }
    }
    // 订阅等级固定色；不依赖额度、告警或外观模式。
    var theme: NSColor {
        let rgb: (CGFloat, CGFloat, CGFloat)
        switch self {
        case .free: rgb = (148,155,166)        // #949BA6
        case .trial: rgb = (22,166,161)       // #16A6A1
        case .lite: rgb = (40,135,232)        // #2887E8
        case .pro: rgb = (139,92,246)         // #8B5CF6
        case .max, .teamStandard: rgb = (226,162,58) // #E2A23A
        case .teamAdvanced: rgb = (228,107,69) // #E46B45
        case .unknown: rgb = (148,155,166)
        }
        return NSColor(srgbRed: rgb.0/255, green: rgb.1/255, blue: rgb.2/255, alpha: 1)
    }
    var foreground: NSColor { theme }
    static func resolve(subscription: SubscriptionInfo?, subscriptionFresh: Bool, level: String?, levelFresh: Bool) -> GLMPlanTier {
        let sub = subscriptionFresh ? self.subscription(subscription?.name) : .unknown
        if sub != .unknown { return sub }
        return levelFresh ? quota(level) : .unknown
    }
}

/// 套餐订阅信息（subscription/list）
struct SubscriptionInfo {
    var name: String
    var expireDate: Date?
}

struct UsageData {
    var fiveHour: LimitEntry?
    var week: LimitEntry?
    var level: String?                 // 套餐等级 lite/pro/max...
    var performance: [GLMLocalModelStats.Period: GLMLocalModelStats.Snapshot]?
    var tokensToday: ModelUsage?
    var tokens7d: ModelUsage?
    var tokens30d: ModelUsage?
    var dailyTokens: [GLMDayBucket]?   // 每日用量：近 30 自然日桶含今日部分累计（缺失日=nil≠0；Gate 已于 2026-11-06 验收开启）
    var dailyTokensError: String?      // 仅用于 freshness 保留旧值，界面不显示技术错误
    var accountEmail: String?          // 头部可选邮箱（仅现有凭据内可靠可得；绝不写 status.json/日志）
    var accountEmailIsZCode = false     // 手动套餐连接时只表示 ZCode 身份，不代表套餐 Key 的身份
    var tools30d: ToolUsage?
    var resetCards: ResetCards?        // 重置卡（额度重置卡）可用列表
    var resetCardsError: String?
    var subscription: SubscriptionInfo?
    var subscriptionSucceeded = false
    var quotaError: String?
    var tokensError: String?
    var fiveHourError: String?
    var weekError: String?
    var fiveHourWarning: String?
    var weekWarning: String?
    var tokensTodayError: String?
    var tokens7dError: String?
    var tokens30dError: String?
    var toolsError: String?
    var fiveHourCardsError: String?
    var weekCardsError: String?
    var subscriptionError: String?
}

enum GLMNumber {
    static func finite(_ value: Any?) -> Double? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let number = Double(trimmed), number.isFinite else { return nil }
            return number
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = finite(value), number.rounded(.towardZero) == number,
              number >= Double(Int.min), number < Double(Int.max) else { return nil }
        return Int(number)
    }

    static func nonnegativeRoundedInteger(_ value: Any?) -> Int? {
        guard let number = finite(value), number >= 0 else { return nil }
        return Int(exactly: number.rounded())
    }
}
