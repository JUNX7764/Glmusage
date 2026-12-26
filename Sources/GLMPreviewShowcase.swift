import Cocoa

/// 独立预览包与 --preview-demo 共用。只切换本进程夹具，不更改生产连接和偏好。
enum GLMPreviewScene: String, CaseIterable {
    case ordinary = "日常用量"
    case expiring = "多张卡临期"
    case empty = "暂无可用卡"
    case waiting = "等待重置确认"
    case failures = "部分刷新失败"
}

extension AppDelegate {
    func addPreviewScenes(to menu: NSMenu) {
        guard showcase else { return }
        let scenes = NSMenu()
        for scene in GLMPreviewScene.allCases {
            let item = scenes.addItem(withTitle: scene.rawValue, action: #selector(selectPreviewScene(_:)), keyEquivalent: "")
            item.target = self
            item.state = scene == previewScene ? .on : .off
        }
        let entry = menu.addItem(withTitle: "预览场景", action: nil, keyEquivalent: "")
        entry.submenu = scenes
    }

    func configureShowcaseWindow() {
        guard showcase, let window = previewWindow else { return }
        window.title = "GLM 离线预览 · " + previewScene.rawValue
        // 避免将演示余额误认成真实额度。此窗口的关闭按钮只结束当前预览进程。
        statusItem.isVisible = false
        NotificationCenter.default.addObserver(self, selector: #selector(closeShowcase(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.tickShowcase()
        }
    }

    /// 让留在桌面的演示窗口模拟成功轮询。失败项仍保留原时间，不能将错误刷新为成功。
    private func tickShowcase() {
        guard showcase else { return }
        let now = Date()
        if usage.fiveHourError == nil { fiveHourLastOK = now }
        if usage.weekError == nil { weekLastOK = now }
        if usage.fiveHourCardsError == nil { fiveHourCardsLastOK = now }
        if usage.weekCardsError == nil { weekCardsLastOK = now }
        if usage.tokensTodayError == nil { tokensTodayLastOK = now }
        if usage.tokens7dError == nil { tokens7dLastOK = now }
        if usage.tokens30dError == nil { tokens30dLastOK = now }
        if usage.dailyTokensError == nil { dailyLastOK = now }
        if usage.toolsError == nil { toolsLastOK = now }
        if usage.subscriptionError == nil { subscriptionLastOK = now }
        if localModelStatsError == nil { localModelStatsLastOK = now }
        rebuildPanel()
    }

    @objc private func closeShowcase(_ note: Notification) { if showcase { onQuit() } }

    @objc private func selectPreviewScene(_ item: NSMenuItem) {
        guard showcase, let scene = GLMPreviewScene(rawValue: item.title) else { return }
        invalidateManualRefreshSession()
        previewScene = scene
        usage = UsageData()
        resetDetailsExpanded = nil
        showingFailureDetails = false
        showingCardSettings = false
        dailySelectedIndex = nil
        dailyBaselineDay = nil
        updateMessage = nil
        installPreviewData()
        previewWindow?.title = "GLM 离线预览 · " + scene.rawValue
        rebuildPanel(force: true)
        restorePanelReadingPosition(nil)
    }

    func simulateShowcaseRefresh() {
        guard showcase, let token = beginManualRefresh() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.manualRefreshState.activeToken == token else { return }
            if self.previewScene == .ordinary, var entry = self.usage.fiveHour {
                entry.remaining = entry.remaining > 400 ? entry.remaining - 400 : entry.limit
                entry.used = entry.limit - entry.remaining
                entry.usedRatio = entry.used / entry.limit
                self.usage.fiveHour = entry
                self.fiveHourLastOK = Date()
                self.weekLastOK = Date()
            }
            self.completeManualChannel(.quota, token: token)
            self.completeManualChannel(.slow, token: token)
        }
    }
}

extension AppDelegate {
    /// 独立预览包也走真实 NSMenu、NSButton 与 NSScrollView，任何预览都不得允许用卡。
    func testShowcase() {
        func fail(_ message: String) -> Never {
            fputs("GLM showcase test: FAIL " + message + "\n", stderr)
            exit(1)
        }
        guard showcase, let window = previewWindow, window.isKeyWindow, historyCoordinator == nil else {
            fail("no active preview window or initialized real history")
        }
        func settle(_ seconds: TimeInterval = 0.1) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
            panelController.view.layoutSubtreeIfNeeded()
        }
        func button(_ role: String) -> NSButton? {
            findPanelView(panelController.view, identifier: role) as? NSButton
        }
        func scene(_ scene: GLMPreviewScene) {
            guard let menu = makePanelSettingsMenu().item(withTitle: "预览场景")?.submenu,
                  let item = menu.item(withTitle: scene.rawValue), let action = item.action,
                  NSApp.sendAction(action, to: item.target, from: item) else { fail("scene selection") }
            settle()
            guard previewScene == scene, button("GLMRole.reset.use")?.isEnabled != true else { fail("unprotected demo action") }
        }
        let top = window.frame.maxY
        scene(.expiring)
        guard let snapshot = lastPanelSnapshot, snapshot.resetCards.expanded,
              snapshot.resetCards.rows.count == 4, snapshot.resetCards.rows.first?.urgent == true else {
            fail("multiple expiring cards must automatically expand")
        }
        guard let use = button("GLMRole.reset.use"), let reset = panelCardView(.resetCards),
              abs(use.convert(use.bounds, to: reset).maxX - (reset.bounds.width - GLMPanelCard.contentInset)) < 1 else {
            fail("card action trailing edge")
        }
        button("GLMRole.reset.toggle")?.performClick(nil)
        tickShowcase()
        guard lastPanelSnapshot?.resetCards.rows.count == 1,
              lastPanelSnapshot?.resetCards.rows.first?.urgent == true else { fail("lost nearest expiry on collapse") }
        button("GLMRole.reset.toggle")?.performClick(nil)
        guard lastPanelSnapshot?.resetCards.rows.count == 4 else { fail("manual expansion lost cards") }
        scene(.empty)
        guard button("GLMRole.reset.use") == nil else { fail("use button visible without cards") }
        scene(.failures)
        let lastGoodWeek = weekLastOK
        weekCardsLastOK = Date().addingTimeInterval(-1800)
        tickShowcase()
        guard weekLastOK == lastGoodWeek, !weekCardsStale,
              lastPanelSnapshot?.quota.week.muted == true,
              lastPanelSnapshot?.resetCards.statusLines.count == 1 else { fail("cached data presented as new") }
        button("GLMRole.footer.failureDetails")?.performClick(nil)
        settle()
        guard showingFailureDetails, panelCardView(.quota) == nil, handlePanelEscape() else { fail("failure page") }
        scene(.waiting)
        guard lastPanelSnapshot?.quota.week.percentText == "—" else { fail("old balance at reset") }
        scene(.ordinary)
        button("CacheCollapse")?.performClick(nil)
        button("CachePeriod.0")?.performClick(nil)
        button("CacheCollapse")?.performClick(nil)
        settle()
        // 今日唯一有计量的模型为 5,000,000 / 5,200,000。保留“本机”，避免暗示全账号命中率。
        let cacheSummary = button("CacheCollapse")?.accessibilityValue() as? String
        guard cacheStatsPeriod == .today, cacheSummary == "今天 · 本机 96%" else {
            fail("period summary \(cacheSummary ?? "missing")")
        }
        let clip = panelScroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, panelRoot.frame.height - clip.bounds.height)))
        panelScroll.reflectScrolledClipView(clip)
        let y = clip.bounds.minY
        showCardSettings()
        settle()
        finishCardSettings()
        settle()
        guard abs(clip.bounds.minY - y) < 1, abs(top - window.frame.maxY) < 1 else { fail("reading or top position lost") }
        button("GLMRole.footer.refresh")?.performClick(nil)
        settle(0.65)
        guard lastPanelSnapshot?.quota.fiveHour.emphasized == true else { fail("missing simulated refresh highlight") }
        print("GLM showcase test: PASS (5 scenes, expiry, safe actions, details, collapse, settings, refresh)")
        exit(0)
    }
}
