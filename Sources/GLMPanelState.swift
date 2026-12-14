import Cocoa

extension AppDelegate {
    /// 面板树内容快照：收敛 buildPanel 实际读取的全部输入（字段口径见 GLMPanelSnapshot 头注）。
    /// 只在主线程调用；原始 Date 一律转分钟粒度展示文案，连续比例量化，保证快照相等 ⇔ 渲染相等。
    func currentPanelSnapshot() -> GLMPanelSnapshot {
        let now = Date()
        let recovery = GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError)
        let needsPlanConnection = GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: nil) != .none
        let resetLoginUnsupported = usage.resetCardsError == CredStore.newCredentialMessage
        var s = GLMPanelSnapshot()
        // 结构层
        s.layout = panelLayout
        s.showingCardSettings = showingCardSettings
        s.updateProgressActive = UpdateProgressController.shared.isActive
        s.updateConfirmation = updateConfirmation.map { .init(tag: $0.tag, notes: $0.notes) }
        s.updateButtonVisible = (UpdateChecker.shared.available && !preview)
            || (preview && CommandLine.arguments.contains("--preview-update-notes"))
        s.recoveryAction = recovery
        s.structure = .init(tokenExpanded: tokenExpanded, modelExpandedWindows: expandedModelWindows,
                            dailyExpanded: dailyExpanded, historyExpanded: historyExpanded)
        // 头部 / 底部
        s.planTier = GLMPlanTier.resolve(subscription: usage.subscription,
            subscriptionFresh: !subscriptionStale && subscriptionLastOK != nil
                && (usage.subscription?.expireDate.map { $0 > now } ?? true),
            level: usage.level,
            levelFresh: !isStale(planLevelLastOK, hasData: usage.level != nil, after: quotaStaleAfter) && planLevelLastOK != nil)
        s.planPillTooltip = usage.subscription?.name ?? s.planTier.title
        s.accountEmail = usage.accountEmail
        s.accountEmailIsZCode = usage.accountEmailIsZCode
        s.updateMessage = updateMessage
        // 主额度（7 天窗口）成功时间：GLMFreshness 失败时保留旧值，绝不把时间跳到失败时刻；
        // 修复连接时卡片会隐藏重复错误，底栏仍需独立反映刷新失败。
        s.quotaLastOKText = Fmt.time(weekLastOK)
        if let error = usage.weekError {
            s.quotaFailure = "刷新失败：\(error) · 最后成功 \(Fmt.lastOK(weekLastOK))"
        }
        s.refreshInFlight = manualRefreshInFlight
        // 额度卡
        func quotaWindow(_ entry: LimitEntry?, _ error: String?, _ warning: String?, _ last: Date?, _ stale: Bool) -> GLMPanelSnapshot.QuotaCard.Window {
            var window = GLMPanelSnapshot.QuotaCard.Window()
            if let entry {
                let ratio = entry.usedRemainingRatio
                let levels = GLMPanelSnapshot.quantizedRatio(ratio)
                window.percentText = Fmt.pct(ratio)
                window.bandPercent = levels.band
                window.barFill = levels.fill
                window.remainingLine = "剩余 \(Fmt.credits(entry.remaining)) / \(Fmt.credits(entry.limit)) credits"
                window.pacePermille = GLMPanelSnapshot.QuotaCard.Window.pace(
                    for: entry, now: now, fresh: !stale && error == nil && warning == nil)
                if let reset = entry.reset {
                    window.resetText = reset > now ? Fmt.weekDayTime(reset) + " 重置" : "等待重置确认"
                }
            }
            if needsPlanConnection && error == usage.quotaError {
                if let last { window.lastOKLine = "上次更新 \(Fmt.lastOK(last))" }
            } else if let e = error {
                window.errorLine = "刷新失败：\(e) · 最后成功 \(Fmt.lastOK(last))"
            }
            window.warningLine = warning.map { "部分数据异常：\($0)" }
            if error == nil && stale { window.staleLine = "数据已过期 · 最后成功 \(Fmt.lastOK(last))" }
            return window
        }
        s.quota.fiveHour = quotaWindow(usage.fiveHour, usage.fiveHourError, usage.fiveHourWarning, fiveHourLastOK, fiveHourStale)
        s.quota.week = quotaWindow(usage.week, usage.weekError, usage.weekWarning, weekLastOK, weekStale)
        let subscriptionError = needsPlanConnection && usage.subscriptionError == usage.quotaError ? nil : usage.subscriptionError
        if let sub = usage.subscription {
            s.quota.subscriptionLine = "套餐到期：\(sub.expireDate.map { Fmt.fullTime.string(from: $0) } ?? "暂无数据")"
        }
        if let error = subscriptionError {
            s.quota.subscriptionErrorLine = "套餐刷新失败：\(error) · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
        } else if subscriptionStale {
            s.quota.subscriptionStaleLine = "套餐数据已过期 · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
        }
        // 峰谷卡（--preview-peak 强制按下个高峰时刻渲染，与 buildPanel 同源）
        let peakNow = CommandLine.arguments.contains("--preview-peak") ? Peak.nextPeakStart(now) : now
        let peakInfo = Peak.display(at: peakNow)
        s.peak = .init(isPeak: peakInfo.isPeak, badge: peakInfo.badge, discount: peakInfo.discount,
                       nextLabel: peakInfo.nextLabel, nextTime: peakInfo.nextTime)
        // 重置卡卡
        s.resetCards.loginUnsupported = resetLoginUnsupported
        if preview { s.resetCards.useBlockedReason = "预览模式下无法使用重置卡" }
        else if resetUseInFlight { s.resetCards.useBlockedReason = "重置卡使用中" }
        else if ![usage.resetCards?.fiveHour, usage.resetCards?.week].contains(where: {
            $0?.contains(where: { $0 > now }) == true
        }) {
            s.resetCards.useBlockedReason = usage.resetCards?.availableCount(now: now) == 0
                ? "暂无可用重置卡" : "暂未取得可用重置卡"
        }
        for type in ResetCardType.allCases {
            guard let entry = pendingResetKeys[type.rawValue] else { continue }
            let decision = resetUseIdentity.flatMap { identity -> GLMPendingResetStore.Decision? in
                guard identity.session == resetCardSession, usage.resetCardsError == nil else { return nil }
                return GLMPendingResetStore.decision(entry, owner: identity.owner, volatileSessionMatches:
                    GLMResetIdentity.matchesVolatile(key: entry.key, session: identity.session), now: now)
            }
            s.resetCards.requestLines.append(GLMPanelSnapshot.ResetCardsCard.pendingLine(for: type,
                sending: resetTypeInFlight == type, cleanupFailed: resetCleanupFailures.contains(type), decision: decision))
        }
        if !resetLoginUnsupported {
            if let count = usage.resetCards?.availableCount(now: now), count > 0 { s.resetCards.countText = "×\(count)" }
            if let c = usage.resetCards {
                for (name, dates) in [("5 小时卡", c.fiveHour), ("周卡", c.week)] {
                    if let dates = dates {
                        let available = GLMFreshness.availableCards(dates, now: now)
                        if available.isEmpty { s.resetCards.rows.append(.init(name: name, detail: "暂无可用", warning: false)) }
                        for d in available {
                            s.resetCards.rows.append(.init(name: name, detail: "\(Fmt.expires(d)) 过期",
                                                           warning: d.timeIntervalSinceNow <= 72 * 3600))
                        }
                    }
                }
            } else {
                s.resetCards.emptyText = "暂无数据"
            }
            for (name, error, stale, last) in [("5 小时卡", usage.fiveHourCardsError, fiveHourCardsStale, fiveHourCardsLastOK),
                                               ("周卡", usage.weekCardsError, weekCardsStale, weekCardsLastOK)] {
                let message = error.map {
                    "\(name)获取失败：\($0)（ZCode 登录态可能过期，打开 ZCode 后重试） · 最后成功 \(Fmt.lastOK(last))"
                } ?? (stale ? "\(name)数据已过期 · 最后成功 \(Fmt.lastOK(last))" : nil)
                if let message { s.resetCards.errorLines.append(message) }
            }
        } else {
            s.resetCards.emptyText = "请在 ZCode 的「使用统计 → 编程套餐」查看和使用"
        }
        // 用量情况卡（三窗数值 + 明细 + 异常/过期行）
        let commonLocalFailure = [usage.tokensTodayError, usage.tokens7dError, usage.tokens30dError]
            .allSatisfy { $0 == GLMStartPlanUsage.readFailureMessage }
            && tokensTodayLastOK == tokens7dLastOK && tokens7dLastOK == tokens30dLastOK
        if commonLocalFailure {
            let last = tokensTodayLastOK.map { " · 最后成功 \(Fmt.lastOK($0))" } ?? ""
            s.usage.pendingLine = "待更新 · " + GLMStartPlanUsage.readFailureMessage + last
        }
        func usageWindow(_ name: String, _ stats: ModelUsage?, _ last: Date?, _ stale: Bool, _ error: String?) -> GLMPanelSnapshot.UsageCard.Window {
            var window = GLMPanelSnapshot.UsageCard.Window()
            window.totalTokensText = stats.map { Fmt.tokens($0.totalTokens) } ?? "--"
            window.totalCallsText = stats.map { Fmt.count($0.totalCalls) } ?? "--"
            window.models = (stats.map { TokenModelList.visible($0.byModel) } ?? [])
                .map { .init(name: $0.name, tokensText: Fmt.tokens($0.tokens)) }
            if commonLocalFailure { return window }
            if needsPlanConnection && error == usage.quotaError {
                if let last { window.lastOKLine = "\(name)上次更新 \(Fmt.lastOK(last))" }
            } else if error == GLMStartPlanUsage.readFailureMessage {
                let lastSuccess = last.map { " · 最后成功 \(Fmt.lastOK($0))" } ?? ""
                window.errorLine = "\(name)待更新 · 本机用量读取失败" + lastSuccess
            } else if let e = error {
                window.errorLine = "\(name)刷新失败：\(e) · 最后成功 \(Fmt.lastOK(last))"
            } else if stale {
                window.staleLine = "\(name)数据已过期 · 最后成功 \(Fmt.lastOK(last))"
            }
            return window
        }
        s.usage.today = usageWindow("今日", usage.tokensToday, tokensTodayLastOK, tokensTodayStale, usage.tokensTodayError)
        s.usage.sevenDays = usageWindow("近 7 天", usage.tokens7d, tokens7dLastOK, tokens7dStale, usage.tokens7dError)
        s.usage.thirtyDays = usageWindow("近 30 天", usage.tokens30d, tokens30dLastOK, tokens30dStale, usage.tokens30dError)
        // 每日用量卡
        s.daily.buckets = usage.dailyTokens
        s.daily.selectedIndex = dailySelectedIndex
        s.daily.pendingNote = usage.dailyTokensError != nil || (usage.dailyTokens != nil && dailyStale)
        // 额度周期回顾卡（备注口径与 buildPanel 逐字一致）
        let historyState = historySnapshot?.state ?? GLMQuotaCycleState()
        s.history.records = historyState.closed + (historyState.current.map { [$0] } ?? [])
        s.history.browser = historyBrowser
        s.history.pending = historyState.pending != nil
        var historyNotes: [String] = []
        if historySnapshot?.isLoading == true { historyNotes.append("加载历史中") }
        if historySnapshot?.isProtected == true { historyNotes.append("历史文件受保护") }
        else if historySnapshot?.isUnsaved == true { historyNotes.append("历史未保存") }
        if historySnapshot?.isVolatile == true { historyNotes.append("仅保留本次运行") }
        if !preview && historyState.current != nil && weekStale { historyNotes.append("额度待更新，余额为最后观测") }
        if historyState.operations.values.contains(where: { $0.isWeek && $0.result == .confirmedUsed && !$0.attributionProven }) {
            historyNotes.append("本机用卡归属未确认")
        }
        if historyState.current.map({ $0.expectedResetAt < now && historyState.pending == nil }) == true {
            historyNotes.append("等待窗口更新")
        }
        s.history.status = historyNotes.isEmpty ? nil : historyNotes.joined(separator: " · ")
        // MCP 工具卡
        if mcpExpanded {
            s.mcp.contentLine = usage.tools30d.map {
                "网络搜索 \(Fmt.count($0.networkSearch)) 次 · 网页读取 \(Fmt.count($0.webRead)) 次"
            } ?? "暂无数据"
        }
        if needsPlanConnection && usage.toolsError == usage.quotaError {
            if toolsLastOK != nil { s.mcp.lastOKLine = "上次更新 \(Fmt.lastOK(toolsLastOK))" }
        } else if let e = usage.toolsError {
            s.mcp.errorLine = "MCP 刷新失败：\(e) · 最后成功 \(Fmt.lastOK(toolsLastOK))"
        } else if toolsStale {
            s.mcp.staleLine = "MCP 数据已过期 · 最后成功 \(Fmt.lastOK(toolsLastOK))"
        }
        // 模型速度 / 缓存命中卡
        func statsCard(_ id: GLMPanelCardID, period: GLMLocalModelStats.Period) -> GLMPanelSnapshot.StatsCard {
            var card = GLMPanelSnapshot.StatsCard(period: period, errorLine: localModelStatsError)
            // 折叠时仍显示读取错误。尚未取得快照与成功读到空窗口的提示不同。
            guard card.errorLine == nil, panelLayout.expandedDetails.contains(id) else { return card }
            guard let snapshot = localModelStats[period] else {
                card.contentLine = "暂无数据"
                return card
            }
            if id == .speed {
                card.rows = snapshot.speedRows().map {
                    let stat = GLMLocalModelStats.speedStat($0)
                    return .init(name: $0.name, statA: stat.speed, statB: stat.ttft)
                }
                if card.rows.isEmpty { card.contentLine = period.emptySpeedText }
            } else {
                let rows = snapshot.cacheRows()
                guard !rows.isEmpty else {
                    card.contentLine = period.emptyCacheText
                    return card
                }
                if let overall = snapshot.overall {
                    let stat = GLMLocalModelStats.cacheStat(overall)
                    card.rows.append(.init(name: "整体", statA: stat.hit, statB: stat.input))
                }
                card.rows += rows.map {
                    let stat = GLMLocalModelStats.cacheStat($0)
                    return .init(name: $0.name, statA: stat.hit, statB: stat.input)
                }
            }
            return card
        }
        s.speed = statsCard(.speed, period: speedStatsPeriod)
        s.cache = statsCard(.cache, period: cacheStatsPeriod)
        return s
    }
}
