import Cocoa

extension AppDelegate {
    func installPreviewData() {
        if CommandLine.arguments.contains("--preview-quota-history") {
            let stateName = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-quota-history-state=") }).map { String($0.dropFirst("--preview-quota-history-state=".count)) } ?? "long"
            var history = GLMQuotaCycleState()
            let count = stateName == "empty" ? 0 : stateName == "short" ? 1 : 13
            let base = Date(timeIntervalSince1970: 1_799_000_000)
            for i in 0..<count {
                let at = base.addingTimeInterval(Double(i) * 604800)
                let remaining = i == 0 ? 0.0 : i == 5 ? 1900.0 : Double(10000 - ((i * 733) % 10000))
                let observation = GLMQuotaObservation(requestStartedAt: at, observedAt: at.addingTimeInterval(1),
                    limitCredits: 10000, reportedUsedCredits: 10000 - remaining,
                    remainingCredits: remaining, resetAt: at.addingTimeInterval(604800), planLevel: "PRO")
                var record = GLMQuotaCycleRecord(observation, startKind: i == 0 ? .firstObserved : .observedTransition)
                if i == count - 1 { history.current = record }
                else {
                    record.end = [.natural, .redeemed, .unknownChange, .gap, .specificationChanged][i % 5]
                    history.closed.append(record)
                }
            }
            if stateName == "long", let current = history.current {
                let last = current.lastObservation
                let candidate = GLMQuotaObservation(requestStartedAt: last.observedAt.addingTimeInterval(10), observedAt: last.observedAt.addingTimeInterval(11), limitCredits: last.limitCredits, reportedUsedCredits: 1000, remainingCredits: 9000, resetAt: last.resetAt.addingTimeInterval(1000), planLevel: last.planLevel)
                history.pending = GLMQuotaCycleCandidate(baselineID: current.id, first: candidate, reason: .unknownChange)
            }
            historySnapshot = GLMQuotaCycleSnapshot(state: history, isVolatile: stateName == "volatile", isProtected: stateName == "protected", isUnsaved: stateName == "unsaved")
        }
        let now = Date()
        let newZCode = CommandLine.arguments.contains("--preview-new-zcode")
        let empty = CommandLine.arguments.contains("--preview-empty")
        usage.level = "Pro"
        planLevelLastOK = now
        usage.subscription = SubscriptionInfo(name: "GLM Coding Pro", expireDate: now.addingTimeInterval(31_536_000))
        usage.fiveHour = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 2000, used: 640, remaining: 1360, usedRatio: 0.32, reset: now.addingTimeInterval(7200))
        usage.week = LimitEntry(label: "7 天额度", isFiveHour: false, limit: 10000, used: 2700, remaining: 7300, usedRatio: 0.27, reset: now.addingTimeInterval(259200))
        let stats = ModelUsage(totalTokens: 1840000, totalCalls: 142, byModel: [("glm-4.7", 1200000), ("glm-4.5-air", 640000)])
        usage.tokensToday = stats; usage.tokens7d = stats; usage.tokens30d = stats
        usage.tools30d = ToolUsage(networkSearch: 36, webRead: 18)
        usage.resetCards = ResetCards(fiveHour: [now.addingTimeInterval(864000)], week: [now.addingTimeInterval(1728000)])
        fiveHourLastOK = now; weekLastOK = now; tokensTodayLastOK = now; tokens7dLastOK = now; tokens30dLastOK = now; toolsLastOK = now; fiveHourCardsLastOK = now; weekCardsLastOK = now
        dailyLastOK = now   // 预览每日桶视为新鲜，避免误显「待更新」
        subscriptionLastOK = now
        if showcase || CommandLine.arguments.contains("--preview-quota-pace") {
            // 同一张卡呈现比匀速多、少两种状态。
            usage.fiveHour = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 10000, used: 1800,
                                        remaining: 8200, usedRatio: 0.18, reset: now.addingTimeInterval(10800))
            usage.week = LimitEntry(label: "7 天额度", isFiveHour: false, limit: 50000, used: 34000,
                                    remaining: 16000, usedRatio: 0.68, reset: now.addingTimeInterval(302400))
        }
        if CommandLine.arguments.contains("--preview-quota-alignment") {
            // usedRatio 0 → 剩余 100% + 时间未知，即百分比列最宽展示值（曾因列宽 40pt 把 "100%" 折成两行）
            usage.fiveHour = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 2000, used: 0, remaining: 2000, usedRatio: 0, reset: nil)
            usage.subscription = SubscriptionInfo(name: "GLM Coding Pro", expireDate: Date(timeIntervalSince1970: 1_820_000_000))
            subscriptionLastOK = now
        }
        if let option = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-flow-value=") }),
           let percent = Double(option.dropFirst("--preview-flow-value=".count)), (0...100).contains(percent) {
            usage.fiveHour = LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 12000,
                used: 120 * (100 - percent), remaining: 120 * percent, usedRatio: 1 - percent / 100,
                reset: now.addingTimeInterval(12600))
            usage.week = LimitEntry(label: "7 天额度", isFiveHour: false, limit: 60000,
                used: 40800, remaining: 19200, usedRatio: 0.68, reset: now.addingTimeInterval(229824))
        }
        if empty {
            usage.tokensToday = nil
            usage.tokens7d = ModelUsage(totalTokens: 0, totalCalls: 0, byModel: [])
        }
        if newZCode {
            usage.subscription = nil; usage.level = nil; subscriptionLastOK = nil
            if empty {
                usage = UsageData()
                fiveHourLastOK = nil; weekLastOK = nil; fiveHourCardsLastOK = nil; weekCardsLastOK = nil
                tokensTodayLastOK = nil; tokens7dLastOK = nil; tokens30dLastOK = nil; toolsLastOK = nil
            }
            let error = CredStore.newCredentialMessage
            usage.quotaError = error; usage.fiveHourError = error; usage.weekError = error
            usage.fiveHourCardsError = error; usage.weekCardsError = error; usage.resetCardsError = error
            usage.tokensTodayError = error; usage.tokens7dError = error; usage.tokens30dError = error
            usage.dailyTokensError = error; usage.toolsError = error; usage.subscriptionError = error
        }
        if CommandLine.arguments.contains("--preview-errors") {
            usage.week = nil; usage.weekError = "模拟网络错误：无法获取额度"
            usage.tokensTodayError = "模拟服务端错误，保留上次结果"
            usage.toolsError = "模拟 MCP 认证失败"
            usage.fiveHourCardsError = "模拟登录过期"
        }
        if CommandLine.arguments.contains("--preview-long") {
            expandedModelWindows.insert(0)
            usage.tokensToday = ModelUsage(totalTokens: 9000000, totalCalls: 500, byModel: (1...30).map { ("glm-very-long-model-name-\($0)", Double($0 * 10000)) })
            // 头部长套餐名：验证 badge 截断不挤压标题（280/336 截图矩阵用）
            usage.subscription = SubscriptionInfo(
                name: "GLM Coding Plan Max 年度订阅超长套餐名称示例用于截断验证",
                expireDate: now.addingTimeInterval(31_536_000))
            subscriptionLastOK = now
        }
        // 更新进度行预览：updating 为下载中 62%；updating-install 为安装重启阶段（含重启预告）
        if CommandLine.arguments.contains("--preview-updating-install") {
            UpdateProgressController.shared.simulateForPreview(phase: .installing, fraction: 100)
        } else if CommandLine.arguments.contains("--preview-updating") {
            UpdateProgressController.shared.simulateForPreview(phase: .downloading, fraction: 62)
        }
        // 每日用量预览：合成 30 个自然日桶（今日部分累计进图，与生产 frame 规则一致）。
        // 预览仅展示目标体验；生产数据来自真实接口（Gate 已于 2026-11-06 验收）。
        let daily = previewDailyBuckets()
        usage.dailyTokens = (newZCode && empty) || CommandLine.arguments.contains("--preview-daily-unavailable")
            ? nil : daily
        // 头部邮箱预览（假数据；生产邮箱只来自现有凭据库且不可得即隐藏）
        if showcase || CommandLine.arguments.contains("--preview-email") {
            usage.accountEmailIsZCode = CommandLine.arguments.contains("--preview-email-zcode")
            usage.accountEmail = CommandLine.arguments.contains("--preview-email-long")
                ? "long-username.glm.account@example-mail.cn" : "preview@example.com"
        }
        // 模型速度/缓存命中预览：直接构造快照（绝不读真实库）；数值对齐计划文档 2026-11-15 实测基线，
        // 行文案由生产 speedStat/cacheStat 生成，供 GUI 回归断言精确匹配。
        func statsOverall(_ rows: [GLMLocalModelStats.ModelRow]) -> GLMLocalModelStats.ModelRow {
            let input = rows.reduce(0.0) { $0 + $1.inputTokens }
            let cacheRead = rows.reduce(0.0) { $0 + $1.cacheReadTokens }
            let hasActivity = rows.contains { $0.cacheHitRate != nil }
            return GLMLocalModelStats.ModelRow(name: "整体", requests: rows.reduce(0) { $0 + $1.requests },
                decodeSamples: 0, decodeTps: nil, avgTtftMs: nil, outputTokens: 0,
                inputTokens: input, cacheReadTokens: cacheRead,
                cacheHitRate: hasActivity && input > 0 ? cacheRead / input : nil)
        }
        let stats7dRows: [GLMLocalModelStats.ModelRow] = [
            .init(name: "glm-5.3-flashx", requests: 519, decodeSamples: 503, decodeTps: 153.2, avgTtftMs: 2300,
                  outputTokens: 9_000_000, inputTokens: 97_000_000, cacheReadTokens: 94_180_000,
                  cacheHitRate: 94_180_000.0 / 97_000_000.0),
            .init(name: "GLM-5.3-Flash", requests: 2354, decodeSamples: 1712, decodeTps: 58.1, avgTtftMs: 3900,
                  outputTokens: 8_000_000, inputTokens: 328_400_000, cacheReadTokens: 316_300_000,
                  cacheHitRate: 316_300_000.0 / 328_400_000.0),
            .init(name: "k3.1-pro", requests: 519, decodeSamples: 203, decodeTps: 39.7, avgTtftMs: 8700,
                  outputTokens: 4_000_000, inputTokens: 84_000_000, cacheReadTokens: 82_000_000,
                  cacheHitRate: 82_000_000.0 / 84_000_000.0),
            .init(name: "claude-sonnet-5-5", requests: 300, decodeSamples: 280, decodeTps: 130.6, avgTtftMs: 6400,
                  outputTokens: 3_000_000, inputTokens: 31_800_000, cacheReadTokens: 24_200_000,
                  cacheHitRate: 24_200_000.0 / 31_800_000.0),
            .init(name: "deepseek-flash", requests: 13, decodeSamples: 9, decodeTps: 45.0, avgTtftMs: 5200,
                  outputTokens: 300_000, inputTokens: 284_000, cacheReadTokens: 0, cacheHitRate: nil)
        ]
        let stats7d = GLMLocalModelStats.Snapshot(rows: stats7dRows, overall: statsOverall(stats7dRows))
        let statsTodayRows: [GLMLocalModelStats.ModelRow] = [
            .init(name: "GLM-5.3-Flash", requests: 40, decodeSamples: 31, decodeTps: 61.4, avgTtftMs: 3600,
                  outputTokens: 600_000, inputTokens: 5_200_000, cacheReadTokens: 5_000_000,
                  cacheHitRate: 5_000_000.0 / 5_200_000.0)
        ]
        localModelStats = [
            .today: .init(rows: statsTodayRows, overall: statsOverall(statsTodayRows)),
            .sevenDays: stats7d,
            .thirtyDays: stats7d
        ]
        localModelStatsLastOK = now
        if empty {
            localModelStatsLastOK = nil
            localModelStats = [:]
            localModelStatsError = nil
        }
        if CommandLine.arguments.contains("--preview-errors") {
            localModelStatsError = "模拟本机数据读取失败"
        }
        if showcase || (!empty && !newZCode && !CommandLine.arguments.contains("--preview-long")) {
            // 两种样式共用日图合计。隐藏每日图的夹具也不应把另三个窗口显示成零。
            func totals(days: Int, calls: Double) -> ModelUsage {
                let sum = daily.suffix(days).compactMap(\.tokens).reduce(0, +)
                if panelDesign == .classic, !showcase, days > 1 {
                    // 保留本机样本和仅在 API 出现的模型，按总量分配整数 Token。
                    let count = stats7dRows.count
                    let unit = floor(sum / Double(count * (count + 1) / 2 + 1))
                    var models = stats7dRows.enumerated().map { ($0.element.name, Double(count - $0.offset) * unit) }
                    models.append(("api-only", sum - models.reduce(0) { $0 + $1.1 }))
                    return ModelUsage(totalTokens: sum, totalCalls: calls, byModel: models)
                }
                let flash = (sum * 0.7).rounded()
                return ModelUsage(totalTokens: sum, totalCalls: calls,
                                  byModel: [("GLM-5.3-Flash", flash), ("glm-5.3-flashx", sum - flash)])
            }
            usage.tokensToday = totals(days: 1, calls: 142)
            usage.tokens7d = totals(days: 7, calls: 721)
            usage.tokens30d = totals(days: 30, calls: 3024)
        }
        if CommandLine.arguments.contains("--preview-flow-week-low") {
            usage.week = LimitEntry(label: "7 天额度", isFiveHour: false, limit: 60000, used: 57000, remaining: 3000,
                                    usedRatio: 0.95, reset: now.addingTimeInterval(259200))
        }
        if panelDesign == .flow, CommandLine.arguments.contains("--preview-quota-history-state=normal"),
           CommandLine.arguments.contains("--preview-quota-history"), let week = usage.week, let reset = week.reset {
            // 演示当前周期、上方周余量和重置日使用同一读数。此处只构造内存中的预览数据。
            var history = GLMQuotaCycleState()
            for (i, percent) in [93.0, 74, 62, 86, 54, 91, 79, 38, 73, 56, 96, 82].enumerated() {
                let end = reset.addingTimeInterval(-Double(12 - i) * 604800)
                let used = week.limit * percent / 100
                let observation = GLMQuotaObservation(requestStartedAt: end.addingTimeInterval(-60),
                    observedAt: end.addingTimeInterval(-59), limitCredits: week.limit,
                    reportedUsedCredits: used, remainingCredits: week.limit - used, resetAt: end, planLevel: "PRO")
                let start = end.addingTimeInterval(-604800)
                let initial = GLMQuotaObservation(requestStartedAt: start, observedAt: start.addingTimeInterval(1),
                    limitCredits: week.limit, reportedUsedCredits: 0, remainingCredits: week.limit, resetAt: end, planLevel: "PRO")
                var record = GLMQuotaCycleRecord(initial, startKind: .observedTransition)
                record.lastObservation = observation
                record.end = .natural
                history.closed.append(record)
            }
            history.current = GLMQuotaCycleRecord(.init(requestStartedAt: now, observedAt: now, limitCredits: week.limit,
                reportedUsedCredits: week.used, remainingCredits: week.remaining, resetAt: reset, planLevel: "PRO"),
                startKind: .firstObserved)
            historySnapshot = GLMQuotaCycleSnapshot(state: history, isVolatile: false, isProtected: false, isUnsaved: false)
        }
        if CommandLine.arguments.contains("--preview-flow-expanded") {
            expandedModelWindows = [0]
        }
        if CommandLine.arguments.contains("--preview-reset-expiring") { previewScene = .expiring }
        if CommandLine.arguments.contains("--preview-reset-none") { previewScene = .empty }
        if CommandLine.arguments.contains("--preview-reset-waiting") { previewScene = .waiting }
        if CommandLine.arguments.contains("--preview-failures") { previewScene = .failures }
        switch previewScene {
        case .ordinary: break
        case .expiring:
            usage.resetCards = ResetCards(fiveHour: [now.addingTimeInterval(84600), now.addingTimeInterval(604800)],
                                          week: [now.addingTimeInterval(1920), now.addingTimeInterval(216000)])
        case .empty:
            usage.resetCards = ResetCards(fiveHour: [], week: [])
        case .waiting:
            usage.week?.reset = now.addingTimeInterval(-10)
        case .failures:
            let earlier = now.addingTimeInterval(-300)
            weekLastOK = earlier
            fiveHourCardsLastOK = earlier
            tokensTodayLastOK = earlier
            usage.weekError = "模拟网络超时"
            usage.fiveHourCardsError = "模拟 ZCode 登录过期"
            usage.tokensTodayError = "模拟统计服务暂时不可用"
        }
        if CommandLine.arguments.contains("--preview-compare") {
            dailyBaselineDay = usage.dailyTokens?.dropFirst(22).first?.day
            dailySelectedIndex = 25
        }
        if CommandLine.arguments.contains("--preview-show-failures") { showingFailureDetails = true }
    }

    /// 合成每日桶（仅预览/离线测试）：确定性伪随机高度 + 固定零日/缺日位点，
    /// 窗口与生产一致（今日-29 ... 今日，含今日部分累计），
    /// 交互测试依赖位点稳定，改位点必须同步 --preview-daily-test 的断言
    private func previewDailyBuckets() -> [GLMDayBucket] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let reference = CommandLine.arguments.contains { $0.hasPrefix("--preview-flow-value=") }
        let amounts = [96,158,116,91,173,111,107,148,186,124,133,175,229,78,125,145,103,119,96,206,159,185,145,65,136,104,152,187,92,184]
        var buckets: [GLMDayBucket] = []
        for index in 0..<30 {
            guard let day = cal.date(byAdding: .day, value: index - 29, to: todayStart) else { continue }
            var tokens: Double? = 900_000 + Double((index * 137_917) % 1_400_000)
            if index == 10 || index == 24 { tokens = 0 }                       // 有记录的零日
            if index == 29 { tokens = 2_000_000 }                              // 今日（部分累计，较昨日当前项）
            if index == 28 { tokens = 1_000_000 }                              // 昨日（较昨日基准）
            if reference { tokens = Double(amounts[index]) * 10_000 }
            if CommandLine.arguments.contains("--preview-daily-gaps"), index == 3 || index == 4 || index == 17 {
                tokens = nil                                                   // 缺失日（缺口）
            }
            if CommandLine.arguments.contains("--preview-daily-insufficient"), index < 25 {
                tokens = nil                                                   // 仅近 5 日有记录 → 较前 7 天数据不足
            }
            if CommandLine.arguments.contains("--preview-daily-basezero") {
                if index == 28 { tokens = 0 }                                  // 基期 0 → 「新增 N」
            }
            buckets.append(GLMDayBucket(day: day, tokens: tokens))
        }
        return buckets
    }
}
