import Cocoa

extension AppDelegate {
    /// 面板树内容快照：收敛 buildPanel 实际读取的全部输入（字段口径见 GLMPanelSnapshot 头注）。
    /// 只在主线程调用；时间文案转分钟粒度，流光单独保留官方重置边界，连续比例量化，保证快照相等 ⇔ 渲染相等。
    func currentPanelSnapshot() -> GLMPanelSnapshot {
        let now = Date()
        let recovery = GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError)
        let needsPlanConnection = GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: nil) != .none
        let resetLoginUnsupported = usage.resetCardsError == CredStore.newCredentialMessage
        var s = GLMPanelSnapshot()
        // 结构层
        s.connection = planConnectionGeneration
        s.design = panelDesign
        s.flowDetails = flowDetails
        s.flowPeakExpanded = flowPeakExpanded
        s.layout = panelLayout
        s.showingCardSettings = showingCardSettings
        s.updateProgressActive = UpdateProgressController.shared.isActive
        s.updateConfirmation = updateConfirmation.map { .init(tag: $0.tag, notes: $0.notes) }
        s.updateAvailable = preview
            ? CommandLine.arguments.contains { ["--preview-update-notes", "--preview-update-test", "--preview-update-available"].contains($0) }
            : UpdateChecker.shared.available
        s.recoveryAction = recovery
        s.structure = .init(tokenExpanded: tokenExpanded, modelExpandedWindows: expandedModelWindows,
                            dailyExpanded: dailyExpanded, historyExpanded: historyExpanded)
        s.material = currentPanelMaterial()
        // 头部 / 底部
        s.planTier = GLMPlanTier.resolve(subscription: usage.subscription,
            subscriptionFresh: !subscriptionStale && subscriptionLastOK != nil
                && (usage.subscription?.expireDate.map { $0 > now } ?? true),
            level: usage.level,
            levelFresh: !isStale(planLevelLastOK, hasData: usage.level != nil, after: quotaStaleAfter) && planLevelLastOK != nil)
        s.planPillTooltip = usage.subscription?.name ?? s.planTier.title
        let maskAccount = panelPresentedByHover && hoverAccountMaskEnabled
        s.accountEmail = maskAccount ? usage.accountEmail.map { _ in "当前账号" } : usage.accountEmail
        s.accountEmailIsZCode = maskAccount ? false : usage.accountEmailIsZCode
        s.updateMessage = updateMessage
        // 主额度（7 天窗口）成功时间：GLMFreshness 失败时保留旧值，绝不把时间跳到失败时刻；
        // 修复连接时卡片会隐藏重复错误，底栏仍需独立反映刷新失败。
        s.quotaLastOKText = weekLastOK.map { Fmt.lastOK($0) } ?? ""
        if let error = usage.weekError {
            s.quotaFailure = "刷新失败：\(GLMRefreshFailureSummary.sanitized(error)) · 最后成功 \(Fmt.lastOK(weekLastOK))"
        }
        s.refreshInFlight = manualRefreshInFlight
        s.refreshBusy = manualRefreshState.showsBusy
        s.staticBusyIndicator = s.isFlow && s.refreshBusy && GLMFlowMotion.reduced
        s.refreshReceipt = validatedRefreshReceipt(at: now)
        // 额度卡
        let flow = s.isFlow
        func quotaWindow(_ entry: LimitEntry?, _ error: String?, _ warning: String?, _ last: Date?, _ stale: Bool,
                         kind: GLMQuotaWindowKind) -> GLMPanelSnapshot.QuotaCard.Window {
            var window = GLMPanelSnapshot.QuotaCard.Window()
            window.kind = kind
            if let entry {
                if flow, let reset = entry.reset, reset.timeIntervalSince1970.isFinite,
                   entry.limit.isFinite, entry.limit > 0 {
                    window.cycle = .init(connection: planConnectionGeneration, kind: kind, reset: reset, limit: entry.limit,
                                         evidence: quotaWindowEvidence(kind, at: now))
                }
                let ratio = entry.usedRemainingRatio
                let levels = GLMPanelSnapshot.quantizedRatio(ratio)
                window.percentText = Fmt.pct(ratio)
                window.bandPercent = levels.band
                window.barFill = levels.fill
                let balance = "\(Fmt.credits(entry.remaining)) / \(Fmt.credits(entry.limit)) 积分"
                let fresh = !stale && error == nil && warning == nil && window.cycle?.evidence.awaitingReset != true
                window.pacePermille = GLMPanelSnapshot.QuotaCard.Window.pace(
                    for: entry, now: now, fresh: fresh, kind: kind)
                if let reset = GLMQuotaPresentation.resetPresentation(entry.reset, now: now, fresh: fresh) {
                    window.resetText = reset.text
                    window.resetOriginalText = reset.originalTime
                    window.resetPhase = reset.phase
                }
                window.muted = !fresh || window.resetPhase == .elapsed
                window.emphasized = !window.muted && s.refreshReceipt?.changedWindows.contains(kind) == true
                if window.resetPhase == .elapsed {
                    window.remainingLine = "上次剩余 \(window.percentText) · \(balance)"
                    window.resetText = "等待重置确认"
                    window.percentText = "—"
                    window.bandPercent = -1
                    window.barFill = nil
                } else {
                    // 流光的窗口标题已标明“上次剩余”。不重复占用积分行的宽度。
                    window.remainingLine = fresh || flow ? balance : "上次剩余 " + balance
                }
                window.comparison = GLMQuotaPresentation.comparison(
                    percentText: window.percentText, pacePermille: window.pacePermille,
                    kind: kind, resetPhase: window.resetPhase)
            }
            if needsPlanConnection && error == usage.quotaError {
                if let last { window.lastOKLine = "上次更新 \(Fmt.lastOK(last))" }
            } else if let e = error {
                window.errorLine = "刷新失败：\(GLMRefreshFailureSummary.sanitized(e)) · 最后成功 \(Fmt.lastOK(last))"
            }
            window.warningLine = warning.map { "部分数据异常：\($0)" }
            if error == nil && stale { window.staleLine = "数据已过期 · 最后成功 \(Fmt.lastOK(last))" }
            return window
        }
        s.quota.fiveHour = quotaWindow(usage.fiveHour, usage.fiveHourError, usage.fiveHourWarning,
                                       fiveHourLastOK, fiveHourStale, kind: .fiveHour)
        s.quota.week = quotaWindow(usage.week, usage.weekError, usage.weekWarning,
                                   weekLastOK, weekStale, kind: .sevenDay)
        let subscriptionError = needsPlanConnection && usage.subscriptionError == usage.quotaError ? nil : usage.subscriptionError
        if let sub = usage.subscription {
            s.quota.subscriptionLine = "套餐到期：\(sub.expireDate.map { Fmt.fullTime.string(from: $0) } ?? "暂无数据")"
        }
        if let error = subscriptionError {
            s.quota.subscriptionErrorLine = "套餐刷新失败：\(GLMRefreshFailureSummary.sanitized(error)) · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
        } else if subscriptionStale {
            s.quota.subscriptionStaleLine = "套餐数据已过期 · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
        }
        // 峰谷卡（--preview-peak 强制按下个高峰时刻渲染，与 buildPanel 同源）
        let peakNow = CommandLine.arguments.contains("--preview-peak") ? Peak.nextPeakStart(now) : now
        let peakInfo = Peak.display(at: peakNow)
        s.peak = .init(isPeak: peakInfo.isPeak, badge: peakInfo.badge, discount: peakInfo.discount,
                       nextLabel: peakInfo.nextLabel, nextTime: peakInfo.nextTime)
        // 两类卡独立刷新；保留上次读数，同时只让新鲜数据参与到期提醒。
        s.resetCards = GLMResetCardPresentation.make(
            fiveHour: .init(dates: usage.resetCards?.fiveHour, error: usage.fiveHourCardsError,
                            stale: fiveHourCardsStale, lastOK: fiveHourCardsLastOK,
                            awaitingInventory: inventory.awaiting.contains(.fiveHour)),
            week: .init(dates: usage.resetCards?.week, error: usage.weekCardsError,
                        stale: weekCardsStale, lastOK: weekCardsLastOK,
                        awaitingInventory: inventory.awaiting.contains(.week)),
            now: now, expanded: resetDetailsExpanded, loginUnsupported: resetLoginUnsupported,
            canUse: !preview && !resetUseInFlight)
        if s.resetCards.canExpand && !s.resetCards.useButtonEnabled {
            s.resetCards.useButtonDisabledReason = preview ? "预览模式下无法使用重置卡"
                : (resetUseInFlight ? "重置卡使用中" : "卡数待更新，请刷新后重试")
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
            if let stats, stats.startCalls > 0 {
                window.sourceDetail = "套餐 \(Fmt.tokens(stats.totalTokens - stats.startTokens)) · \(Fmt.count(stats.totalCalls - Double(stats.startCalls))) 次\n"
                    + "本机 Start Plan \(Fmt.tokens(stats.startTokens)) · \(stats.startCalls) 次"
            }
            let visible = stats.map { TokenModelList.visible($0.byModel) } ?? []
            let total = stats?.totalTokens ?? 0
            let showShares = flow && !stale && error == nil && total.isFinite && total > 0
                && visible.reduce(0) { $0 + $1.tokens } <= total
            window.models = visible.map { model in
                var row = GLMPanelSnapshot.UsageCard.Model(name: model.name, tokensText: Fmt.tokens(model.tokens))
                if showShares {
                    let perMille = (model.tokens / total * 1_000).rounded()
                    row.share = max(1, perMille) / 1_000
                }
                return row
            }
            if commonLocalFailure { return window }
            if needsPlanConnection && error == usage.quotaError {
                if let last { window.lastOKLine = "\(name)上次更新 \(Fmt.lastOK(last))" }
            } else if error == GLMStartPlanUsage.readFailureMessage {
                let lastSuccess = last.map { " · 最后成功 \(Fmt.lastOK($0))" } ?? ""
                window.errorLine = "\(name)待更新 · 本机用量读取失败" + lastSuccess
            } else if let e = error {
                window.errorLine = "\(name)刷新失败：\(GLMRefreshFailureSummary.sanitized(e)) · 最后成功 \(Fmt.lastOK(last))"
            } else if stale {
                window.staleLine = "\(name)数据已过期 · 最后成功 \(Fmt.lastOK(last))"
            }
            return window
        }
        s.usage.today = usageWindow("今日", usage.tokensToday, tokensTodayLastOK, tokensTodayStale, usage.tokensTodayError)
        s.usage.sevenDays = usageWindow("近 7 天", usage.tokens7d, tokens7dLastOK, tokens7dStale, usage.tokens7dError)
        s.usage.thirtyDays = usageWindow("近 30 天", usage.tokens30d, tokens30dLastOK, tokens30dStale, usage.tokens30dError)
        // 每日用量卡
        s.daily.visibleDays = flow ? flowDailyDays : 30
        s.daily.buckets = usage.dailyTokens
        s.daily.selectedIndex = dailySelectedIndex
        s.daily.baselineDay = dailyBaselineDay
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
        if s.isFlow, let tools = usage.tools30d, usage.toolsError == nil, !toolsStale,
           tools.networkSearch + tools.webRead > 0 {
            let total = tools.networkSearch + tools.webRead
            if mcpExpanded {
                s.mcp.rows = [("网络搜索", tools.networkSearch), ("网页读取", tools.webRead)].map { name, calls in
                    let share = calls / total
                    return .init(name: name, statA: "\(Fmt.count(calls)) 次", statB: Fmt.pct(share), ratio: share)
                }
            } else { s.mcp.searchShare = tools.networkSearch / total }
        }
        if mcpExpanded {
            s.mcp.contentLine = usage.tools30d.map {
                "网络搜索 \(Fmt.count($0.networkSearch)) 次 · 网页读取 \(Fmt.count($0.webRead)) 次"
            } ?? "暂无数据"
        } else if let tools = usage.tools30d {
            s.mcp.countText = "\(Fmt.count(tools.networkSearch + tools.webRead)) 次"
        }
        if needsPlanConnection && usage.toolsError == usage.quotaError {
            if toolsLastOK != nil { s.mcp.lastOKLine = "上次更新 \(Fmt.lastOK(toolsLastOK))" }
        } else if let e = usage.toolsError {
            s.mcp.errorLine = "MCP 刷新失败：\(GLMRefreshFailureSummary.sanitized(e)) · 最后成功 \(Fmt.lastOK(toolsLastOK))"
        } else if toolsStale {
            s.mcp.staleLine = "MCP 数据已过期 · 最后成功 \(Fmt.lastOK(toolsLastOK))"
        }
        // 模型速度 / 缓存命中卡
        func statsCard(_ id: GLMPanelCardID, period: GLMLocalModelStats.Period) -> GLMPanelSnapshot.StatsCard {
            let window: GLMPanelSnapshot.UsageCard.Window
            switch period {
            case .today: window = s.usage.today
            case .sevenDays: window = s.usage.sevenDays
            case .thirtyDays: window = s.usage.thirtyDays
            }
            let pending = window.isOutdated || s.usage.pendingLine != nil
            let snapshot = GLMLocalModelStats.Snapshot.aligned(names: window.models.map(\.name), samples: localModelStats[period])
            var card = GLMPanelSnapshot.StatsCard(period: period, errorLine: localModelStatsError ?? (pending ? "用量未更新" : nil))
            guard panelLayout.expandedDetails.contains(id) else {
                card.summary = card.foldedSummary(for: id, snapshot: snapshot)
                if s.isFlow, id == .cache, card.errorLine == nil {
                    card.hitRate = snapshot.overall?.cacheHitRate
                }
                return card
            }
            if id == .speed {
                card.rows = snapshot.rows.map {
                    let stat = GLMLocalModelStats.speedStat($0)
                    return .init(name: $0.name, statA: stat.speed, statB: stat.ttft)
                }
                if card.rows.isEmpty { card.contentLine = period.emptySpeedText }
            } else {
                let rows = snapshot.rows
                guard !rows.isEmpty else {
                    card.contentLine = period.emptyCacheText
                    return card
                }
                if let overall = snapshot.overall {
                    let stat = GLMLocalModelStats.cacheStat(overall)
                    card.rows.append(.init(name: overall.name, statA: stat.hit, statB: stat.input,
                                            ratio: s.isFlow && card.errorLine == nil ? overall.cacheHitRate : nil))
                }
                card.rows += rows.map {
                    let stat = GLMLocalModelStats.cacheStat($0)
                    return .init(name: $0.name, statA: stat.hit, statB: stat.input,
                                 ratio: s.isFlow && card.errorLine == nil ? $0.cacheHitRate : nil)
                }
            }
            return card
        }
        s.speed = statsCard(.speed, period: speedStatsPeriod)
        s.cache = statsCard(.cache, period: cacheStatsPeriod)

        // 多通道失败只在 footer 集中展示完整原因；卡片保留旧值和“未更新”状态，不重复刷屏。
        let failures = currentRefreshFailureItems()
        if flow, failures.count == 1, let item = failures.first {
            s.flowFailure = .init(category: item.category, error: GLMRefreshFailureSummary.sanitized(item.error),
                                  lastSuccess: item.lastSuccess)
        }
        if let summary = GLMRefreshFailureSummary(items: failures) {
            s.failureSummary = summary
            s.showingFailureDetails = showingFailureDetails && !showingCardSettings
            if usage.fiveHourError != nil {
                s.quota.fiveHour.errorLine = nil
                s.quota.fiveHour.lastOKLine = "未更新 · 最后成功 \(Fmt.lastOK(fiveHourLastOK))"
            }
            if usage.weekError != nil {
                s.quota.week.errorLine = nil
                s.quota.week.lastOKLine = "未更新 · 最后成功 \(Fmt.lastOK(weekLastOK))"
            }
            if usage.subscriptionError != nil {
                s.quota.subscriptionErrorLine = nil
                s.quota.subscriptionStaleLine = "套餐未更新 · 最后成功 \(Fmt.lastOK(subscriptionLastOK))"
            }
            s.resetCards.errorLines = []  // 仅移除重复原因，各卡种的 statusLines 仍在原位
            if commonLocalFailure { s.usage.pendingLine = nil }
            if usage.tokensTodayError != nil {
                s.usage.today.errorLine = nil
                s.usage.today.lastOKLine = "今日未更新 · 最后成功 \(Fmt.lastOK(tokensTodayLastOK))"
            }
            if usage.tokens7dError != nil {
                s.usage.sevenDays.errorLine = nil
                s.usage.sevenDays.lastOKLine = "近 7 天未更新 · 最后成功 \(Fmt.lastOK(tokens7dLastOK))"
            }
            if usage.tokens30dError != nil {
                s.usage.thirtyDays.errorLine = nil
                s.usage.thirtyDays.lastOKLine = "近 30 天未更新 · 最后成功 \(Fmt.lastOK(tokens30dLastOK))"
            }
            if usage.toolsError != nil {
                s.mcp.errorLine = nil
                s.mcp.lastOKLine = "MCP 未更新 · 最后成功 \(Fmt.lastOK(toolsLastOK))"
            }
            if localModelStatsError != nil {
                s.speed.errorLine = "本机统计未更新"
                s.cache.errorLine = "本机统计未更新"
            }
        }
        return s
    }

    /// 每个失败通道保留自己的原成功时间；聚合字段（tokensError/resetCardsError）不重复计入。
    /// 原始错误只进入经过敏感词拦截的 footer 展示摘要，不写日志或诊断状态。
    func currentRefreshFailureItems() -> [GLMRefreshFailureItem] {
        var items: [GLMRefreshFailureItem] = []
        func add(_ category: String, _ error: String?, _ last: Date?) {
            guard let error, !error.isEmpty else { return }
            items.append(.init(category: category, error: error, lastSuccess: Fmt.lastOK(last)))
        }
        add("5H 额度", usage.fiveHourError, fiveHourLastOK)
        add("7D 额度", usage.weekError, weekLastOK)
        if usage.fiveHourError == nil && usage.weekError == nil { add("额度", usage.quotaError, weekLastOK) }
        add("5 小时重置卡", usage.fiveHourCardsError, fiveHourCardsLastOK)
        add("周重置卡", usage.weekCardsError, weekCardsLastOK)
        add("今日 Token", usage.tokensTodayError, tokensTodayLastOK)
        add("近 7 天 Token", usage.tokens7dError, tokens7dLastOK)
        add("近 30 天 Token", usage.tokens30dError, tokens30dLastOK)
        if usage.dailyTokensError != usage.tokens30dError || dailyLastOK != tokens30dLastOK {
            add("每日用量", usage.dailyTokensError, dailyLastOK)
        }
        add("MCP", usage.toolsError, toolsLastOK)
        add("本机统计", localModelStatsError, localModelStatsLastOK)
        add("套餐", usage.subscriptionError, subscriptionLastOK)
        return items
    }
}
