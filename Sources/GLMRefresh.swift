import Cocoa

private enum SlowSection {
    case models, tools, cards, subscription, email, all

    func includes(_ section: SlowSection) -> Bool {
        self == .all || self == section
    }
}

extension AppDelegate {
    /// 卡数据属于 ZCode 登录态，而非套餐 API Key；切换时不得沿用另一账号的卡数。
    func bindResetCardSession(_ session: String) {
        guard resetCardSession != session else { return }
        resetCardSession = session
        inventory.clearSession()
        resetDetailsExpanded = nil
        usage.resetCards = nil
        usage.fiveHourCardsError = nil; usage.weekCardsError = nil; usage.resetCardsError = nil
        fiveHourCardsLastOK = nil; weekCardsLastOK = nil
        updateUI()
    }

    // 每次提交都重新核对当前凭据。切换后又切回同一账号时，由代次排除旧回调。
    private func isCurrentConnection(_ original: CredStore.TypedPlanCredential,
                                     savedConnection: Bool, generation: UInt64) -> Bool {
        let current = CredStore.loadPlanCredentialTyped()
        bindPlanCredential(current)
        return GLMRefreshGuard.isCurrent(startGeneration: generation, currentGeneration: planConnectionGeneration,
            credentialMatches: current.key == original.key && current.context == original.context
                && savedConnection == CredStore.isSavedKeyActive)
    }

    /// 用卡、账号或本机合计范围变化后，之前已经发出的请求无法代替本次对账。
    /// 结束旧回执的等待，两个 gate 会各自合并一次后续请求，绝不重发用卡操作。
    func refreshAfterChange() {
        guard !preview else { return }
        if keychainInteractionInFlight {
            refreshAfterKeychain = true
            return
        }
        invalidateManualRefreshSession()
        refresh(tokens: true, manual: true)
    }

    func refresh(tokens: Bool, manual: Bool = false) {
        guard !preview, !keychainInteractionInFlight else { return }
        // 手动重入不再向 gate 重复排队；自动在飞时的第一次手动请求仍由 gate 合并为一次后续全量刷新。
        if manual, beginManualRefresh() == nil { return }
        // 本轮静默重读恢复后，补齐上次受阻的慢项。即使旧刷新还没结束也排队补一次。
        let recovered = CredStore.retrySavedPlanIfDue(manual: manual)
        let requireFresh = manual || recovered || GLMRefreshSchedule.windowChanged(since: lastSlowWindowDay)
        if requireFresh { refreshAfterKeychain = false }
        GLMRefreshDispatch.start(slowDue: tokens || requireFresh, quota: { refreshQuota(manual: requireFresh) }, slow: {
            guard refreshGate.begin(manual: requireFresh) else { return }
            performSlowRefresh()
        })
    }

    @discardableResult
    func beginManualRefresh() -> UInt64? {
        guard !manualRefreshState.isActive else { return nil }
        invalidateManualRefreshReceipt()
        let token = manualRefreshState.begin()
        manualRefreshBaseline = captureManualRefreshBaseline()
        manualRefreshBaseline?.retryingFailure = !currentRefreshFailureItems().isEmpty
        updateUI()   // 立即禁点；showsBusy 仍为 false

        let busy = DispatchWorkItem { [weak self] in
            guard let self, self.manualRefreshState.revealBusy(token: token) else { return }
            self.updateUI()
        }
        manualRefreshBusyWork = busy
        DispatchQueue.main.asyncAfter(deadline: .now() + GLMManualRefreshState.busyDelay, execute: busy)

        let reset = DispatchWorkItem { [weak self] in self?.expireManualRefresh(token: token) }
        manualRefreshReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + GLMManualRefreshState.timeout, execute: reset)
        return token
    }

    private func invalidateManualRefreshReceipt() {
        manualRefreshReceiptDismissal?.cancel()
        manualRefreshReceiptDismissal = nil
        manualRefreshReceipt = nil
    }

    func invalidateManualRefreshSession() {
        manualRefreshBusyWork?.cancel(); manualRefreshBusyWork = nil
        manualRefreshReset?.cancel(); manualRefreshReset = nil
        manualRefreshBaseline = nil
        invalidateManualRefreshReceipt()
        manualRefreshState.invalidate()
    }

    func expireManualRefresh(token: UInt64) {
        guard manualRefreshState.timeout(token: token) else { return }
        manualRefreshBusyWork?.cancel(); manualRefreshBusyWork = nil
        manualRefreshReset = nil
        manualRefreshBaseline = nil
        invalidateManualRefreshReceipt()
        updateUI()   // 只解除忙碌/防重入，不生成“成功”或“无变化”回执
    }

    /// 自动刷新、修正时间和历史回调都可能早于两秒的消失任务。失效后不允许旧回执复现。
    func validatedRefreshReceipt(at now: Date) -> GLMRefreshReceipt? {
        guard let receipt = manualRefreshReceipt else { return nil }
        guard currentRefreshFailureItems().isEmpty, receipt.settlement == captureManualRefreshBaseline(at: now) else {
            invalidateManualRefreshReceipt()
            return nil
        }
        return receipt
    }

    private func captureManualRefreshBaseline(at now: Date = Date()) -> GLMRefreshQuotaBaseline {
        func window(_ entry: LimitEntry?, _ error: String?, _ warning: String?, _ last: Date?,
                    _ kind: GLMQuotaWindowKind) -> GLMRefreshQuotaWindow? {
            guard let entry, error == nil, warning == nil, let last,
                  now.timeIntervalSince(last) <= quotaStaleAfter,
                  entry.usedRatio.isFinite, (0...1).contains(entry.usedRatio),
                  entry.limit.isFinite, entry.limit > 0, entry.used.isFinite, entry.used >= 0,
                  (0...entry.limit).contains(entry.remaining),
                  entry.isFiveHour == (kind == .fiveHour),
                  let reset = entry.reset else { return nil }
            let remaining = reset.timeIntervalSince(now)
            guard remaining > 0, remaining <= kind.duration else { return nil }
            let ratio = entry.usedRemainingRatio
            guard ratio.isFinite, (0...1).contains(ratio) else { return nil }
            // 与菜单栏、额度卡共用显示精度，不能把仍有余额的 <1% 四舍五入成 0% / 1%。
            return .init(percentText: Fmt.pct(ratio), resetAt: reset, limit: entry.limit,
                         evidence: quotaWindowEvidence(kind, at: now), remaining: entry.remaining, ratio: ratio)
        }
        return .init(connection: planConnectionGeneration,
            fiveHour: window(usage.fiveHour, usage.fiveHourError, usage.fiveHourWarning, fiveHourLastOK, .fiveHour),
            week: window(usage.week, usage.weekError, usage.weekWarning, weekLastOK, .sevenDay))
    }

    /// gate 完全释放（包括可能排队的手动后续请求）才结算对应通道。旧 token 不得结束新会话。
    func completeManualChannel(_ channel: GLMManualRefreshChannel, token explicitToken: UInt64? = nil) {
        guard let token = explicitToken ?? manualRefreshState.activeToken,
              manualRefreshState.activeToken == token else { return }
        guard manualRefreshState.complete(channel, token: token) else { return }
        manualRefreshBusyWork?.cancel(); manualRefreshBusyWork = nil
        manualRefreshReset?.cancel(); manualRefreshReset = nil
        let before = manualRefreshBaseline
        manualRefreshBaseline = nil
        let after = captureManualRefreshBaseline()
        if let before, let receipt = GLMRefreshReceipt.comparing(
            before: before, after: after, hasFailures: !currentRefreshFailureItems().isEmpty) {
            manualRefreshReceipt = receipt
            let dismissal = DispatchWorkItem { [weak self] in
                guard let self, self.manualRefreshState.latestToken == token, self.manualRefreshReceipt == receipt else { return }
                self.invalidateManualRefreshReceipt()
                self.updateUI()
            }
            manualRefreshReceiptDismissal = dismissal
            DispatchQueue.main.asyncAfter(deadline: .now() + GLMManualRefreshState.receiptDuration, execute: dismissal)
        }
        updateUI()
    }

    private func refreshQuota(manual: Bool) {
        let ready = quotaGate.begin(manual: manual)
        if ready { performQuotaRefresh(fullRefreshFollows: manual) }
    }

    /// 用卡成功 3 秒后的只读对账不能被较早发出的额度请求吞掉。只排一次，不重复用卡。
    func refreshQuotaAfterReset() {
        guard !preview else { return }
        if keychainInteractionInFlight { refreshAfterKeychain = true; return }
        if quotaGate.begin(manual: true) { performQuotaRefresh() }
    }

    private func performQuotaRefresh(fullRefreshFollows: Bool = false) {
        lastAttemptAt = Date()
        let credential = CredStore.loadPlanCredentialTyped()
        bindPlanCredential(credential)
        guard let key = credential.key else {
            var failed = UsageData()
            failed.fiveHourError = credential.error; failed.weekError = failed.fiveHourError
            failed.quotaError = failed.fiveHourError
            finishQuota(failed)
            return
        }
        let savedConnection = CredStore.isSavedKeyActive
        let connectionGeneration = planConnectionGeneration
        // 换套餐会先清空 usageScope。nil（尚未绑定）和 .unavailable（本轮只取服务端）必须区分。
        let current = GLMUsageScope.current(credential)
        let scopeChanged = usageScope != current
        if scopeChanged {
            bindUsageScope(current)
            updateUI()
        }
        let startedAt = Date()
        let historyToken = historyCoordinator?.capture(requestStartedAt: startedAt)
        Fetcher.fetchQuota(apiKey: key, rawKey: savedConnection) { [weak self] data in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard self.isCurrentConnection(credential, savedConnection: savedConnection,
                                               generation: connectionGeneration) else {
                    self.updateUI()
                    if self.quotaGate.finish() { self.performQuotaRefresh() }
                    else { self.refreshQuota(manual: false) }   // 自动旧连接重试不得伪造手动刷新会话
                    return
                }
                if let historyToken, let observation = GLMHistoryAdapter.observation(data, requestStartedAt: startedAt, observedAt: Date()) {
                    self.historyCoordinator?.observe(observation, token: historyToken)
                }
                self.finishQuota(data, requestStartedAt: startedAt)
            }
        }
        // 先发额度请求，再补慢项。手动刷新本身已安排慢项，不能再排第二轮。
        if scopeChanged && !fullRefreshFollows && refreshGate.begin(manual: true) { performSlowRefresh() }
    }

    private func finishQuota(_ fresh: UsageData, requestStartedAt: Date? = nil) {
        applyQuota(fresh, requestStartedAt: requestStartedAt)
        if quotaGate.finish() { performQuotaRefresh() }
        else { completeManualChannel(.quota) }   // 排队的手动后续请求接手时不结算旧周期
    }

    func applyQuota(_ fresh: UsageData, requestStartedAt: Date? = nil) {
        // 在合并旧值、渲染和手动回执结算之前，按本次实际返回的各个窗口核对。
        if let requestStartedAt {
            if fresh.fiveHourError == nil, fresh.fiveHourWarning == nil {
                reconcilePanelReset(.fiveHour, entry: fresh.fiveHour, requestStartedAt: requestStartedAt)
            }
            if fresh.weekError == nil, fresh.weekWarning == nil {
                reconcilePanelReset(.sevenDay, entry: fresh.week, requestStartedAt: requestStartedAt)
            }
        }
        let now = Date()
        let five = GLMFreshness.apply(fresh: fresh.fiveHour, failure: fresh.fiveHourError,
            old: usage.fiveHour, oldLastOK: fiveHourLastOK, oldError: usage.fiveHourError, now: now)
        usage.fiveHour = five.value; fiveHourLastOK = five.lastOK; usage.fiveHourError = five.error
        if fresh.fiveHour != nil { usage.fiveHourWarning = fresh.fiveHourWarning }
        let week = GLMFreshness.apply(fresh: fresh.week, failure: fresh.weekError,
            old: usage.week, oldLastOK: weekLastOK, oldError: usage.weekError, now: now)
        usage.week = week.value; weekLastOK = week.lastOK; usage.weekError = week.error
        if fresh.week != nil { usage.weekWarning = fresh.weekWarning }
        if fresh.fiveHour != nil || fresh.week != nil { usage.quotaError = nil }
        else if let error = fresh.quotaError { usage.quotaError = error }
        if fresh.quotaError == nil {
            usage.level = fresh.level
            planLevelLastOK = now
        }
        updateUI()
    }

    private func performSlowRefresh() {
        let group = DispatchGroup()
        // API 时间参数只到秒，三个网络窗口与本机 SQLite 共用同一截止秒。
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let windowDay = Calendar.current.startOfDay(for: now)
        lastSlowWindowDay = windowDay
        let credential = CredStore.loadPlanCredentialTyped()
        bindPlanCredential(credential)
        guard let key = credential.key else {
            var failed = UsageData()
            let error = credential.error
            failed.tokensTodayError = error
            failed.tokens7dError = error
            failed.tokens30dError = error
            failed.dailyTokensError = error
            failed.toolsError = error
            failed.fiveHourCardsError = error
            failed.weekCardsError = error
            failed.resetCardsError = error
            failed.subscriptionError = error
            applySlowRefresh(failed, section: .all)
            group.notify(queue: .main) { [weak self] in
                guard let self else { return }
                if self.refreshGate.finish() { self.performSlowRefresh() }
                else { self.completeManualChannel(.slow) }
            }
            return
        }
        let savedConnection = CredStore.isSavedKeyActive
        let connectionGeneration = planConnectionGeneration
        let scope = GLMUsageScope.current(credential)
        bindUsageScope(scope)
        let generation = usageGeneration
        let accumulator = RefreshAccumulator()
        var retryResetSessionAfterFinish = false

        // 各通道完成即在主线程应用，不能让本机库或其他慢请求拖住已完成的数据。
        // 每次提交都核对连接，避免旧连接的在途回调污染新连接。
        func submit(_ section: SlowSection, resetSession: String? = nil, inventoryRevision: UInt64? = nil) {
            DispatchQueue.main.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                guard self.isCurrentConnection(credential, savedConnection: savedConnection,
                                               generation: connectionGeneration) else { return }
                if (section == .models || section == .tools),
                   GLMRefreshSchedule.windowChanged(since: windowDay) {
                    // 请求跨过午夜，旧窗口的结果不可写成今天的成功记录。
                    _ = self.refreshGate.begin(manual: true)
                    return
                }
                if section == .models {
                    let current = GLMUsageScope.current(credential)
                    self.bindUsageScope(current)
                    guard generation == self.usageGeneration, current == scope else {
                        self.updateUI()
                        _ = self.refreshGate.begin(manual: true)
                        return
                    }
                }
                if section == .cards {
                    let latest = CredStore.loadResetCredential()
                    let latestSession = latest.tokens.map { GLMResetIdentity.session(jwt: $0.jwt, maas: $0.maas) }
                    guard latestSession == resetSession else {
                        if let latestSession {
                            self.bindResetCardSession(latestSession)
                            // 等当前组的其它回调退出后再自动重试；不得在旧回调里创建手动会话。
                            retryResetSessionAfterFinish = true
                        } else {
                            var failed = UsageData()
                            failed.fiveHourCardsError = latest.error
                            failed.weekCardsError = latest.error
                            failed.resetCardsError = latest.error
                            self.applySlowRefresh(failed, section: .cards)
                        }
                        return
                    }
                }
                let response = accumulator.snapshot()
                if let inventoryRevision {
                    guard self.inventory.revision == inventoryRevision else {
                        retryResetSessionAfterFinish = true
                        return
                    }
                    self.inventory.received(response, revision: inventoryRevision)
                }
                self.applySlowRefresh(response, section: section)
            }
        }

        let preload = GLMStartPlanPreload.forRefresh(now: now, scope: scope)
        // 三个时间窗完成后同批应用，避免在途时显示不同时刻的组合。
        let modelGroup = DispatchGroup()
        if let preload {
            modelGroup.enter()
            preload.get { result in
                if case .success(let snapshot) = result {
                    accumulator.update { $0.performance = snapshot.performance }
                }
                modelGroup.leave()
            }
        }
        group.enter()
        for period in GLMLocalModelStats.Period.allCases {
            modelGroup.enter()
            Fetcher.fetchModelUsage(apiKey: key, from: period.windowStart(now: now), to: now,
                                    rawKey: savedConnection, parseDaily: period == .thirtyDays,
                                    preloadedLocal: preload) { r, daily, dailyFailed, err in
                accumulator.update { current in
                    let error = r == nil ? (err ?? "no data") : nil
                    switch period {
                    case .today:
                        current.tokensToday = r
                        current.tokensTodayError = error
                    case .sevenDays:
                        current.tokens7d = r
                        current.tokens7dError = error
                    case .thirtyDays:
                        current.tokens30d = r
                        current.tokens30dError = error
                        // 每日桶与 30 天窗共享响应，但解析失败只影响图表。
                        current.dailyTokens = daily
                        current.dailyTokensError = error ?? (dailyFailed ? "每日数据解析失败" : nil)
                    }
                }
                modelGroup.leave()
            }
        }
        modelGroup.notify(queue: .main) { submit(.models) }
        // 预览不能读取真实凭据。手动套餐连接与 ZCode 邮箱可能属于不同账号。
        let accountEmail = preview ? nil : (savedConnection ? CredStore.loadZCodeAccountEmail() : CredStore.loadAccountEmail())
        let previousEmail = usage.accountEmailIsZCode ? nil : usage.accountEmail
        accumulator.update { current in
            // 独立 ZCode 身份不缓存旧值，登出或切换账号后不可继续展示上次邮箱。
            current.accountEmail = savedConnection ? accountEmail : (accountEmail ?? previousEmail)
            current.accountEmailIsZCode = savedConnection && accountEmail != nil
        }
        group.enter()
        submit(.email)
        group.enter()
        let toolsStart = GLMLocalModelStats.Period.thirtyDays.windowStart(now: now)
        Fetcher.fetchToolUsage(apiKey: key, from: toolsStart, to: now, rawKey: savedConnection) { r, err in
            accumulator.update { current in
                current.tools30d = r
                current.toolsError = r == nil ? (err ?? "no data") : nil
            }
            submit(.tools)
        }
        // 重置卡（额度重置卡）：ZCode 登录态 token 缺失/过期/待授权时优雅降级为错误提示；
        // 与「套餐连接」相互独立——连接的 API Key 供监控接口，登录态 token 供重置卡
        let resetCredential = CredStore.loadResetCredential()
        if let (jwt, maas) = resetCredential.tokens {
            let resetSession = GLMResetIdentity.session(jwt: jwt, maas: maas)
            bindResetCardSession(resetSession)
            let inventoryRevision = inventory.revision
            group.enter()
            Fetcher.fetchResetCards(jwt: jwt, maas: maas) { r in
                accumulator.update { current in
                    current.resetCards = ResetCards(fiveHour: r.fiveHour, week: r.week)
                    current.fiveHourCardsError = r.fiveHourError
                    current.weekCardsError = r.weekError
                    let errors = [r.fiveHourError, r.weekError].compactMap { $0 }
                    current.resetCardsError = errors.isEmpty ? nil : errors.joined(separator: "; ")
                }
                submit(.cards, resetSession: resetSession, inventoryRevision: inventoryRevision)
            }
        } else {
            accumulator.update { current in
                let error = resetCredential.error
                current.fiveHourCardsError = error
                current.weekCardsError = error
                current.resetCardsError = error
            }
            group.enter()
            submit(.cards)
        }
        // 套餐到期（与重置卡同周期刷新）
        group.enter()
        Fetcher.fetchSubscription(apiKey: key) { r, err in
            accumulator.update { current in
                current.subscription = r
                current.subscriptionSucceeded = err == nil
                current.subscriptionError = err
            }
            submit(.subscription)
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            guard self.isCurrentConnection(credential, savedConnection: savedConnection,
                                           generation: connectionGeneration) else {
                self.updateUI()
                if self.refreshGate.finish() { self.performSlowRefresh() }
                else { self.refresh(tokens: true, manual: false) }   // 自动旧连接重试不得伪造手动刷新会话
                return
            }
            if self.refreshGate.finish() { self.performSlowRefresh() }
            else if retryResetSessionAfterFinish { self.refresh(tokens: true, manual: false) }
            else { self.completeManualChannel(.slow) }
        }
    }

    private func applySlowRefresh(_ fresh: UsageData, section: SlowSection) {
        let now = Date()
        if section.includes(.models) {
            // 每个窗口的模型清单和本机样本同批替换。网络失败时保留对应的上次快照。
            if let samples = fresh.performance {
                if fresh.tokensToday != nil || fresh.tokens7d != nil || fresh.tokens30d != nil {
                    localModelStatsLastOK = now
                    localModelStatsError = nil
                }
                if fresh.tokensToday != nil { localModelStats[.today] = samples[.today] }
                if fresh.tokens7d != nil { localModelStats[.sevenDays] = samples[.sevenDays] }
                if fresh.tokens30d != nil { localModelStats[.thirtyDays] = samples[.thirtyDays] }
            } else if usageScope?.includesLocal == true && section == .models {
                localModelStatsError = "本机数据读取失败"
            }
            let today = GLMFreshness.apply(fresh: fresh.tokensToday, failure: fresh.tokensTodayError,
                old: usage.tokensToday, oldLastOK: tokensTodayLastOK, oldError: usage.tokensTodayError, now: now)
            usage.tokensToday = today.value; tokensTodayLastOK = today.lastOK; usage.tokensTodayError = today.error
            let seven = GLMFreshness.apply(fresh: fresh.tokens7d, failure: fresh.tokens7dError,
                old: usage.tokens7d, oldLastOK: tokens7dLastOK, oldError: usage.tokens7dError, now: now)
            usage.tokens7d = seven.value; tokens7dLastOK = seven.lastOK; usage.tokens7dError = seven.error
            let thirty = GLMFreshness.apply(fresh: fresh.tokens30d, failure: fresh.tokens30dError,
                old: usage.tokens30d, oldLastOK: tokens30dLastOK, oldError: usage.tokens30dError, now: now)
            usage.tokens30d = thirty.value; tokens30dLastOK = thirty.lastOK; usage.tokens30dError = thirty.error
            // 每日桶：失败保留旧值（不显示技术错误行）；结果未知时沿用上次图表
            let daily = GLMFreshness.apply(fresh: fresh.dailyTokens, failure: fresh.dailyTokensError,
                old: usage.dailyTokens, oldLastOK: dailyLastOK, oldError: usage.dailyTokensError, now: now)
            if let buckets = fresh.dailyTokens {
                let visibleDays = panelDesign == .flow ? flowDailyDays : buckets.count
                dailySelectedIndex = GLMDailyComparisonState.remappedSelection(dailySelectedIndex,
                    from: usage.dailyTokens, to: buckets, visibleDays: visibleDays)
                var comparison = GLMDailyComparisonState(baselineDay: dailyBaselineDay)
                comparison.validate(buckets: buckets, now: now, visibleDays: visibleDays)
                dailyBaselineDay = comparison.baselineDay
            }
            usage.dailyTokens = daily.value; dailyLastOK = daily.lastOK; usage.dailyTokensError = daily.error
        }
        if section.includes(.tools) {
            let tools = GLMFreshness.apply(fresh: fresh.tools30d, failure: fresh.toolsError,
                old: usage.tools30d, oldLastOK: toolsLastOK, oldError: usage.toolsError, now: now)
            usage.tools30d = tools.value; toolsLastOK = tools.lastOK; usage.toolsError = tools.error
        }
        if section.includes(.email) {
            // 头部可选邮箱（本地凭据读取结果，无网络语义；nil → 隐藏整行）
            usage.accountEmail = fresh.accountEmail
            usage.accountEmailIsZCode = fresh.accountEmailIsZCode
        }
        if section.includes(.cards) {
            let hasCardBatch = fresh.resetCards != nil
            let fiveCards = GLMFreshness.apply(fresh: fresh.resetCards?.fiveHour, failure: fresh.fiveHourCardsError,
                old: usage.resetCards?.fiveHour, oldLastOK: fiveHourCardsLastOK, oldError: usage.fiveHourCardsError, now: now)
            let weekCards = GLMFreshness.apply(fresh: fresh.resetCards?.week, failure: fresh.weekCardsError,
                old: usage.resetCards?.week, oldLastOK: weekCardsLastOK, oldError: usage.weekCardsError, now: now)
            fiveHourCardsLastOK = fiveCards.lastOK; weekCardsLastOK = weekCards.lastOK
            usage.fiveHourCardsError = fiveCards.error; usage.weekCardsError = weekCards.error
            if hasCardBatch || usage.resetCards != nil {
                usage.resetCards = ResetCards(fiveHour: fiveCards.value, week: weekCards.value)
            }
            if let error = fresh.resetCardsError { usage.resetCardsError = error }
            else if fresh.resetCards != nil { usage.resetCardsError = nil }
        }
        if section.includes(.subscription) {
            let subscription = GLMSubscriptionFreshness.apply(fresh: fresh.subscription, succeeded: fresh.subscriptionSucceeded,
                failure: fresh.subscriptionError, old: usage.subscription, oldLastOK: subscriptionLastOK,
                oldError: usage.subscriptionError, now: now)
            usage.subscription = subscription.0; subscriptionLastOK = subscription.1; usage.subscriptionError = subscription.2
        }

        if section.includes(.models) || section.includes(.tools) {
            let errors = [usage.tokensTodayError, usage.tokens7dError, usage.tokens30dError, usage.toolsError].compactMap { $0 }
            usage.tokensError = errors.isEmpty ? nil : errors.joined(separator: "; ")
        }
        updateUI()
    }
}
