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
        resetUseIdentity = nil
        usage.resetCards = nil
        usage.fiveHourCardsError = nil; usage.weekCardsError = nil; usage.resetCardsError = nil
        fiveHourCardsLastOK = nil; weekCardsLastOK = nil
        updateUI()
    }

    // 本机统计独立于套餐连接。三个周期共享一次只读查询，失败保留旧快照。
    private func refreshLocalModelStats() {
        DispatchQueue.global().async { [weak self] in
            let results = try? GLMLocalModelStats.loadAll(now: Date())
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let results {
                    self.localModelStats = results
                    self.localModelStatsError = nil
                } else {
                    self.localModelStatsError = "本机数据读取失败"
                }
                self.rebuildPanel()
            }
        }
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

    func refresh(tokens: Bool, manual: Bool = false) {
        GLMRefreshDispatch.start(slowDue: tokens || manual, quota: { refreshQuota(manual: manual) }, slow: {
            guard refreshGate.begin(manual: manual) else { return }
            performSlowRefresh()
        })
    }

    private func refreshQuota(manual: Bool) {
        let ready = quotaGate.begin(manual: manual)
        // 手动请求即使排队也要立即显示刷新反馈。
        if manual { setManualRefreshInFlight(true) }
        if ready { performQuotaRefresh() }
    }

    /// 手动刷新在飞位翻转：置位即重建面板呈现「刷新中…」，重入时先 cancel 旧兜底再重新武装
    func setManualRefreshInFlight(_ active: Bool) {
        manualRefreshReset?.cancel()
        manualRefreshReset = nil
        let changed = manualRefreshInFlight != active
        manualRefreshInFlight = active
        if active {
            let reset = DispatchWorkItem { [weak self] in
                guard let self, self.manualRefreshInFlight else { return }
                self.manualRefreshInFlight = false
                self.updateUI()
            }
            manualRefreshReset = reset
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: reset)
        }
        if changed { updateUI() }
    }

    private func performQuotaRefresh() {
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
        let startedAt = Date()
        let historyToken = historyCoordinator?.capture(requestStartedAt: startedAt)
        Fetcher.fetchQuota(apiKey: key, rawKey: savedConnection) { [weak self] data in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard self.isCurrentConnection(credential, savedConnection: savedConnection,
                                               generation: connectionGeneration) else {
                    self.updateUI()
                    if self.quotaGate.finish() { self.performQuotaRefresh() }
                    else { self.refreshQuota(manual: true) }
                    return
                }
                if let historyToken, let observation = GLMHistoryAdapter.observation(data, requestStartedAt: startedAt, observedAt: Date()) {
                    self.historyCoordinator?.observe(observation, token: historyToken)
                }
                self.finishQuota(data)
            }
        }
    }

    private func finishQuota(_ fresh: UsageData) {
        applyQuota(fresh)
        if quotaGate.finish() { performQuotaRefresh() }
        else { setManualRefreshInFlight(false) }   // 闸门真正释放才清位；排队的手动刷新接手后仍在飞
    }

    func applyQuota(_ fresh: UsageData) {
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
        refreshLocalModelStats()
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
            if refreshGate.finish() { performSlowRefresh() }
            return
        }
        let savedConnection = CredStore.isSavedKeyActive
        let connectionGeneration = planConnectionGeneration
        let accumulator = RefreshAccumulator()
        let group = DispatchGroup()

        // 各通道完成即在主线程应用，不能让本机库或其他慢请求拖住已完成的数据。
        // 每次提交都核对连接，避免旧连接的在途回调污染新连接。
        func submit(_ section: SlowSection, resetSession: String? = nil) {
            DispatchQueue.main.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                guard self.isCurrentConnection(credential, savedConnection: savedConnection,
                                               generation: connectionGeneration) else { return }
                if section == .cards {
                    let latest = CredStore.loadResetCredential()
                    let latestSession = latest.tokens.map { GLMResetIdentity.session(jwt: $0.jwt, maas: $0.maas) }
                    guard latestSession == resetSession else {
                        if let latestSession {
                            self.bindResetCardSession(latestSession)
                            // 旧账号的回调不可写入新账号；刷新门会把本次手动刷新排队。
                            self.refresh(tokens: true, manual: true)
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
                self.applySlowRefresh(accumulator.snapshot(), section: section)
            }
        }

        let now = Date()
        let preload = GLMStartPlanPreload.forRefresh(now: now, savedConnection: savedConnection)
        // 三个时间窗完成后同批应用，避免在途时显示不同时刻的组合。
        let modelGroup = DispatchGroup()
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
            group.enter()
            Fetcher.fetchResetCards(jwt: jwt, maas: maas) { r in
                accumulator.update { current in
                    current.resetCards = ResetCards(fiveHour: r.fiveHour, week: r.week)
                    current.fiveHourCardsError = r.fiveHourError
                    current.weekCardsError = r.weekError
                    let errors = [r.fiveHourError, r.weekError].compactMap { $0 }
                    current.resetCardsError = errors.isEmpty ? nil : errors.joined(separator: "; ")
                }
                submit(.cards, resetSession: resetSession)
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
                else { self.refresh(tokens: true, manual: true) }
                return
            }
            if self.refreshGate.finish() { self.performSlowRefresh() }
        }
    }

    private func applySlowRefresh(_ fresh: UsageData, section: SlowSection) {
        let now = Date()
        if section.includes(.models) {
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
