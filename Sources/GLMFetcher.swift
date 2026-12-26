import Foundation

// MARK: - 网络请求（智谱开放平台监控接口）
//
// 三个接口均来自官方 glm-plan-usage 插件（zai-org/zai-coding-plugins）：
//   GET {base}/api/monitor/usage/quota/limit                    额度窗口（无参数）
//   GET {base}/api/monitor/usage/model-usage?startTime=&endTime= 按小时 token/调用数
//   GET {base}/api/monitor/usage/tool-usage?startTime=&endTime=  MCP 工具次数
// 时间参数为本地时区 "yyyy-MM-dd HH:mm:ss"；面板连接使用官方接口约定的原始 API Key，旧凭据沿用 Bearer。
// token 统计由服务端完成，无需扫描本地会话日志（与 KimiUsage 的差异点）。
// 另有两个扩展接口：
//   GET https://zcode.z.ai/api/v1/coding-plan/reset/status  重置卡（额度重置卡），
//       需 Authorization/X-Bigmodel-Authorization/Bigmodel-Target-Type 三个自定义头，成功码 code==0
//   GET {base}/api/biz/subscription/list                    套餐订阅（code==200，data 为数组）

enum Fetcher {
    static let base = "https://open.bigmodel.cn"

    // 登录身份只取本次请求头。禁止跨来源跳转，写请求也不能由重定向自动重发。
    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(Fetcher.allowsRedirect(from: task.originalRequest, to: request) ? request : nil)
        }
    }

    static func allowsRedirect(from original: URLRequest?, to next: URLRequest) -> Bool {
        guard original?.httpMethod == "GET", next.httpMethod == "GET",
              let source = original?.url, let target = next.url,
              source.scheme == "https", target.scheme == "https", let host = source.host,
              target.host == host, (source.port ?? 443) == (target.port ?? 443),
              target.user == nil, target.password == nil else { return false }
        return true
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
    }()

    // 外部错误描述可能包含请求详情。只向 UI、诊断和命令行传递可控文案及数字错误码。
    static func networkFailure(_ error: Error?) -> String {
        guard let error else { return "bad response" }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return "网络请求失败" }
        switch ns.code {
        case NSURLErrorTimedOut: return "请求超时"
        case NSURLErrorNotConnectedToInternet: return "网络未连接"
        case NSURLErrorNetworkConnectionLost: return "网络连接中断"
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost: return "无法连接服务器"
        default: return "网络请求失败（\(ns.code)）"
        }
    }

    private static func serviceDate(_ value: Any?) -> Date? {
        // 接口为毫秒时间戳。秒值会被错读成 1970 年，超大值无法作为有效日历日期显示。
        guard let ms = GLMNumber.finite(value), (1_000_000_000_000..<253_402_300_800_000).contains(ms) else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    private static let validDateRegex = try? NSRegularExpression(pattern: #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}"#)

    static func authRequest(_ url: URL, apiKey: String, rawKey: Bool = false) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(rawKey ? apiKey : "Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("GlmUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return req
    }

    static func authRequest(_ urlStr: String, apiKey: String, rawKey: Bool = false) -> URLRequest? {
        guard let url = URL(string: urlStr) else { return nil }
        return authRequest(url, apiKey: apiKey, rawKey: rawKey)
    }

    /// 通用 GET（code==200 判成功），回调 data 字段原始 JSON（dict / array 均可）
    private static func fetchRaw(apiKey: String, path: String, from: Date? = nil, to: Date? = nil, rawKey: Bool = false,
                                 completion: @escaping (Any?, String?) -> Void) {
        let req: URLRequest?
        if let from = from, let to = to {
            var comp = URLComponents(string: base + path)
            comp?.queryItems = GLMServiceTimestamp.window(from: from, to: to)
            req = comp?.url.map { authRequest($0, apiKey: apiKey, rawKey: rawKey) }
        } else {
            req = authRequest(base + path, apiKey: apiKey, rawKey: rawKey)
        }
        guard let req = req else { completion(nil, "bad url"); return }
        session.dataTask(with: req) { data, resp, err in
            // 先看 HTTP 状态：非 200 且 body 非 JSON 时也能报出真实状态码，而不是笼统的 bad response
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                completion(nil, "HTTP \(http.statusCode)"); return
            }
            guard err == nil, let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil, networkFailure(err)); return
            }
            guard let code = GLMNumber.integer(obj["code"]), code == 200 else {
                let code = GLMNumber.integer(obj["code"]).map(String.init) ?? "missing or invalid"
                completion(nil, "code \(code)"); return
            }
            completion(obj["data"], nil)
        }.resume()
    }

    /// data 为 dict 的接口走这里（额度窗口 / token 统计 / MCP 工具）
    static func fetch(apiKey: String, path: String, from: Date? = nil, to: Date? = nil, rawKey: Bool = false,
                      completion: @escaping ([String: Any]?, String?) -> Void) {
        fetchRaw(apiKey: apiKey, path: path, from: from, to: to, rawKey: rawKey) { data, err in
            completion(data as? [String: Any], err)
        }
    }

    /// 额度窗口：5 小时 + 7 天（周）
    static func fetchQuota(apiKey: String, rawKey: Bool = false, completion: @escaping (UsageData) -> Void) {
        fetch(apiKey: apiKey, path: "/api/monitor/usage/quota/limit", rawKey: rawKey) { data, err in
            completion(parseQuota(data, error: err, now: Date()))
        }
    }

    /// Each quota window is validated independently; an invalid window never becomes a zero value.
    static func parseQuota(_ data: [String: Any]?, error: String?, now: Date) -> UsageData {
        var result = UsageData()
        if let error = error {
            result.fiveHourError = error
            result.weekError = error
            result.quotaError = error
            return result
        }
        guard let data = data else {
            result.fiveHourError = "no quota data"
            result.weekError = "no quota data"
            result.quotaError = "no quota data"
            return result
        }
        result.level = data["level"] as? String
        guard let limits = data["limits"] as? [Any] else {
            result.fiveHourError = "missing or invalid limits"
            result.weekError = "missing or invalid limits"
            result.quotaError = "missing or invalid limits"
            return result
        }

        var sawFive = false
        var sawWeek = false
        // 逐行校验：非对象行无法归属窗口，不能让它抹掉同批有效的 5H / 7D。
        // 未找到有效窗口时仍由下方独立报错，沿用旧值，不补零。
        for case let row as [String: Any] in limits {
            let type = row["type"] as? String ?? ""
            let unit = GLMNumber.integer(row["unit"])
            let number = GLMNumber.integer(row["number"])
            var isFive = false
            var isWeek = false
            if type == "TOKENS_LIMIT" { isFive = true }
            else if type == "TIME_LIMIT" { isWeek = true }
            else if type == "CREDIT_LIMIT" {
                if unit == 3 { isFive = true }
                else if unit == 6 { isWeek = true }
            }
            guard isFive || isWeek else { continue }
            if isFive { sawFive = true }
            if isWeek { sawWeek = true }

            let label = isFive ? "5 小时窗口" : "7 天额度"
            let window = isFive ? "5H" : "7D"
            let invalid = "invalid \(window) quota fields"
            // number 语义按 unit 不同：5 小时窗实测 number==5（小时数），必须校验；
            // 周窗（unit 6）实测返回 number==1（2026-11-04 实际接口脱敏样例，与官方文档「7 天」
            // 不一致），不能照搬 number==7 校验，否则会把真实周窗响应全部拒绝
            if type == "CREDIT_LIMIT" && (unit == nil || (isFive && number != 5)) {
                if isFive { result.fiveHourError = invalid } else { result.weekError = invalid }
                continue
            }
            // 超额时 currentValue 可大于 usage，仍保留窗口。
            let fields = ["usage", "currentValue", "remaining", "percentage"]
            let bad = fields.filter { GLMNumber.finite(row[$0]) == nil }
            guard bad.isEmpty, let limit = GLMNumber.finite(row["usage"]), limit > 0,
                  let used = GLMNumber.finite(row["currentValue"]), used >= 0,
                  let remaining = GLMNumber.finite(row["remaining"]), remaining >= 0, remaining <= limit,
                  GLMNumber.nonnegativeRoundedInteger(limit) != nil,
                  GLMNumber.nonnegativeRoundedInteger(used) != nil,
                  GLMNumber.nonnegativeRoundedInteger(remaining) != nil,
                  let percentage = GLMNumber.finite(row["percentage"]), (0...100).contains(percentage) else {
                var invalidFields = bad
                if let n = GLMNumber.finite(row["usage"]), n <= 0 || GLMNumber.nonnegativeRoundedInteger(n) == nil { invalidFields.append("usage") }
                if let n = GLMNumber.finite(row["currentValue"]), n < 0 || GLMNumber.nonnegativeRoundedInteger(n) == nil { invalidFields.append("currentValue") }
                if let n = GLMNumber.finite(row["remaining"]), n < 0 || n > (GLMNumber.finite(row["usage"]) ?? 0) || GLMNumber.nonnegativeRoundedInteger(n) == nil { invalidFields.append("remaining") }
                if let n = GLMNumber.finite(row["percentage"]), !(0...100).contains(n) { invalidFields.append("percentage") }
                let detail = invalidFields.joined(separator: ", ")
                if isFive { result.fiveHourError = "invalid \(window): \(detail)" } else { result.weekError = "invalid \(window): \(detail)" }
                continue
            }
            // 服务端的 currentValue / remaining 分别取整，percentage 也会截断或向上取整。
            // 按余额计算进度，允许 1 个百分点的取整差异；明显矛盾仍提示警告。
            var warnings: [String] = []
            let usedRatio = (limit - remaining) / limit
            if abs((min(used, limit) + remaining) - limit) > max(1.5, limit * 0.000001)
                || abs(percentage - usedRatio * 100) > 1.000001 {
                warnings.append("invalid \(window): inconsistent usage/currentValue/remaining/percentage")
            }
            let reset: Date?
            if let rawReset = row["nextResetTime"] {
                reset = serviceDate(rawReset)
                if reset == nil { warnings.append("invalid \(window): nextResetTime") }
            } else { reset = nil }
            let entry = LimitEntry(label: label, isFiveHour: isFive, limit: limit, used: used,
                                   remaining: remaining, usedRatio: usedRatio, reset: reset)
            let warning = warnings.isEmpty ? nil : warnings.joined(separator: "; ")
            if isFive, result.fiveHour == nil {
                result.fiveHour = entry
                result.fiveHourWarning = warning
            }
            if isWeek, result.week == nil {
                result.week = entry
                result.weekWarning = warning
            }
        }
        if result.fiveHour == nil && !sawFive { result.fiveHourError = "missing 5H quota" }
        if result.week == nil && !sawWeek { result.weekError = "missing 7D quota" }
        if result.fiveHour == nil && result.week == nil {
            result.quotaError = [result.fiveHourError, result.weekError].compactMap { $0 }.joined(separator: "; ")
        }
        return result
    }

    /// model-usage：一个时间窗的 token/调用统计；第二/三参数为每日桶与其解析失败标记
    /// （复用同一响应，不新增请求；Gate 已于 2026-11-06 真实验收确认，解析失败仍整体拒绝）
    static func fetchModelUsage(apiKey: String, from: Date, to: Date, rawKey: Bool,
                                parseDaily: Bool = true,
                                preloadedLocal: GLMStartPlanPreload? = nil,
                                completion: @escaping (ModelUsage?, [GLMDayBucket]?, Bool, String?) -> Void) {
        fetch(apiKey: apiKey, path: "/api/monitor/usage/model-usage", from: from, to: to, rawKey: rawKey) { data, err in
            guard let data = data, err == nil else { completion(nil, nil, false, err ?? "no data"); return }
            guard let usage = parseModelUsage(data) else {
                completion(nil, nil, false, "missing or invalid model usage fields"); return
            }
            let daily: (buckets: [GLMDayBucket]?, parseFailed: Bool) = parseDaily
                ? Self.dailyBuckets(from: data, windowStart: from, now: to)
                : (nil, false)
            guard let preload = preloadedLocal else {
                completion(usage, daily.buckets, daily.parseFailed, nil)
                return
            }
            preload.get { local in
                let merged = GLMStartPlanUsage.merge(usage, daily: daily.buckets, from: from, to: to, local: local)
                completion(merged.0, merged.1, daily.parseFailed, merged.2)
            }
        }
    }

    /// 同一响应 → 每日桶。三分语义：
    /// - buckets 非 nil：解析/聚合成功；
    /// - buckets nil + parseFailed=false：Gate 关闭时的正常空态「暂不可用」
    ///   （Gate 已于 2026-11-06 验收开启，此分支当前不可达，保留作 Gate 翻转时的语义文档）；
    /// - buckets nil + parseFailed=true：响应无字段/解析失败 → 上层按失败保留旧值并给简短「待更新」，
    ///   不得静默拿旧图冒充新数据，也不显示技术细节。
    static func dailyBuckets(from data: [String: Any], windowStart: Date, now: Date) -> (buckets: [GLMDayBucket]?, parseFailed: Bool) {
        guard GLMDailyUsage.productionGateConfirmed else { return (nil, false) }
        guard let timeline = GLMDailyUsage.parseTimeline(data),
              let buckets = GLMDailyUsage.frame(from: timeline, now: now, coverageStart: windowStart) else {
            return (nil, true)
        }
        return (buckets, false)
    }

    static func parseModelUsage(_ data: [String: Any]) -> ModelUsage? {
        guard let total = data["totalUsage"] as? [String: Any],
              let tokens = GLMNumber.integer(total["totalTokensUsage"]), tokens >= 0,
              let calls = GLMNumber.integer(total["totalModelCallCount"]), calls >= 0 else { return nil }
        var byModel: [(String, Double)] = []
        if let rawList = data["modelSummaryList"] {
            guard let list = rawList as? [[String: Any]] else { return nil }
            var seen = Set<String>()
            for model in list {
                guard let count = GLMNumber.integer(model["totalTokens"]), count >= 0 else { return nil }
                let name = model["modelName"] as? String ?? "?"
                // 重名模型行 = 协议异常：与 parseTimeline 同口径整体拒绝，避免明细重复展示/双计观感
                guard !seen.contains(name) else { return nil }
                seen.insert(name)
                byModel.append((name, Double(count)))
            }
        }
        return ModelUsage(totalTokens: Double(tokens), totalCalls: Double(calls), byModel: byModel)
    }

    /// tool-usage：MCP 工具次数（网络搜索 / 网页读取）
    static func fetchToolUsage(apiKey: String, from: Date, to: Date, rawKey: Bool = false,
                               completion: @escaping (ToolUsage?, String?) -> Void) {
        fetch(apiKey: apiKey, path: "/api/monitor/usage/tool-usage", from: from, to: to, rawKey: rawKey) { data, err in
            guard let data = data, err == nil else { completion(nil, err ?? "no data"); return }
            guard let usage = parseToolUsage(data) else {
                completion(nil, "missing or invalid tool usage fields"); return
            }
            completion(usage, nil)
        }
    }

    static func parseToolUsage(_ data: [String: Any]) -> ToolUsage? {
        guard let total = data["totalUsage"] as? [String: Any],
              let search = GLMNumber.integer(total["totalNetworkSearchCount"]), search >= 0,
              let webRead = GLMNumber.integer(total["totalWebReadMcpCount"]), webRead >= 0 else { return nil }
        return ToolUsage(networkSearch: Double(search), webRead: Double(webRead))
    }

    // 重置卡（额度重置卡）：ZCode 侧接口，成功码为 code==0（与 open.bigmodel.cn 系的 200 不同）
    static let resetBase = "https://zcode.z.ai"

    /// 重置卡接口统一请求构造（GET status / POST use 共用同一套双 token 认证头）
    private static func resetRequest(_ path: String, jwt: String, maas: String,
                                     method: String = "GET", body: [String: Any]? = nil) -> URLRequest? {
        guard let url = URL(string: resetBase + path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        // zcodejwttoken 明文可能已自带 "Bearer " 前缀，避免重复拼接
        let auth = jwt.lowercased().hasPrefix("bearer ") ? jwt : "Bearer \(jwt)"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue(maas, forHTTPHeaderField: "X-Bigmodel-Authorization")
        req.setValue("PERSONAL", forHTTPHeaderField: "Bigmodel-Target-Type")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("GlmUsage-Menubar/1.0", forHTTPHeaderField: "User-Agent")
        if let body {
            guard let encoded = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            req.httpBody = encoded
        }
        return req
    }

    /// 查询可用重置卡列表；jwt/maas 为 ZCode 登录态 token，过期/缺失由上层优雅降级
    static func fetchResetCards(jwt: String, maas: String,
                                completion: @escaping (ResetCardsResult) -> Void) {
        guard let req = resetRequest("/api/v1/coding-plan/reset/status", jwt: jwt, maas: maas) else {
            completion(ResetCardsResult(fiveHourError: "bad url", weekError: "bad url")); return
        }
        session.dataTask(with: req) { data, resp, err in
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                let error = "HTTP \(http.statusCode)"
                completion(ResetCardsResult(fiveHourError: error, weekError: error)); return
            }
            guard err == nil, let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let error = networkFailure(err)
                completion(ResetCardsResult(fiveHourError: error, weekError: error)); return
            }
            completion(parseResetStatus(obj, now: Date()))
        }.resume()
    }

    static func parseResetStatus(_ obj: [String: Any], now: Date) -> ResetCardsResult {
        let code = GLMNumber.integer(obj["code"])
        guard code == 0 else {
            let error = code.map { "code \($0)" } ?? "missing or invalid code"
            return ResetCardsResult(fiveHourError: error, weekError: error)
        }
        guard let data = obj["data"] as? [String: Any] else {
            return ResetCardsResult(fiveHourError: "no data", weekError: "no data")
        }
        return parseResetCards(data, now: now)
    }

    static func parseResetCards(_ data: [String: Any], now: Date) -> ResetCardsResult {
        func cards(_ key: String) -> ([Date]?, String?) {
            guard let raw = data[key] else { return (nil, "missing \(key)") }
            guard let list = raw as? [[String: Any]] else { return (nil, "invalid \(key)") }
            var dates: [Date] = []
            for card in list {
                guard let date = serviceDate(card["expire_at"]) else {
                    return (nil, "invalid \(key) expiration")
                }
                if date > now { dates.append(date) }
            }
            return (dates.sorted(), nil)
        }
        let five = cards("available_five_hour_resets")
        let week = cards("available_week_resets")
        return ResetCardsResult(fiveHour: five.0, week: week.0,
                                fiveHourError: five.1, weekError: week.1)
    }

    /// 使用一张重置卡（写操作；仅由用户在界面上确认后调用，绝不自动触发）
    /// idempotencyKey 由调用方生成并在结果未知时保留复用——服务器按 key 幂等，重试不会重复扣卡
    static func useResetCard(jwt: String, maas: String, resetType: ResetCardType,
                             idempotencyKey: String,
                             completion: @escaping (ResetUseOutcome) -> Void) {
        guard GLMPendingResetStore.isValidKey(idempotencyKey),
              let req = resetRequest("/api/v1/coding-plan/reset/use", jwt: jwt, maas: maas,
                                     method: "POST",
                                     body: ["idempotency_key": idempotencyKey,
                                            "reset_type": resetType.rawValue]) else {
            completion(ResetUseOutcome(used: false, error: "bad request", retryable: true)); return
        }
        session.dataTask(with: req) { data, resp, err in
            if let err = err {
                completion(ResetUseOutcome(used: false, error: networkFailure(err), retryable: true)); return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(ResetUseOutcome(used: false, error: "bad response", retryable: true)); return
            }
            completion(parseResetUseResponse(obj, httpStatus: (resp as? HTTPURLResponse)?.statusCode))
        }.resume()
    }

    /// 纯解析：成功 = code==0 且 data.used==true；正常 HTTP 响应中的明确业务拒绝不可重试，
    /// 非 200、网络错误或 code==0 但缺 used==true 均视为结果未知，必须复用幂等 key。
    static func parseResetUseResponse(_ obj: [String: Any], httpStatus: Int?) -> ResetUseOutcome {
        guard let http = httpStatus else {
            return ResetUseOutcome(used: false, error: "响应状态未知", retryable: true)
        }
        if http != 200 {
            return ResetUseOutcome(used: false, error: "HTTP \(http)", retryable: true)
        }
        guard let code = GLMNumber.integer(obj["code"]) else {
            return ResetUseOutcome(used: false, error: "服务器未返回有效状态码", retryable: true)
        }
        guard code == 0 else {
            let reason = obj["msg"] as? String == "no available reset" ? "暂无可用重置卡 · " : ""
            return ResetUseOutcome(used: false, error: "\(reason)code \(code)", retryable: false)
        }
        guard let d = obj["data"] as? [String: Any] else {
            return ResetUseOutcome(used: false, error: "no data", retryable: true)
        }
        // JSONSerialization 的数字 1 也可桥接为 Bool，只有 JSON true 才能确认扣卡。
        if let used = d["used"] as? NSNumber, CFGetTypeID(used) == CFBooleanGetTypeID(), used.boolValue {
            return ResetUseOutcome(used: true, error: nil, retryable: false)
        }
        // code==0 但服务端未确认 used==true：消费状态未知，必须保留幂等 key（协议异常 ≠ 明确拒绝）
        return ResetUseOutcome(used: false, error: "服务器未确认使用结果", retryable: true)
    }

    /// 套餐订阅：取 status=="VALID" 的第一条；到期时间解析失败时仅降级显示名称
    /// 注：现行沿用默认 Bearer 认证头（未透传 rawKey），待实网确认后再决定是否透传。
    static func fetchSubscription(apiKey: String,
                                  completion: @escaping (SubscriptionInfo?, String?) -> Void) {
        fetchRaw(apiKey: apiKey, path: "/api/biz/subscription/list") { data, err in
            if let err = err { completion(nil, err); return }
            let result = parseSubscription(data)
            completion(result.0, result.1)
        }
    }

    static func parseSubscription(_ data: Any?, now: Date = Date()) -> (SubscriptionInfo?, String?) {
        guard let list = data as? [[String: Any]] else { return (nil, "unexpected payload") }
        guard list.allSatisfy({ $0["status"] is String }) else { return (nil, "invalid subscription status") }
        let valid = list.filter { row in
            guard (row["status"] as? String)?.uppercased() == "VALID" else { return false }
            let dates = parseValidDates(row["valid"] as? String ?? "")
            // inCurrentPeriod 表明 valid 可能描述后续周期，不可用其起点排除当前订阅。
            if let current = row["inCurrentPeriod"] as? NSNumber, current.intValue == 0 { return false }
            if (row["inCurrentPeriod"] as? NSNumber)?.intValue != 1, dates.count >= 2, dates[0] > now { return false }
            if let expiry = parseSubscriptionExpiry(row), expiry <= now { return false }
            return true
        }
        guard !valid.isEmpty else { return (nil, nil) }
        let current = valid.filter { ($0["inCurrentPeriod"] as? NSNumber)?.intValue == 1 }
        let candidates = current.isEmpty ? valid : current
        let ranked = candidates.map { row -> ([String: Any], Date?) in
            let dates = parseValidDates(row["valid"] as? String ?? "")
            return (row, dates.first)
        }.sorted { ($0.1 ?? .distantPast) > ($1.1 ?? .distantPast) }
        if ranked.count > 1 && (ranked[0].1 == nil || ranked[0].1 == ranked[1].1) {
            return (nil, "ambiguous active subscriptions")
        }
        let sub = ranked[0].0
        guard let name = sub["productName"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, "invalid subscription name")
        }
        return (SubscriptionInfo(name: name, expireDate: parseSubscriptionExpiry(sub)), nil)
    }

    /// valid 形如 "2026-09-26 18:18:52-2027-09-26 10:00:00"，但部分套餐返回的是
    /// 后续周期区间，不能直接总取末端。nextRenewTime 才是当前周期边界：若它与
    /// valid 中某一天一致，取该天对应的完整时间（保留接口给出的时分秒）；否则
    /// 直接取 nextRenewTime。旧响应没有 nextRenewTime 时才回退到 valid 末端。
    private static func parseSubscriptionExpiry(_ sub: [String: Any]) -> Date? {
        let valid = sub["valid"] as? String ?? ""
        let dates = parseValidDates(valid)
        if let next = sub["nextRenewTime"] as? String, next.count >= 10 {
            let day = String(next.prefix(10))
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            if let nextDay = f.date(from: day) {
                if let match = dates.first(where: { Calendar.current.isDate($0, inSameDayAs: nextDay) }) {
                    return match
                }
                return nextDay
            }
        }
        return dates.last
    }

    private static func parseValidDates(_ valid: String) -> [Date] {
        guard let re = validDateRegex else {
            return []
        }
        let ns = valid as NSString
        return re.matches(in: valid, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            GLMServiceTimestamp.parse(ns.substring(with: m.range))
        }
    }
}
