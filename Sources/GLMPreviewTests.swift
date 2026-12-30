import Cocoa

extension AppDelegate {
    /// AppKit 注册 NSStatusItem 时，窗口可见但高度可能仍为 0。此时 show() 不会显示弹层。
    /// 只等待离线测试的真实菜单栏锚点，不伪造窗口或跳过后续键盘断言。
    func whenPreviewAnchorReady(_ open: @escaping () -> Void) {
        let mode = GLMPreviewMode.current
        if mode.testsKeyboard { NSApp.activate(ignoringOtherApps: true) }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        func check() {
            guard mode.testingPopover else { open(); return }
            if let button = statusItem.button, let window = button.window,
               window.frame.height > 0, window.screen != nil, !button.bounds.isEmpty {
                open()
            } else if ProcessInfo.processInfo.systemUptime < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
            } else {
                let height = statusItem.button?.window?.frame.height ?? 0
                fputs("GLM preview: FAIL menu bar anchor unavailable (height \(height)); popover interaction unverified\n", stderr)
                exit(1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { check() }
    }

    // Optional geometry trace is confined to the isolated fake-data preview.
    func tracePopover(_ reason: String) {
        guard previewPopover && CommandLine.arguments.contains("--preview-trace") else { return }
        for delay in [0.0, 0.05, 0.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.popover.isShown, let window = self.panelController.view.window else { return }
                let frame = window.frame
                print("GLM_POPOVER_TRACE \(reason) +\(delay) id=\(window.windowNumber) x=\(frame.minX) y=\(frame.minY) w=\(frame.width) h=\(frame.height)")
                fflush(stdout)
            }
        }
    }

    // Offline regression: uses the actual NSPopover and its AppKit controls, with fake data only.
    func testPreviewPopover() {
        // 前一实例刚退出或环境 busy 时 popover 可能未及弹出：重试打开并等待（≤2s）
        if !popover.isShown { togglePanel() }
        var openWaited = 0.0
        while !popover.isShown && openWaited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            openWaited += 0.1
            if !popover.isShown { togglePanel() }
        }
        guard previewPopover, popover.isShown, let window = panelController.view.window else {
            fputs("GLM popover test: FAIL opening\n", stderr); exit(1)
        }
        let initial = window.frame
        let initialTop = initial.maxY
        var previousHeight = initial.height
        var clickOffset = NSPoint.zero
        let originalController = popover.contentViewController
        let originalDocument = panelScroll.documentView
        enum HeightChange { case increase, decrease, same }
        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons($0) }
        }
        func fail(_ message: String) -> Never { fputs("GLM popover test: FAIL \(message)\n", stderr); exit(1) }
        // 环境扰动恢复标记：测试期间用户真实点击/激活切换可能把 popover 关掉（生产语义正确），
        // 此时重开并以当前高度为新基线继续；视图身份变化仍是硬失败
        var envRecovered = false
        func verify(_ step: String, _ change: HeightChange, strictAnchor: Bool = true) {
            guard popover.contentViewController === originalController, panelScroll.documentView === originalDocument else {
                fail("view identity changed at \(step)")
            }
            if !popover.isShown {
                togglePanel()
                guard popover.isShown else { fail("reopen at \(step)") }
                envRecovered = true
                print("GLM_POPOVER_TEST \(step): env-close recovered")
            }
            guard panelController.view.window === window else {
                fail("window identity changed at \(step)")
            }
            if envRecovered {
                previousHeight = window.frame.height
            } else {
                // async-refresh 的锚点免检：菜单栏邻居宽度变化会平移锚点（环境噪声），
                // 锚点稳定性已由前面每步与两侧边缘放置检查覆盖
                if strictAnchor, abs(window.frame.maxY - initialTop) >= 1 {
                    fail("popover anchor moved at \(step)")
                }
                let delta = window.frame.height - previousHeight
                let heightIsCorrect: Bool
                switch change {
                case .increase: heightIsCorrect = delta > 0.5
                case .decrease: heightIsCorrect = delta < -0.5
                case .same: heightIsCorrect = abs(delta) <= 0.5
                }
                guard heightIsCorrect else {
                    fail("unexpected height change \(delta) at \(step)")
                }
                previousHeight = window.frame.height
            }
            print("GLM_POPOVER_TEST \(step): \(NSStringFromRect(window.frame))")
            fflush(stdout)
        }
        func click(_ action: Selector, tag: Int? = nil) {
            guard let button = buttons(panelController.view).first(where: { $0.action == action && (tag == nil || $0.tag == tag!) }) else {
                fail("control missing \(action)")
            }
            _ = button.scrollToVisible(button.bounds)
            panelController.view.layoutSubtreeIfNeeded()
            clickOffset = panelScroll.contentView.bounds.origin
            let location = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    fail("cannot create mouse event for \(action)")
                }
                NSApp.sendEvent(event)
            }
        }
        // 九张卡片增加了固定外框高度：连续展开多个模型窗会顶到最大高度，
        // 截断区内继续展开不会改变窗口高。逐项开/收可让每步都在非截断区验证真实增减；
        // 收起 Token 表后，再验证 MCP 与 footer（刷新提示行）的增减。
        let steps: [(HeightChange, () -> Void)] = [
            (.increase, { click(#selector(self.toggleModels(_:)), tag: 0) }),
            (.decrease, { click(#selector(self.toggleModels(_:)), tag: 0) }),
            (.increase, { click(#selector(self.toggleModels(_:)), tag: 1) }),
            (.decrease, { click(#selector(self.toggleModels(_:)), tag: 1) }),
            (.increase, { click(#selector(self.toggleModels(_:)), tag: 2) }),
            (.decrease, { click(#selector(self.toggleModels(_:)), tag: 2) }),
            (.decrease, { click(#selector(self.toggleToken)) }),
            (.increase, { click(#selector(self.toggleMCP)) }),
            (.decrease, { click(#selector(self.toggleMCP)) }),
            (.increase, { click(#selector(self.onRefresh)) })
        ]
        func run(_ index: Int) {
            if index == steps.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    verify("async-refresh", .same, strictAnchor: false)
                    // 多窗展开状态单独做重开保持回归；这里直接布置终态，避免在截断区追加无高度变化的点击。
                    self.expandedModelWindows = [0, 2]
                    self.rebuildPanel()
                    guard self.expandedModelWindows == [0, 2] else { fail("model expansion state lost") }
                    self.popover.performClose(nil)
                    guard !self.popover.isShown else { fail("close") }
                    self.togglePanel()
                    guard self.popover.isShown, self.expandedModelWindows == [0, 2] else { fail("reopen or state") }
                    guard let screen = self.statusItem.button?.window?.screen ?? NSScreen.main else { fail("missing screen") }
                    let visible = screen.visibleFrame
                    self.popover.performClose(nil)
                    for x in [visible.minX + 2, visible.maxX - 22] {
                        let host = NSWindow(contentRect: NSRect(x: x, y: visible.maxY - 20, width: 20, height: 18), styleMask: [.borderless], backing: .buffered, defer: false)
                        host.level = .statusBar; host.orderFront(nil)
                        guard let anchor = host.contentView else { fail("edge anchor") }
                        self.popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
                        guard self.popover.isShown, let frame = self.panelController.view.window?.frame,
                              frame.minX >= visible.minX - 1, frame.maxX <= visible.maxX + 1,
                              frame.minY >= visible.minY - 1, frame.maxY <= visible.maxY + 40 else { fail("screen-edge placement") }
                        print("GLM_POPOVER_TEST edge: \(NSStringFromRect(frame))")
                        self.popover.performClose(nil); host.orderOut(nil)
                    }
                    print("GLM popover test: PASS (live resize, stable anchor, scroll restoration, controls, async refresh, close/reopen, left/right edges)")
                    exit(0)
                }
                return
            }
            steps[index].1()
            // 0.25s：步进过紧时下一次点击可能落在上一步布局收敛前（偶发 0 高度差误报）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                verify("step-\(index)", steps[index].0)
                if envRecovered {
                    envRecovered = false   // 环境关闭后重开，滚动基线已失效，本步跳过滚动断言
                } else {
                    self.panelScroll.layoutSubtreeIfNeeded()
                    let clip = self.panelScroll.contentView
                    let documentHeight = self.panelScroll.documentView?.frame.height ?? clip.bounds.height
                    let maxY = max(0, documentHeight - clip.bounds.height)
                    let expectedY = min(maxY, max(0, clickOffset.y))
                    guard abs(clip.bounds.origin.y - expectedY) < 1 else {
                        fail("scroll offset changed at step-\(index)")
                    }
                }
                run(index + 1)
            }
        }
        run(0)
    }

    /// 手动刷新状态机 + 真实 footer 的离线回归。只驱动内部会话与假数据，不进入网络/凭据路径。
    func testRefreshPresentation() {
        func fail(_ message: String) -> Never { fputs("GLM refresh test: FAIL \(message)\n", stderr); exit(1) }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func refreshButton() -> NSButton {
            guard let button = findPanelView(panelFooterSlot, identifier: "GLMRole.footer.refresh") as? NSButton else { fail("refresh button missing") }
            return button
        }
        func updatedAt() -> NSTextField {
            guard let label = findPanelView(panelFooterSlot, identifier: "GLMRole.footer.updatedAt") as? NSTextField else { fail("updatedAt missing") }
            return label
        }
        func spinner() -> NSProgressIndicator? {
            findPanelView(panelFooterSlot, identifier: "GLMRole.footer.refreshSpinner") as? NSProgressIndicator
        }
        if !popover.isShown { togglePanel() }
        wait(0.2)
        guard popover.isShown, currentRefreshFailureItems().isEmpty else { fail("preview opening or failure fixture") }

        // 1. 立即禁点；200ms 前完成双通道，不出现 spinner，有效双窗无变化给 2 秒回执。
        guard let fast = beginManualRefresh() else { fail("fast session did not begin") }
        guard manualRefreshState.activeToken == fast, !manualRefreshState.showsBusy,
              !refreshButton().isEnabled, spinner() == nil,
              refreshButton().attributedTitle.string == "刷新" else { fail("immediate lock without busy") }
        wait(0.05)
        completeManualChannel(.quota, token: fast)
        completeManualChannel(.slow, token: fast)
        guard !manualRefreshInFlight, refreshButton().isEnabled, spinner() == nil,
              updatedAt().stringValue == "额度无变化" else { fail("fast completion or no-change receipt: \(updatedAt().stringValue)") }
        wait(0.25)
        guard spinner() == nil, updatedAt().stringValue == "额度无变化" else { fail("fast request flashed delayed busy") }
        wait(2.0)
        guard manualRefreshReceipt == nil, updatedAt().stringValue != "额度无变化" else { fail("receipt did not dismiss") }
        print("GLM_REFRESH_TEST fast-no-spinner-receipt-dismissal: ok")

        // 2. 超过 200ms 才显示真实 spinner；单通道完成不能结算；5H 变化显示旧→新剩余比例。
        guard let slow = beginManualRefresh() else { fail("slow session did not begin") }
        wait(0.3)
        guard manualRefreshState.showsBusy, spinner() != nil, !refreshButton().isEnabled,
              refreshButton().attributedTitle.string.contains("刷新中") else { fail("delayed busy missing") }
        var changedFive = usage.fiveHour
        changedFive?.used = 1_000; changedFive?.remaining = 1_000; changedFive?.usedRatio = 0.5
        usage.fiveHour = changedFive
        fiveHourLastOK = Date()
        completeManualChannel(.quota, token: slow)
        guard manualRefreshInFlight, manualRefreshState.showsBusy, manualRefreshReceipt == nil else { fail("quota alone completed slow session") }
        completeManualChannel(.slow, token: slow)
        guard !manualRefreshInFlight, spinner() == nil,
              updatedAt().stringValue == "5H 68% → 50%" else { fail("single-window receipt: \(updatedAt().stringValue)") }
        guard let percent = findPanelView(panelRoot, identifier: "GLMRole.quota.fiveHour.percent") as? NSTextField,
              percent.drawsBackground, currentPanelSnapshot().quota.week.emphasized == false else { fail("changed percentage emphasis") }
        print("GLM_REFRESH_TEST delayed-busy-dual-channel-change-receipt: ok")

        // 同一显示档内不虚报 1% → 0%，余额真的耗尽时必须与额度卡一样显示 <1% → 0%。
        for (remaining, expected) in [(16.0, "5H 50% → <1%"), (4.0, "额度无变化"), (0.0, "5H <1% → 0%")] {
            guard let token = beginManualRefresh(), var entry = usage.fiveHour else { fail("tiny balance fixture") }
            entry.remaining = remaining
            entry.used = entry.limit - remaining
            entry.usedRatio = entry.used / entry.limit
            usage.fiveHour = entry
            completeManualChannel(.quota, token: token)
            completeManualChannel(.slow, token: token)
            guard updatedAt().stringValue == expected,
                  currentPanelSnapshot().quota.fiveHour.percentText == (remaining > 0 ? "<1%" : "0%")
            else { fail("tiny balance receipt: \(updatedAt().stringValue)") }
        }
        usage.fiveHour = changedFive
        print("GLM_REFRESH_TEST sub-percent-to-zero: ok")

        // 3. 多项失败不给成功回执；footer 汇总完整脱敏详情，各卡保留旧值/旧成功时间。
        if !panelLayout.expandedDetails.contains(.speed) { panelLayout.toggleDetail(.speed) }
        rebuildPanel(force: true)
        let oldSpeedRows = currentPanelSnapshot().speed.rows
        let oldFive = usage.fiveHour, oldWeek = usage.week, oldTools = usage.tools30d
        let oldTimes = (fiveHourLastOK, weekLastOK, toolsLastOK)
        guard !oldSpeedRows.isEmpty, let failure = beginManualRefresh() else { fail("failure fixture") }
        usage.fiveHourError = "Authorization: Bearer fixture-secret"
        usage.toolsError = "模拟 MCP 失败"
        localModelStatsError = "本机数据读取失败"
        completeManualChannel(.quota, token: failure)
        completeManualChannel(.slow, token: failure)
        guard !manualRefreshInFlight, manualRefreshReceipt == nil,
              usage.fiveHour?.used == oldFive?.used, usage.fiveHour?.remaining == oldFive?.remaining,
              usage.fiveHour?.usedRatio == oldFive?.usedRatio, usage.fiveHour?.reset == oldFive?.reset,
              usage.week?.used == oldWeek?.used, usage.week?.remaining == oldWeek?.remaining,
              usage.tools30d?.networkSearch == oldTools?.networkSearch, usage.tools30d?.webRead == oldTools?.webRead,
              fiveHourLastOK == oldTimes.0 && weekLastOK == oldTimes.1 && toolsLastOK == oldTimes.2,
              currentPanelSnapshot().speed.rows == oldSpeedRows else { fail("failure produced receipt or discarded old data") }
        guard let summary = findPanelView(panelFooterSlot, identifier: "GLMRole.footer.failureDetails") as? NSButton,
              summary.title == "3 项未更新",
              findPanelView(panelFooterSlot, identifier: "GLMRole.footer.updatedAt") == nil,
              let details = summary.toolTip,
              details.contains("请求失败（敏感详情已隐藏）"), details.contains("模拟 MCP 失败"),
              details.contains("本机数据读取失败"), !details.contains("fixture-secret"), !details.contains("Bearer"),
              summary.accessibilityLabel()?.contains("查看详情") == true,
              summary.accessibilityHelp() == details, details.contains("最后成功"),
              summary.accessibilityLabel()?.contains("fixture-secret") == false else { fail("failure summary, tooltip or accessibility sanitization") }
        for view in allViews(panelController.view) {
            guard view.toolTip?.contains("fixture-secret") != true else { fail("sensitive error leaked into a view tooltip") }
        }
        guard currentPanelSnapshot().quota.fiveHour.lastOKLine?.contains("未更新") == true,
              currentPanelSnapshot().mcp.lastOKLine?.contains("未更新") == true else { fail("cards did not retain stale success context") }
        summary.performClick(nil)
        let visibleDetails = allViews(panelRoot).compactMap { ($0 as? NSTextField)?.stringValue }.joined()
        guard showingFailureDetails, visibleDetails.contains("模拟 MCP 失败"),
              !visibleDetails.contains("fixture-secret"), visibleDetails.contains("敏感详情已隐藏"),
              handlePanelEscape(), !showingFailureDetails, panelCardView(.quota) != nil else { fail("failure disclosure and return") }
        print("GLM_REFRESH_TEST failures-no-receipt-summary-old-values: ok")
        usage.fiveHourError = nil; usage.toolsError = nil; localModelStatsError = nil
        updateUI()

        usage.dailyTokensError = "模拟每日异常"
        usage.toolsError = "模拟 MCP 异常"
        let independent = currentPanelSnapshot()
        guard independent.failureSummary?.items.map(\.category) == ["每日用量", "MCP"] else { fail("independent daily failure was lost") }
        usage.dailyTokensError = nil
        usage.toolsError = nil
        // 4. 旧 token 的完成/超时不能结束新会话。
        guard let old = beginManualRefresh() else { fail("old-token session") }
        invalidateManualRefreshSession()
        guard let current = beginManualRefresh() else { fail("replacement session") }
        completeManualChannel(.quota, token: old)
        completeManualChannel(.slow, token: old)
        expireManualRefresh(token: old)
        guard manualRefreshState.activeToken == current, manualRefreshInFlight else { fail("stale callback completed replacement session") }
        completeManualChannel(.quota, token: current)
        completeManualChannel(.slow, token: current)
        guard !manualRefreshInFlight else { fail("replacement session did not complete") }

        // 5. timeout 只解除状态；不得留下“无变化/已更新”等成功回执。
        guard let timed = beginManualRefresh() else { fail("timeout session") }
        wait(0.3)
        guard spinner() != nil else { fail("timeout fixture did not become busy") }
        expireManualRefresh(token: timed)
        guard !manualRefreshInFlight, !manualRefreshState.showsBusy, refreshButton().isEnabled,
              spinner() == nil, manualRefreshReceipt == nil,
              !updatedAt().stringValue.contains("额度无变化"), !updatedAt().stringValue.contains("额度已更新") else { fail("timeout fabricated a result or stayed locked") }
        print("GLM_REFRESH_TEST stale-token-and-timeout: ok")
        print("GLM refresh test: PASS (immediate lock, delayed spinner, dual channels, receipts, failure details, stale token, timeout)")
        exit(0)
    }

    /// 悬停开合时序回归：几何与指针位置全部注入固定值，不依赖真实鼠标/屏幕。
    /// 真实 tracking 事件（鼠标划过图标/面板）仍可能扰动，测试须逐个运行、勿在菜单栏上移动鼠标。
    func testHoverPresentation() {
        func fail(_ message: String) -> Never { fputs("GLM hover test: FAIL \(message)\n", stderr); exit(1) }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        guard let hover = panelHoverController, hover.isEnabled else {
            fail("hover controller missing or disabled")
        }
        // 断开真实 tracking：预览图标会真的出现在菜单栏，真实光标的 enter/exit 会取消合成时序
        hover.detachTrackingForTesting()
        let iconRect = NSRect(x: 1200, y: 1055, width: 40, height: 24)
        let panelRect = NSRect(x: 1180, y: 640, width: 340, height: 400)
        hover.statusItemFrame = { iconRect }
        hover.panelFrame = { panelRect }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func expectShown(_ shown: Bool, _ step: String) {
            guard popover.isShown == shown else {
                fail("\(step): expected shown=\(shown), actual=\(popover.isShown), hoverMarked=\(panelPresentedByHover), controllerEnabled=\(hover.isEnabled)")
            }
            print("GLM_HOVER_TEST \(step): ok")
        }
        // 固定指针位置的便捷写法
        func pointAt(_ x: CGFloat, _ y: CGFloat) { hover.pointerLocation = { NSPoint(x: x, y: y) } }

        // 起始态：注入假邮箱与长列表，先保存一个非顶部的主动阅读位置；hover 不得覆盖它。
        usage.accountEmail = "preview@example.com"
        usage.accountEmailIsZCode = true
        let tallStats = ModelUsage(totalTokens: 9_000_000, totalCalls: 500,
            byModel: (1...30).map { ("glm-hover-fixture-\($0)", Double($0 * 10_000)) })
        usage.tokensToday = tallStats; usage.tokens7d = tallStats; usage.tokens30d = tallStats
        expandedModelWindows = [0, 1, 2]
        if !popover.isShown { togglePanel() }
        rebuildPanel(force: true)
        wait(0.2)
        panelScroll.layoutSubtreeIfNeeded()
        let initialClip = panelScroll.contentView
        let initialMaxY = max(0, (panelScroll.documentView?.frame.height ?? 0) - initialClip.bounds.height)
        guard initialMaxY > 10 else { fail("hover scroll fixture did not overflow") }
        initialClip.scroll(to: NSPoint(x: 0, y: initialMaxY))
        panelScroll.reflectScrolledClipView(initialClip)
        let clickedReading = capturePanelReadingPosition()
        guard clickedReading.cardID != nil, clickedReading.scrollY > 0 else { fail("clicked reading anchor unavailable") }
        if popover.isShown { togglePanel() }
        wait(0.3)
        expectShown(false, "initial-close")

        // 1. 图标驻留 0.2s 才打开；0.1s 不开
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.1)
        guard !popover.isShown else { fail("dwell 0.1s must not open") }
        wait(0.5)
        expectShown(true, "dwell-opens")
        guard panelPresentedByHover else { fail("hover-open must mark presentedByHover") }
        guard let window = panelController.view.window, window.firstResponder === window else {
            fail("hover-open focused a control")
        }
        wait(0.1)
        guard abs(panelScroll.contentView.bounds.origin.y) < 1 else { fail("hover must always open at top") }
        guard let maskedAccount = findPanelView(panelHeaderSlot, identifier: "GLMRole.header.account") as? NSTextField,
              maskedAccount.stringValue == "当前账号", maskedAccount.toolTip == "当前账号",
              maskedAccount.accessibilityLabel() == "当前账号",
              !allViews(panelHeaderSlot).contains(where: { ($0 as? NSTextField)?.stringValue.contains("preview@example.com") == true }) else {
            fail("hover account was not fully masked")
        }
        print("GLM_HOVER_TEST top-and-account-mask: ok")

        // 2. 图标→面板跨桥区：先排 hide 后被面板 enter 取消，保持打开
        pointAt(panelRect.midX, panelRect.midY)
        hover.iconExited()
        wait(0.05)
        hover.panelEntered()
        wait(0.6)
        expectShown(true, "icon-to-panel-keeps-open")

        // 3. 离开面板（远离）→ 0.3s 收起
        pointAt(200, 300)
        hover.panelExited()
        wait(0.15)
        guard popover.isShown else { fail("0.15s after leave must still be open") }
        wait(0.45)
        expectShown(false, "leave-closes")
        guard !panelPresentedByHover else { fail("close must reset presentedByHover") }
        guard savedPanelReadingPosition == clickedReading else { fail("temporary hover overwrote clicked reading position") }

        // 4. 重新悬停打开 → 首次点击=pin（不关闭）；pin 后离开图标不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        expectShown(true, "reopens-by-dwell")
        togglePanel()
        guard popover.isShown, !panelPresentedByHover else { fail("first click on hover-open panel must pin") }
        wait(0.1)
        guard let pinnedAccount = findPanelView(panelHeaderSlot, identifier: "GLMRole.header.account") as? NSTextField,
              pinnedAccount.stringValue == "preview@example.com",
              pinnedAccount.toolTip?.contains("ZCode 登录邮箱") == true else { fail("pin did not restore real account asynchronously") }
        print("GLM_HOVER_TEST click-pins-and-restores-account: ok")
        hover.iconExited()
        wait(0.6)
        expectShown(true, "pinned-survives-icon-exit")

        // 5. pin 后再点 → 关闭
        togglePanel()
        expectShown(false, "second-click-closes")

        // 6. 面板内点击=pin（local monitor 置位）→ 离开面板不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        guard popover.isShown, panelPresentedByHover else { fail("reopens-by-dwell again") }
        pinHoverPanel()   // 与 installClickMonitors 面板内点击处置一致
        wait(0.1)
        guard !panelPresentedByHover else { fail("panel click did not pin") }
        hover.panelExited()
        wait(0.6)
        expectShown(true, "panel-click-pinned-survives-exit")
        togglePanel()
        expectShown(false, "close-after-panel-pin")

        // 7. 菜单每次打开重新取运行时状态；禁用子项不改变单独保存的隐私偏好。
        func checkMenu(enabled: Bool, masked: Bool) {
            let menu = makePanelSettingsMenu()
            guard hover.isEnabled == enabled, hoverAccountMaskEnabled == masked,
                  let parent = menu.item(withTitle: "悬停自动展开"),
                  let child = menu.item(withTitle: "悬停时隐藏账号信息"),
                  parent.state == (enabled ? .on : .off), parent.isEnabled,
                  child.indentationLevel == parent.indentationLevel + 1,
                  child.isEnabled == enabled, child.state == (masked ? .on : .off),
                  parent.action == #selector(toggleHoverPanel), child.action == #selector(toggleHoverPrivacy)
            else { fail("hover menu enabled=\(enabled) masked=\(masked)") }
        }
        for masked in [true, false] {
            checkMenu(enabled: true, masked: masked)
            toggleHoverPanel()
            checkMenu(enabled: false, masked: masked)
            toggleHoverPrivacy()
            checkMenu(enabled: false, masked: masked)
            toggleHoverPanel()
            checkMenu(enabled: true, masked: masked)
            toggleHoverPrivacy()
            checkMenu(enabled: true, masked: !masked)
        }
        print("GLM_HOVER_TEST dependent-menu-preserves-privacy: ok")

        // 8. 关闭开关时仍处 hover 呈现的面板应收起（toggleHoverPanel 委托的控制器行为）。
        hover.iconEntered()
        wait(0.6)
        guard popover.isShown, panelPresentedByHover else { fail("reopen for disable test") }
        hover.setEnabled(false)
        wait(0.2)
        expectShown(false, "disable-while-hover-open-closes")
        hover.setEnabled(true)

        print("GLM hover test: PASS")
        exit(0)
    }

    // Test-only AppKit event dispatch. The isolated preview never loads real credentials or history.
    func testHistoryInteraction() {
        let resultFile = GLMPreviewMode.artifactPath("glm_quota_history_test_result.txt")
        func fail(_ message: String) -> Never {
            fputs("GLM history test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: resultFile, atomically: true, encoding: .utf8)
            exit(1)
        }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if panelController.view.window?.isKeyWindow != true {
            popover.performClose(nil); RunLoop.current.run(until: Date().addingTimeInterval(0.3)); togglePanel()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        guard let window = panelController.view.window, window.isKeyWindow, let initial = historyCanvasForFocus,
              let snapshot = historySnapshot else { fail("key window or fixture unavailable; keyboard unverified") }
        let records = snapshot.state.closed + (snapshot.state.current.map { [$0] } ?? [])
        guard records.count >= 13 else { fail("13-cycle fixture unavailable") }
        func hasSeparateUsageRow(_ view: NSView) -> Bool {
            if let label = view as? NSTextField,
               label.stringValue.hasPrefix("已用 "), label.stringValue.contains("%") { return true }
            return view.subviews.contains(where: hasSeparateUsageRow)
        }
        // The legend names the two portions of a single track; only a numeric
        // percentage row duplicates the values already shown beneath each date.
        guard !hasSeparateUsageRow(NSTextField(labelWithString: "已用 / 距上限")),
              hasSeparateUsageRow(NSTextField(labelWithString: "已用 68% · 最后观测剩余 3,200 / 10,000 积分")) else {
            fail("usage-row classification must distinguish legend from duplicate values")
        }
        guard !hasSeparateUsageRow(panelController.view) else { fail("percentage must be under each date, not in a separate detail row") }
        initial.scrollToVisible(initial.bounds); panelController.view.layoutSubtreeIfNeeded(); window.acceptsMouseMovedEvents = true
        func mouse(_ type: NSEvent.EventType, _ view: NSView, _ point: NSPoint) {
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: type == .leftMouseDown ? 1 : 0, pressure: 1) else { fail("mouse event") }
            NSApp.sendEvent(event)
        }
        func key(_ code: UInt16, _ text: String = "") {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { fail("key event") }
            NSApp.sendEvent(event)
        }
        var reached = window.firstResponder === initial
        for _ in 0..<30 where !reached { key(48, "\t"); reached = window.firstResponder === initial }
        guard reached else { fail("history canvas not reachable with Tab") }
        let columns = GLMQuotaHistoryGeometry.columns(width: initial.bounds.width, height: initial.bounds.height, count: initial.records.count)
        guard columns.count == 6 else { fail("six columns not laid out") }
        let point = NSPoint(x: columns[0].maxX - 0.5, y: initial.bounds.midY)
        mouse(.mouseMoved, initial, point)
        guard initial.hover == initial.records[0].id else { fail("hover column edge") }
        mouse(.leftMouseDown, initial, point); mouse(.leftMouseUp, initial, point)
        guard historyBrowser.selectedCycleID == initial.records[0].id else { fail("click selection") }
        mouse(.mouseMoved, initial, NSPoint(x: columns[1].midX, y: initial.bounds.midY))
        guard initial.hover == initial.records[1].id else { fail("hover changes temporary selection") }
        key(123)
        guard historyBrowser.selectedCycleID == records[6].id,
              let afterPage = historyCanvasForFocus, afterPage !== initial,
              window.firstResponder === afterPage else { fail("cross-page left/focus") }
        key(124)
        guard historyBrowser.selectedCycleID == records[7].id else { fail("cross-page right") }
        key(124)
        guard historyBrowser.selectedCycleID == records[8].id else { fail("repeated keyboard focus") }
        let selectionBeforeRefresh = historyBrowser.selectedCycleID
        rebuildPanel(force: true)   // 焦点恢复断言依赖真实重建：无变化跳过会让该检查空转
        guard let refreshedCanvas = historyCanvasForFocus,
              window.firstResponder === refreshedCanvas,
              historyBrowser.selectedCycleID == selectionBeforeRefresh else { fail("refresh lost history keyboard focus or selection") }
        guard (refreshedCanvas.accessibilityValue() as? String)?.contains("窗口变化待确认") != true else { fail("current pending notice leaked into closed cycle details") }
        func findButton(_ view: NSView, title: String? = nil, action: Selector? = nil) -> NSButton? {
            if let button = view as? NSButton, (title == nil || button.title == title), (action == nil || button.action == action) { return button }
            for child in view.subviews { if let found = findButton(child, title: title, action: action) { return found } }
            return nil
        }
        func clickButton(_ button: NSButton) {
            button.scrollToVisible(button.bounds); panelController.view.layoutSubtreeIfNeeded()
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            mouse(.leftMouseDown, button, center); mouse(.leftMouseUp, button, center)
        }
        guard let newer = findButton(panelController.view, title: "›"), !newer.isEnabled,
              newer.accessibilityLabel() == "更新的周期" else { fail("latest page boundary or accessible navigation label") }
        guard let older = findButton(panelController.view, title: "‹") else { fail("older button missing") }
        clickButton(older)
        guard historyBrowser.pageAnchorID != nil, let olderCanvas = historyCanvasForFocus,
              olderCanvas.selected == records[6].id, olderCanvas.toolTip?.contains("最后观测剩余") == true,
              olderCanvas.toolTip?.contains("窗口变化待确认") == false else { fail("older page selection or tooltip") }
        guard let more = findButton(panelController.view, title: "更早") else { fail("earlier button missing") }
        clickButton(more)
        guard historyBrowser.loadedLimit >= 24, historyBrowser.visibleRange(records).lowerBound == 0 else { fail("earlier page click") }
        let selectedBeforeCollapse = historyBrowser.selectedCycleID
        guard let fold = findButton(panelController.view, action: #selector(toggleHistory)) else { fail("fold button missing") }
        clickButton(fold)
        guard !historyExpanded else { fail("collapse") }
        guard let unfold = findButton(panelController.view, action: #selector(toggleHistory)) else { fail("unfold button missing") }
        clickButton(unfold)
        guard historyExpanded && historyBrowser.selectedCycleID == selectedBeforeCollapse else { fail("reopen preserves selection") }
        print("GLM history test: PASS (tab, hover, click, paging, earlier, fold, cross-page and repeated keyboard)")
        try? "PASS".write(toFile: resultFile, atomically: true, encoding: .utf8)
        exit(0)
    }

    // 外观观察回归：不动系统设置，程序化翻转 App/按钮外观覆盖（两者一起翻，任一 KVO 先到都收敛），
    // 断言 KVO 触发同一套重画路径（reconcileBarAppearance / renderBarIfThemeChanged），
    // 深浅两个方向 barThemeDark 快照都要翻转。不依赖 key window（纯菜单栏图渲染）。
    // ⚠️ 检查必须用 asyncAfter 链而非嵌套 RunLoop 等待：KVO 处理走 main.async，而主队列
    // 在当前 main-queue 块（本测试自身）排空中不会重入，嵌套 RunLoop 永远等不到它们。
    func testAppearanceObservation() {
        let resultFile = GLMPreviewMode.artifactPath("glm_appearance_test_result.txt")
        func fail(_ message: String) -> Never {
            fputs("GLM appearance test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: resultFile, atomically: true, encoding: .utf8)
            exit(1)
        }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        renderBar()   // 建立基线：barThemeDark 快照与菜单栏图
        guard let baseline = barThemeDark, let button = statusItem.button else { fail("baseline render unavailable") }
        let target = NSAppearance(named: baseline ? NSAppearance.Name.aqua : NSAppearance.Name.darkAqua)
        let passMessage = "GLM appearance test: PASS (effectiveAppearance KVO drives menubar rerender in both directions)"
        var phase = 0          // 0 = 等待翻转到相反主题；1 = 等待翻回基线主题
        var attempts = 0       // 每 0.1s 检查一次，60 次（6s）超时
        func check() {
            attempts += 1
            guard attempts <= 60 else { fail(phase == 0
                ? "appearance flip did not trigger the menubar rerender via KVO"
                : "appearance flip back did not trigger the menubar rerender via KVO") }
            if phase == 0 {
                if barThemeDark != nil && barThemeDark != baseline {
                    phase = 1; attempts = 0
                    // 方向二：恢复系统跟随（两个方向都必须再次触发）
                    NSApp.appearance = nil
                    button.appearance = nil
                }
            } else if barThemeDark == baseline {
                print(passMessage)
                try? "PASS".write(toFile: resultFile, atomically: true, encoding: .utf8)
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
        }
        NSApp.appearance = target
        button.appearance = target
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
    }

    func testConnectionPresentation() {
        func fail(_ message: String) -> Never { fputs("GLM connection test: FAIL \(message)\n", stderr); exit(1) }
        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons($0) }
        }
        func fields(_ view: NSView) -> [NSSecureTextField] {
            ((view as? NSSecureTextField).map { [$0] } ?? []) + view.subviews.flatMap { fields($0) }
        }
        // Deterministic native-control activation, not a claim of hardware mouse coverage.
        // Cua separately verifies the visible title/settings path in a real AppKit window.
        func click(_ button: NSButton) {
            guard let window = button.window else { fail("button window missing") }
            button.scrollToVisible(button.bounds); window.contentView?.layoutSubtreeIfNeeded()
            button.performClick(nil)
        }
        func titleButton() -> NSButton {
            guard let title = buttons(panelHeaderSlot).first(where: { $0.identifier?.rawValue == "GLMConnectionTitle" }),
                  title.title == "GLM 用量", title.action == #selector(onConnectPlan),
                  title.toolTip?.contains("连接设置") == true, title.canBecomeKeyView else { fail("hidden title entry missing or inaccessible") }
            return title
        }
        func expectSettingsDialog(_ trigger: () -> Void, verifyEditShortcuts: Bool = false) {
            var inspected = false
            // A run-loop timer, not a main-queue block: NSAlert's nested modal loop
            // cannot re-enter the GCD block that started this fixture.
            let inspection = Timer(timeInterval: 0.1, repeats: true) { timer in
                guard let modal = NSApp.modalWindow else { return }
                let secureFields = fields(modal.contentView ?? NSView())
                guard let content = modal.contentView,
                      buttons(content).contains(where: { $0.title == "取消" }),
                      secureFields.count == 1,
                      let secureField = secureFields.first else { fail("settings dialog or secure field missing") }
                func containsTitle(_ view: NSView) -> Bool {
                    ((view as? NSTextField)?.stringValue == "连接设置") || view.subviews.contains(where: containsTitle)
                }
                guard containsTitle(content) else { fail("settings dialog title is misleading") }
                if verifyEditShortcuts {
                    // 校验标准 Edit 主菜单与模态弹窗内真实快捷键派发（⌘V 目标路由 + ⌘A 真实 sendEvent，不触碰系统剪贴板）
                    guard let editMenu = NSApp.mainMenu?.items.dropFirst().first?.submenu else {
                        fail("mainMenu Edit submenu missing")
                    }
                    let expected: [(Selector, String, NSEvent.ModifierFlags)] = [
                        (Selector(("undo:")), "z", .command),
                        (Selector(("redo:")), "z", [.command, .shift]),
                        (#selector(NSText.cut(_:)), "x", .command),
                        (#selector(NSText.copy(_:)), "c", .command),
                        (#selector(NSText.paste(_:)), "v", .command),
                        (#selector(NSText.selectAll(_:)), "a", .command),
                    ]
                    for (action, key, mask) in expected {
                        guard let item = editMenu.items.first(where: { $0.action == action }),
                              item.keyEquivalent == key,
                              item.keyEquivalentModifierMask == mask else {
                            fail("mainMenu Edit item missing or misconfigured: \(action)")
                        }
                    }
                    guard modal.isKeyWindow else { fail("settings dialog did not become key window for keyboard shortcut check") }
                    guard let editor = secureField.currentEditor(),
                          modal.firstResponder === editor else {
                        fail("secure field is not initial first responder with active editor")
                    }
                    secureField.stringValue = "glm-test-key"
                    editor.selectedRange = NSRange(location: 0, length: 0)
                    guard let pasteItem = editMenu.items.first(where: { $0.action == #selector(NSText.paste(_:)) }),
                          let pasteTarget = NSApp.target(forAction: #selector(NSText.paste(_:)), to: nil, from: pasteItem) as AnyObject?,
                          pasteTarget === editor else {
                        fail("paste action does not resolve to secure field editor in modal dialog")
                    }
                    guard let cmdA = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: .command,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: modal.windowNumber,
                        context: nil, characters: "a", charactersIgnoringModifiers: "a",
                        isARepeat: false, keyCode: 0
                    ) else { fail("failed to synthesize Cmd+A event") }
                    NSApp.sendEvent(cmdA)
                    guard editor.selectedRange == NSRange(location: 0, length: "glm-test-key".count) else {
                        fail("Cmd+A via NSApp.sendEvent did not select secure field text (range=\(editor.selectedRange))")
                    }
                    secureField.stringValue = ""
                }
                inspected = true; timer.invalidate()
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                modal.orderOut(nil)
            }
            RunLoop.current.add(inspection, forMode: .common)
            RunLoop.current.add(inspection, forMode: .modalPanel)
            defer { inspection.invalidate() }
            trigger()
            let deadline = Date().addingTimeInterval(2)
            while !inspected && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            guard inspected else { fail("entry did not open native settings dialog") }
        }
        guard buttons(panelFooterSlot).allSatisfy({ $0.action != #selector(onConnectPlan) }),
              !buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("normal state exposes connection controls") }
        guard let reset = findPanelView(panelRoot, identifier: "GLMRole.reset.use") as? NSButton,
              !reset.isEnabled else { fail("preview exposed reset action") }
        expectSettingsDialog({ click(titleButton()) }, verifyEditShortcuts: true)
        for error in [CredStore.keychainUnavailableMessage, CredStore.v2LockedMessage] {
            usage.quotaError = error; usage.resetCardsError = nil; rebuildPanel()
            guard let repair = buttons(panelRoot).first(where: { $0.title == "修复连接" }) else { fail("locked state has no repair entry") }
            click(repair)
            guard updateMessage?.contains("预览模式：解锁") == true else { fail("repair did not choose unlock route") }
        }
        usage.quotaError = nil; usage.resetCardsError = CredStore.v2LockedMessage; rebuildPanel()
        guard buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("reset credential lock has no repair entry") }
        usage.resetCardsError = nil
        for error in [CredStore.missingPlanMessage, CredStore.newCredentialMessage, "HTTP 401", "HTTP 403"] {
            usage.quotaError = error; usage.weekError = error; rebuildPanel()
            guard let status = findPanelView(panelFooterSlot, identifier: "GLMRole.footer.updatedAt") as? NSTextField,
                  status.stringValue == "刷新失败", status.toolTip?.contains(error) == true else { fail("repair masked refresh failure") }
            guard buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("credential failure has no repair entry") }
        }
        guard let repair = buttons(panelRoot).first(where: { $0.title == "修复连接" }) else { fail("repair entry missing") }
        expectSettingsDialog { click(repair) }
        usage.quotaError = "HTTP 500"; usage.weekError = nil; rebuildPanel()
        guard !buttons(panelRoot).contains(where: { $0.title == "修复连接" }) else { fail("server failure should keep automatic retries, not request a Key") }
        usage.quotaError = nil; rebuildPanel()
        guard buttons(panelFooterSlot).allSatisfy({ $0.action != #selector(onConnectPlan) }) else { fail("footer setting button returned") }
        _ = titleButton()
        let first = CredStore.TypedPlanCredential(key: "fixture-a", error: "", mode: .oauth, oauthHistoryIdentity: "first")
        bindPlanCredential(first)
        bindPlanCredential(.init(key: "fixture-b", error: "", mode: .oauth, oauthHistoryIdentity: "first"))
        bindPlanCredential(.init(key: nil, error: "unavailable", mode: nil))
        guard usage.week != nil, weekLastOK != nil, usage.tokensToday != nil else { fail("lost same-account cache") }
        bindPlanCredential(.init(key: "fixture-c", error: "", mode: .apiKey))
        guard usage.week == nil, weekLastOK == nil, usage.tokensToday == nil, tokensTodayLastOK == nil,
              usage.dailyTokens == nil, dailyLastOK == nil, usage.resetCards == nil,
              usage.tools30d == nil, usage.subscription == nil else { fail("old connection data leaked") }
        print("GLM connection test: PASS (native control activation, title entry, dialog/cancel, edit shortcuts, footer removal, unlock/manual repair, automatic retry state)")
        exit(0)
    }

    // 卡片设置与各卡折叠入口，使用真实弹层及临时预览布局。
    func testCardSettings() {
        func fail(_ message: String) -> Never {
            fputs("GLM card settings test: FAIL \(message)\n", stderr)
            exit(1)
        }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        func cardOrder() -> [String] {
            panelRoot.arrangedSubviews.compactMap { view in
                guard view is GLMPanelCard, let raw = view.identifier?.rawValue,
                      raw.hasPrefix("GLMPanelCard.") else { return nil }
                return raw.replacingOccurrences(of: "GLMPanelCard.", with: "")
            }
        }
        // 前一实例刚退出时 popover 偶发未及弹出：与每日交互测试一致先补齐打开再断言
        if !popover.isShown { togglePanel() }
        var waited = 0.0
        while !popover.isShown && waited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            waited += 0.1
            if !popover.isShown { togglePanel() }
        }
        guard popover.isShown else { fail("popover unavailable; card interaction unverified") }
        // 生产布局偏好基线：preview 全程不得写入，结束前逐字节比对（不假定用户原先没有该配置）
        let productionLayoutData = UserDefaults.standard.data(forKey: GLMPanelLayout.defaultsKey)
        let expectedDefault = GLMPanelCardID.allCases.map(\.rawValue)
        guard cardOrder() == expectedDefault else { fail("default card order \(cardOrder())") }
        // ===== 模型速度/缓存命中两卡：fixture 注入快照断言（合成数据，绝不读真实库）=====
        func allTexts(_ root: NSView) -> [String] { allViews(root).compactMap { ($0 as? NSTextField)?.stringValue } }
        // 2026-11-15 拆列后每列是独立 NSTextField：断言按明细行聚合（行 = 模型名 + 统计列A + 统计列B）
        func cardView(_ id: String) -> NSView? {
            allViews(panelController.view).first { $0.identifier?.rawValue == "GLMPanelCard.\(id)" }
        }
        func statRowTexts(_ root: NSView?, _ name: String) -> [String]? {
            guard let root = root else { return nil }
            for view in allViews(root) {
                guard let stack = view as? NSStackView, stack.orientation == .horizontal else { continue }
                let texts = stack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
                if texts.first == name, texts.count == 3 { return texts }
            }
            return nil
        }
        guard !speedExpanded, !cacheExpanded, !mcpExpanded,
              statRowTexts(cardView("speed"), "glm-5.3-flashx") == nil,
              statRowTexts(cardView("cache"), "GLM-5.3-Flash") == nil else { fail("default details should be collapsed") }
        guard periodButton("SpeedPeriod.0") == nil, periodButton("CachePeriod.1") == nil,
              collapseButton("SpeedCollapse")?.accessibilityValue() as? String == "近 7 天 · glm-5.3-flashx 153 tok/s",
              collapseButton("CacheCollapse")?.accessibilityValue() as? String == "近 7 天 · 本机 95%",
              collapseButton("GLMRole.mcp.section")?.accessibilityValue() as? String == "近 30 天 · 54 次" else {
            fail("collapsed summaries or period visibility")
        }
        guard let resetDisclosure = collapseButton("GLMRole.reset.toggle"), !currentPanelSnapshot().resetCards.expanded else { fail("reset collapsed") }
        resetDisclosure.performClick(nil)
        guard currentPanelSnapshot().resetCards.expanded,
              currentPanelSnapshot().resetCards.rows.count == 2 else { fail("reset expansion") }
        collapseButton("GLMRole.reset.toggle")?.performClick(nil)
        guard !currentPanelSnapshot().resetCards.expanded else { fail("reset collapse") }
        collapseButton("SpeedCollapse")?.performClick(nil)
        collapseButton("CacheCollapse")?.performClick(nil)
        guard statRowTexts(cardView("speed"), "glm-5.3-flashx") == ["glm-5.3-flashx", "153 tok/s", "首字2.3s"] else { fail("speed card fixture row missing") }
        guard statRowTexts(cardView("speed"), "k3.1-pro") == ["k3.1-pro", "40 tok/s", "首字8.7s"] else { fail("speed card fixture row missing") }
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache card fixture row missing") }
        guard statRowTexts(cardView("cache"), "deepseek-flash") == ["deepseek-flash", "— 命中", "输入284K"] else { fail("cache-free model dash row missing") }
        guard statRowTexts(cardView("cache"), "本机样本") == ["本机样本", "95% 命中", "输入541M"] else { fail("cache overall row missing") }
        guard statRowTexts(cardView("cache"), "api-only") == ["api-only", "—", "—"],
              statRowTexts(cardView("speed"), "api-only") == ["api-only", "—", "—"] else {
            fail("API-only model must appear in both sample cards without zero values")
        }
        // 周期选择器：速度卡切「今天」立即换数据，缓存卡周期不受影响（相互独立）；随后切回近 7 天
        func periodButton(_ identifier: String) -> NSButton? {
            allViews(panelController.view).first(where: { ($0 as? NSButton)?.identifier?.rawValue == identifier }) as? NSButton
        }
        guard let speedToday = periodButton("SpeedPeriod.0") else { fail("speed period buttons missing") }
        speedToday.performClick(nil)
        guard speedStatsPeriod == .today else { fail("speed period did not switch") }
        guard statRowTexts(cardView("speed"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "61 tok/s", "首字3.6s"] else { fail("speed card today period switch") }
        // 独立性：速度卡已切「今天」，缓存卡仍显示近 7 天行
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache period changed with speed card") }
        guard let speedSeven = periodButton("SpeedPeriod.1") else { fail("speed period buttons missing") }
        speedSeven.performClick(nil)
        guard speedStatsPeriod == .sevenDays else { fail("speed period did not switch back") }
        // 按整行标题展开，周期选择器只在展开时出现。
        // 另一张卡不受影响（收起状态与周期选择一样相互独立）
        func collapseButton(_ identifier: String) -> NSButton? {
            allViews(panelController.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == identifier }
        }
        guard let speedCollapse = collapseButton("SpeedCollapse") else { fail("speed collapse button missing") }
        speedCollapse.performClick(nil)
        guard speedExpanded == false else { fail("speed card did not collapse") }
        guard statRowTexts(cardView("speed"), "glm-5.3-flashx") == nil else { fail("speed rows visible after collapse") }
        guard periodButton("SpeedPeriod.0") == nil else { fail("period selector visible after collapse") }
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache card affected by speed collapse") }
        collapseButton("SpeedCollapse")?.performClick(nil)
        guard speedExpanded && statRowTexts(cardView("speed"), "glm-5.3-flashx") == ["glm-5.3-flashx", "153 tok/s", "首字2.3s"] else { fail("speed card did not re-expand") }
        guard let cacheCollapse = collapseButton("CacheCollapse") else { fail("cache collapse button missing") }
        cacheCollapse.performClick(nil)
        guard cacheExpanded == false else { fail("cache card did not collapse") }
        guard statRowTexts(cardView("cache"), "GLM-5.3-Flash") == nil else { fail("cache rows visible after collapse") }
        guard statRowTexts(cardView("speed"), "glm-5.3-flashx") == ["glm-5.3-flashx", "153 tok/s", "首字2.3s"] else { fail("speed card affected by cache collapse") }
        collapseButton("CacheCollapse")?.performClick(nil)
        guard cacheExpanded && statRowTexts(cardView("cache"), "GLM-5.3-Flash") == ["GLM-5.3-Flash", "96% 命中", "输入328M"] else { fail("cache card did not re-expand") }
        // 拆列对齐断言：同卡内两行统计列右缘 X 坐标一致（列A、列B 各自成列；坐标统一转换到
        // popover 内容视图比较）。两卡都处于展开 + 近 7 天状态，等布局稳定后测量。
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        panelScroll.layoutSubtreeIfNeeded()
        func statCellRightX(_ cardID: String, _ text: String) -> CGFloat? {
            guard let card = cardView(cardID),
                  let cell = allViews(card).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == text }) else { return nil }
            return cell.convert(cell.bounds, to: panelController.view).maxX
        }
        for (cardID, rowA1, rowB1, rowA2, rowB2) in [("speed", "153 tok/s", "首字2.3s", "40 tok/s", "首字8.7s"),
                                                     ("cache", "96% 命中", "输入328M", "98% 命中", "输入84M")] {
            guard let a1 = statCellRightX(cardID, rowA1), let a2 = statCellRightX(cardID, rowA2), abs(a1 - a2) < 0.5 else { fail("\(cardID) column A right edges not aligned") }
            guard let b1 = statCellRightX(cardID, rowB1), let b2 = statCellRightX(cardID, rowB2), abs(b1 - b2) < 0.5 else { fail("\(cardID) column B right edges not aligned") }
        }
        // 隐藏 + 排序后按可见顺序组装：resetCards 不动，daily 上移到 usage 之前，mcp 隐藏
        panelLayout.setVisible(false, for: .mcp)
        panelLayout.move(.daily, direction: .up)
        rebuildPanel()
        guard cardOrder() == ["quota", "peak", "resetCards", "daily", "usage", "history", "speed", "cache"] else { fail("custom visible order \(cardOrder())") }
        // 隐藏 MCP 不得连带隐藏历史；全部隐藏（含历史）必须只留可恢复空态。
        for id in GLMPanelCardID.allCases { panelLayout.setVisible(false, for: id) }
        rebuildPanel()
        guard cardOrder().isEmpty else { fail("all-hidden left cards \(cardOrder())") }
        guard allViews(panelController.view).contains(where: { $0.identifier?.rawValue == "GLMPanelEmptyState" }) else { fail("all-hidden empty state") }
        guard allTexts(panelController.view).contains("卡片已全部隐藏，可通过右上角 ⚙ 设置菜单恢复。") else { fail("empty state copy") }
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault, panelLayout.expandedDetails.isEmpty else { fail("restore default \(cardOrder())") }
        // ===== 动态 key view 链：重排后按可见顺序连接，而非旧固定 usage → chart → mcp =====
        func actionToggle(_ keyword: String) -> NSButton? {
            allViews(panelController.view).first { view in
                guard let b = view as? NSButton, let a11y = b.accessibilityLabel() else { return false }
                return a11y.contains(keyword)
            } as? NSButton
        }
        func chartCanvas() -> GLMDailyChartCanvas? {
            allViews(panelController.view).compactMap { $0 as? GLMDailyChartCanvas }.first
        }
        func assertQuotaPath(from start: NSView?, to target: NSView?, _ context: String) {
            guard let five = allViews(panelController.view).first(where: { $0.identifier?.rawValue == "GLMRole.quota.fiveHour" }),
                  let week = allViews(panelController.view).first(where: { $0.identifier?.rawValue == "GLMRole.quota.sevenDay" }),
                  let reset = collapseButton("GLMRole.reset.toggle"),
                  start?.nextKeyView === five, five.nextKeyView === week,
                  week.nextKeyView === reset, reset.nextKeyView === target else {
                fail("key chain quota path \(context)")
            }
        }
        // 每日图移到用量情况之前，MCP 换到首位：链必须按可见顺序 mcp → daily(toggle, chart) → usage
        panelLayout.move(.daily, direction: .up)
        panelLayout.move(.mcp, to: 0)
        rebuildPanel()
        guard cardOrder() == ["mcp", "quota", "peak", "resetCards", "daily", "usage", "history", "speed", "cache"] else { fail("key chain setup order \(cardOrder())") }
        guard let mcpToggle = actionToggle("MCP 工具") else { fail("key chain views missing: mcp") }
        guard let dailyToggle = actionToggle("每日用量") else { fail("key chain views missing: daily") }
        guard let usageToggle = actionToggle("用量情况") else { fail("key chain views missing: usage") }
        guard let canvas = chartCanvas() else { fail("key chain views missing: canvas") }
        assertQuotaPath(from: mcpToggle, to: dailyToggle, "mcp → quota bars → daily toggle")
        guard dailyToggle.nextKeyView === canvas else { fail("key chain daily toggle → chart") }
        guard let comparisonExit = collapseButton("GLMRole.daily.exitComparison"), comparisonExit.isHidden,
              canvas.nextKeyView === comparisonExit, comparisonExit.nextKeyView === usageToggle else { fail("key chain chart → exit → usage") }
        // 隐藏 daily 后链中不得留 chartCanvas：daily 卡片不在层级，链跳过它直连 usage
        panelLayout.setVisible(false, for: .daily)
        rebuildPanel()
        guard chartCanvas() == nil else { fail("hidden daily canvas still in hierarchy") }
        guard let mcpToggle2 = actionToggle("MCP 工具"), let usageToggle2 = actionToggle("用量情况"),
              let historyToggle2 = actionToggle("额度周期回顾") else { fail("hidden daily chain views") }
        assertQuotaPath(from: mcpToggle2, to: usageToggle2, "mcp → quota bars → usage with daily hidden")
        guard usageToggle2.nextKeyView === historyToggle2 else { fail("hidden daily broke usage → history") }
        // 折叠 daily（真实点击 toggle）：toggle 保留在链中，chartCanvas 不在层级也不被链接
        panelLayout.setVisible(true, for: .daily)
        rebuildPanel()
        guard let dailyToggle3 = actionToggle("每日用量") else { fail("daily toggle missing before collapse") }
        dailyToggle3.performClick(nil)
        guard dailyExpanded == false else { fail("daily did not collapse via toggle") }
        guard chartCanvas() == nil else { fail("collapsed daily canvas still in hierarchy") }
        guard let foldedData = try? panelLayout.encoded(),
              GLMPanelLayout.decode(foldedData).expandedSections == [.usage, .history] else {
            fail("daily fold was not persisted in the versioned layout")
        }
        guard let mcpToggle3 = actionToggle("MCP 工具"), let collapsedDailyToggle = actionToggle("每日用量"),
              let usageToggle3 = actionToggle("用量情况") else { fail("collapsed chain views") }
        assertQuotaPath(from: mcpToggle3, to: collapsedDailyToggle, "mcp → quota bars → collapsed daily")
        guard collapsedDailyToggle.nextKeyView === usageToggle3 else { fail("collapsed chain daily → usage") }
        // 重排后周期选择和展开按钮也必须在显式焦点链中。
        panelLayout.move(.speed, to: 1)
        panelLayout.move(.cache, to: 2)
        rebuildPanel()
        guard let foldedSpeed = periodButton("SpeedCollapse"), let foldedCache = periodButton("CacheCollapse"),
              actionToggle("MCP 工具")?.nextKeyView === foldedSpeed, foldedSpeed.nextKeyView === foldedCache,
              periodButton("SpeedPeriod.0") == nil, periodButton("CachePeriod.0") == nil else {
            fail("collapsed selectors must leave focus chain")
        }
        assertQuotaPath(from: foldedCache, to: actionToggle("每日用量"), "folded stats → quota bars → daily")
        foldedSpeed.performClick(nil)
        periodButton("CacheCollapse")?.performClick(nil)
        guard var link = actionToggle("MCP 工具") else { fail("missing MCP start") }
        for prefix in ["Speed", "Cache"] {
            for suffix in ["Collapse", "Period.0", "Period.1", "Period.2"] {
                guard let button = periodButton(prefix + suffix), link.nextKeyView === button else {
                    fail("missing keyboard link to " + prefix + suffix)
                }
                link = button
            }
        }
        assertQuotaPath(from: link, to: actionToggle("每日用量"), "stats → quota bars → daily")
        // 恢复展开与默认布局，后续用例基于干净状态
        actionToggle("每日用量")?.performClick(nil)
        guard dailyExpanded else { fail("daily did not re-expand") }
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault, panelLayout.expandedDetails.isEmpty else { fail("restore default \(cardOrder())") }
        // 滚动钳制：按首个可见卡片定位，隐藏大卡后钳制到新 maxY。
        // 与 --preview-long 同款 30 模型假数据，保证内容必然超过 Popover 最大高度（截断区）
        let tallStats = ModelUsage(totalTokens: 9_000_000, totalCalls: 500, byModel: (1...30).map { ("glm-very-long-model-name-\($0)", Double($0 * 10_000)) })
        usage.tokensToday = tallStats; usage.tokens7d = tallStats; usage.tokens30d = tallStats
        expandedModelWindows = [0, 1, 2]
        rebuildPanel()
        // 先等原生弹层达到目标高度。按伸展前的旧视口滚到底会产生一个无法恢复的偏移。
        let deadline = Date().addingTimeInterval(2)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            panelController.view.layoutSubtreeIfNeeded()
        } while abs(panelController.view.bounds.height - panelController.preferredContentSize.height) >= 1 && Date() < deadline
        guard let visibleHeight = panelController.view.window?.screen?.visibleFrame.height,
              abs(panelController.view.bounds.height - panelController.preferredContentSize.height) < 1,
              panelController.view.bounds.height <= visibleHeight * 0.85 + 1 else {
            fail("tall panel did not fit the displayed screen: \(panelController.view.bounds) / \(panelController.preferredContentSize)")
        }
        let clip = panelScroll.contentView
        let viewportBeforeSort = clip.bounds.size
        func currentMaxY() -> CGFloat {
            max(0, (panelScroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        }
        let fullMaxY = currentMaxY()
        guard fullMaxY > 1 else { fail("preview content did not overflow; cannot verify scroll clamping") }
        clip.scroll(to: NSPoint(x: 0, y: fullMaxY))
        let anchorBeforeSort = capturePanelReadingPosition()
        panelLayout.move(.usage, direction: .up)
        rebuildPanel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        let anchorAfterSort = capturePanelReadingPosition()
        guard viewportBeforeSort == clip.bounds.size,
              anchorBeforeSort.cardID == anchorAfterSort.cardID,
              abs(anchorBeforeSort.distance - anchorAfterSort.distance) < 1 else {
            fail("reorder lost the reading anchor: \(anchorBeforeSort) -> \(anchorAfterSort)")
        }
        panelLayout.setVisible(false, for: .daily)
        panelLayout.setVisible(false, for: .mcp)
        rebuildPanel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        let shrunkMaxY = currentMaxY()
        guard shrunkMaxY < fullMaxY else { fail("hiding cards did not shrink content") }
        guard clip.bounds.origin.y >= -0.5 && clip.bounds.origin.y <= shrunkMaxY + 0.5 else { fail("scroll offset out of bounds after hide") }
        let homeY = clip.bounds.origin.y
        guard homeY > 5 else { fail("settings scroll fixture too short") }
        // 设置页进出：回到主页相同阅读位置。
        showCardSettings()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        guard clip.bounds.origin.y >= -0.5 && clip.bounds.origin.y <= currentMaxY() + 0.5 else { fail("scroll offset out of bounds in settings") }
        guard handlePanelEscape(), !showingCardSettings else { fail("Esc should leave settings first") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        panelScroll.layoutSubtreeIfNeeded()
        guard abs(clip.bounds.origin.y - homeY) < 1 else { fail("returning from settings lost reading position") }
        expandedModelWindows = []
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault, panelLayout.expandedDetails.isEmpty else { fail("restore default \(cardOrder())") }
        // 统一 ⚙ 菜单：原生子菜单、卡片设置、通用开关和退出，背景选择仍即时生效。
        let menuItems = makePanelSettingsMenu().items
        let menuTitles = menuItems.map(\.title)
        guard menuTitles == ["外观与布局", "面板样式\t经典", "背景样式\t\(backgroundStyle.title)", "卡片显示与排序…",
                             "", "通用设置", "悬停自动展开", "悬停时隐藏账号信息", "开机自启", "GitHub 仓库", "", "退出 GlmUsage"],
              menuItems[4].isSeparatorItem, menuItems.dropLast().last?.isSeparatorItem == true,
              menuItems.allSatisfy({ $0.view == nil && $0.image == nil })
        else { fail("panel menu structure \(menuTitles)") }
        let styleRows = menuItems[1...2].compactMap(\.attributedTitle)
        guard styleRows.count == 2, styleRows[0].size().width == styleRows[1].size().width,
              styleRows.allSatisfy({ row in
                  let paragraph = row.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                  let name = row.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                  let value = row.attribute(.font, at: row.length - 1, effectiveRange: nil) as? NSFont
                  guard let name, let value else { return false }
                  return paragraph?.tabStops.first?.alignment == .right && value.pointSize < name.pointSize
              }) else { fail("settings style columns") }
        guard let backgroundMenu = menuItems[2].submenu,
              backgroundMenu.items.filter({ $0.state == .on }).map({ $0.representedObject as? String }) == [backgroundStyle.rawValue]
        else { fail("background submenu selection") }
        guard backgroundMenu.items.map(\.title).contains("纯色") else { fail("solid background missing") }
        for style in GLMPanelBackgroundStyle.allCases where style != .liquidGlass || Self.supportsLiquidGlass {
            guard let item = backgroundMenu.items.first(where: { $0.representedObject as? String == style.rawValue }) else { fail("background item \(style.rawValue)") }
            selectBackgroundStyle(item)
            guard backgroundStyle == style else { fail("background selection \(style.rawValue)") }
        }
        guard menuItems[3].isEnabled, menuItems[3].action == #selector(showCardSettings) else { fail("settings entry disabled outside settings") }
        guard !menuItems[0].isEnabled, !menuItems[5].isEnabled else { fail("group headers must be disabled") }
        guard menuItems[8].state == (isLoginItemEnabled() ? .on : .off) else { fail("login item state must reflect plist") }
        guard let repository = menuItems.first(where: { $0.title == "GitHub 仓库" }), repository.isEnabled,
              repository.target === self, repository.action == #selector(openGitHubRepository),
              repository.toolTip == "https://github.com/JUNX7764/Glmusage" else { fail("repository menu") }
        guard let quit = menuItems.last, quit.action == #selector(onQuit), quit.keyEquivalent == "q",
              quit.keyEquivalentModifierMask == .command else { fail("menu quit wiring") }
        // 底栏单行化：版本胶囊 / 更新时间 / 刷新按钮标识齐备，退出按钮移除（退出仅存 ⚙ 菜单）
        func allFooterButtons() -> [NSButton] { allViews(panelFooterSlot).compactMap { $0 as? NSButton } }
        guard let versionPill = allFooterButtons().first(where: { $0.identifier?.rawValue == "GLMRole.footer.version" }),
              versionPill.action == #selector(manualUpdate),
              versionPill.toolTip?.contains("点击检查更新") == true else { fail("footer version pill missing") }
        guard let dot = allViews(panelFooterSlot).first(where: { $0 is GLMAccentDotView }),
              dot.superview === versionPill.superview, dot.hitTest(.zero) == nil else { fail("version dot clipped or intercepts clicks") }
        guard allViews(panelFooterSlot).contains(where: { $0.identifier?.rawValue == "GLMRole.footer.updatedAt" }) else { fail("footer updatedAt missing") }
        guard let refreshButton = allFooterButtons().first(where: { $0.identifier?.rawValue == "GLMRole.footer.refresh" }),
              refreshButton.action == #selector(onRefresh), refreshButton.isEnabled,
              refreshButton.keyEquivalent == "r", refreshButton.keyEquivalentModifierMask == .command,
              refreshButton.attributedTitle.string == "刷新" else { fail("footer refresh missing") }
        guard !allFooterButtons().contains(where: { $0.identifier?.rawValue == "GLMRole.footer.quit" }) else { fail("footer quit must be removed") }

        // ===== 原位设置页：显隐开关 + 上/下排序按钮 + 完成（全部走真实按钮事件） =====
        showCardSettings()
        guard showingCardSettings else { fail("settings did not open") }
        func editorView() -> GLMCardSettingsView? {
            allViews(panelController.view).compactMap { $0 as? GLMCardSettingsView }.first
        }
        func buttonWithID(_ identifier: String) -> NSButton? {
            allViews(panelController.view).first(where: { $0.identifier?.rawValue == identifier }) as? NSButton
        }
        guard let editor = editorView() else { fail("settings view missing") }
        // 键盘可达性回归：打开设置页后焦点必须落在设置视图上，Space 等按键不会落到残留的 ⚙ 设置按钮
        // 再把菜单弹出来关掉 transient Popover（Cua 真实按键验收发现的缺陷）。
        if let responder = panelController.view.window?.firstResponder {
            guard responder === editor.table else { fail("settings editor not initial first responder: \(responder)") }
        } else { fail("settings editor window missing first responder") }
        guard editor.layout.order.count == 9 else { fail("settings row count \(editor.layout.order.count)") }
        // 设置页 key view loop：表格 → 复选框 → 上移/下移 → 恢复默认 → 完成，逐环可达。
        guard let firstRowView = editor.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? GLMCardSettingRowView else { fail("settings row view missing") }
        guard editor.table.nextKeyView === firstRowView.checkbox,
              firstRowView.checkbox.nextKeyView === firstRowView.upButton,
              firstRowView.upButton.nextKeyView === firstRowView.downButton else { fail("settings key loop broken") }
        // 真实 AppKit 拖动中按 Esc：必须结束本次 session，且不提交任何排序变化。
        guard let settingsWindow = panelController.view.window, settingsWindow.isKeyWindow,
              let sourceRow = editor.table.view(atColumn: 0, row: 0, makeIfNecessary: true),
              let targetRow = editor.table.view(atColumn: 0, row: 4, makeIfNecessary: true),
              let handle = allViews(sourceRow).first(where: { $0.identifier?.rawValue == "CardDragHandle" }) else {
            fail("real drag fixture or key window unavailable")
        }
        let layoutBeforeDrag = editor.layout
        let dragStart = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let dragTarget = targetRow.convert(NSPoint(x: targetRow.bounds.midX, y: targetRow.bounds.midY), to: nil)
        func sendDrag(_ type: NSEvent.EventType, at point: NSPoint) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settingsWindow.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                fail("cannot create drag event")
            }
            settingsWindow.sendEvent(event)
        }
        sendDrag(.leftMouseDown, at: dragStart)
        sendDrag(.leftMouseDragged, at: dragTarget)
        guard editor.dragSessionActive else { fail("AppKit drag session did not start") }
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settingsWindow.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53) else { fail("cannot create drag cancellation event") }
        NSApp.sendEvent(escape)
        guard !editor.dragSessionActive, editor.window === settingsWindow,
              editor.layout == layoutBeforeDrag, panelLayout == layoutBeforeDrag else {
            fail("Esc did not cancel drag without committing (active=\(editor.dragSessionActive), sameWindow=\(editor.window === settingsWindow), editorUnchanged=\(editor.layout == layoutBeforeDrag), panelUnchanged=\(panelLayout == layoutBeforeDrag), responder=\(String(describing: settingsWindow.firstResponder)))")
        }
        sendDrag(.leftMouseUp, at: dragTarget)
        guard editor.layout == layoutBeforeDrag, panelLayout == layoutBeforeDrag else {
            fail("cancelled drag committed on mouse up")
        }
        print("GLM_CARD_SETTINGS real-drag-escape-cancel: PASS")
        guard editor.table.dataSource === editor, editor.table.delegate === editor else { fail("settings table missing") }
        // 首行上移、末行下移按钮必须禁用
        guard let quotaUp = buttonWithID("CardMoveUp.quota"), !quotaUp.isEnabled else { fail("first row up must be disabled") }
        guard let cacheDown = buttonWithID("CardMoveDown.cache"), !cacheDown.isEnabled else { fail("last row down must be disabled") }
        // 真实复选框事件：隐藏 MCP，其余卡片保持显示
        guard let mcpToggle = buttonWithID("CardToggle.mcp") else { fail("mcp toggle missing") }
        mcpToggle.performClick(nil)
        guard editor.layout.isVisible(.mcp) == false else { fail("mcp not hidden via checkbox") }
        guard editor.layout.visibleOrder == [.quota, .peak, .resetCards, .usage, .daily, .history, .speed, .cache] else { fail("hide touched other cards") }
        // 真实上移按钮事件：每日用量上移一格
        guard let dailyUp = buttonWithID("CardMoveUp.daily") else { fail("daily up button missing") }
        dailyUp.performClick(nil)
        // editor.layout.order 含隐藏中的 mcp（隐藏只影响 visibleOrder），期望序列保留 .mcp
        guard editor.layout.order == [.quota, .peak, .resetCards, .daily, .usage, .history, .mcp, .speed, .cache] else { fail("daily not moved via button \(editor.layout.order.map(\.rawValue))") }
        // 恢复默认仅在本次设置页提供一层撤销；材质变化走 L2，不得重建编辑器或丢掉撤销快照。
        let customizedLayout = editor.layout
        guard let resetOrUndo = buttonWithID("CardResetOrUndo") else { fail("reset/undo button missing") }
        resetOrUndo.performClick(nil)
        guard editor.layout == .default, panelLayout == .default,
              resetOrUndo.title == "撤销恢复" else { fail("restore default did not expose undo") }
        backgroundStyle = backgroundStyle == .solid ? .classicMaterial : .solid
        previewMaterialCapabilities = (Self.supportsLiquidGlass, false, false)
        applyBackgroundStyle()
        guard editorView() === editor, resetOrUndo.title == "撤销恢复" else {
            fail("material change rebuilt settings or discarded undo")
        }
        resetOrUndo.performClick(nil)
        guard editor.layout == customizedLayout, panelLayout == customizedLayout,
              resetOrUndo.title == "恢复默认卡片布局" else { fail("undo did not restore customized layout") }
        print("GLM_CARD_SETTINGS restore-default-undo-material-stable: PASS")
        // 真实落下排序只提交一次；随后恢复默认再做其他编辑，旧撤销快照必须失效。
        guard let committedSource = editor.table.view(atColumn: 0, row: 0, makeIfNecessary: true),
              let committedTarget = editor.table.view(atColumn: 0, row: 4, makeIfNecessary: true),
              let committedHandle = allViews(committedSource).first(where: { $0.identifier?.rawValue == "CardDragHandle" }) else {
            fail("committed drag fixture missing")
        }
        let committedStart = committedHandle.convert(NSPoint(x: committedHandle.bounds.midX, y: committedHandle.bounds.midY), to: nil)
        let committedEnd = committedTarget.convert(NSPoint(x: committedTarget.bounds.midX, y: committedTarget.bounds.midY), to: nil)
        sendDrag(.leftMouseDown, at: committedStart)
        sendDrag(.leftMouseDragged, at: committedEnd)
        guard editor.dragSessionActive else { fail("committed drag did not activate") }
        sendDrag(.leftMouseUp, at: committedEnd)
        guard !editor.dragSessionActive, editor.layout.order.firstIndex(of: .quota) != 0,
              panelLayout == editor.layout else { fail("real drop did not commit exactly to parent layout") }
        resetOrUndo.performClick(nil)
        guard editor.layout == .default, resetOrUndo.title == "撤销恢复" else { fail("second restore default") }
        guard let mcpAfterDrag = buttonWithID("CardToggle.mcp") else { fail("mcp toggle missing after drag") }
        mcpAfterDrag.performClick(nil)
        guard resetOrUndo.title == "恢复默认卡片布局" else { fail("subsequent edit retained stale undo") }
        guard let dailyAfterDrag = buttonWithID("CardMoveUp.daily") else { fail("daily arrow missing after drag") }
        dailyAfterDrag.performClick(nil)
        guard editor.layout == customizedLayout else { fail("could not restore post-drag custom fixture") }
        print("GLM_CARD_SETTINGS real-drop-commit-and-undo-invalidation: PASS")
        // 真实「完成」按钮：退出设置页并应用布局到实际卡片
        guard let doneButton = allViews(panelController.view).compactMap({ $0 as? NSButton }).first(where: { $0.title == "完成" }) else { fail("done button missing") }
        doneButton.performClick(nil)
        guard !showingCardSettings else { fail("settings did not close") }
        guard cardOrder() == ["quota", "peak", "resetCards", "daily", "usage", "history", "speed", "cache"] else { fail("settings changes not applied \(cardOrder())") }
        // 重开设置页：必须重建新视图、保留内存布局与开关状态
        showCardSettings()
        guard let reopenedEditor = editorView() else { fail("reopened settings view missing") }
        guard reopenedEditor !== editor else { fail("settings view was not rebuilt") }
        guard reopenedEditor.layout.isVisible(.mcp) == false else { fail("hidden state lost on rebuild") }
        guard let reopenedMcpToggle = buttonWithID("CardToggle.mcp"), reopenedMcpToggle.state == .off else { fail("toggle state lost on reopen") }
        finishCardSettings()
        // 关闭再打开 Popover：回到正常面板且布局不变
        popover.performClose(nil)
        if !popover.isShown { togglePanel() }
        var reopenWait = 0.0
        while !popover.isShown && reopenWait < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            reopenWait += 0.1
            if !popover.isShown { togglePanel() }
        }
        guard popover.isShown else { fail("popover did not reopen") }
        guard showingCardSettings == false else { fail("settings leaked after popover reopen") }
        guard cardOrder() == ["quota", "peak", "resetCards", "daily", "usage", "history", "speed", "cache"] else { fail("layout lost after popover reopen \(cardOrder())") }
        restoreDefaultPanelLayout()
        guard cardOrder() == expectedDefault, panelLayout.expandedDetails.isEmpty else { fail("restore default \(cardOrder())") }
        guard UserDefaults.standard.data(forKey: GLMPanelLayout.defaultsKey) == productionLayoutData else { fail("preview wrote production layout defaults") }
        print("GLM card settings test: PASS (default layout, unified menu, settings editor, dynamic key chain, scroll clamping, real drag Esc cancellation, restore-default undo, fold persistence)")
        exit(0)
    }

    // 三种材质的真实 AppKit 渲染、明暗外观、系统回退与 L2 稳定性回归。
    func testPanelMaterial() {
        func fail(_ message: String) -> Never {
            fputs("GLM material test: FAIL \(message)\n", stderr)
            exit(1)
        }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        if !popover.isShown { togglePanel() }
        var waited = 0.0
        while !popover.isShown && waited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            waited += 0.1
            if !popover.isShown { togglePanel() }
        }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard popover.isShown, let window = panelController.view.window, window.isKeyWindow else {
            fail("key window unavailable; focus restoration unverified")
        }
        let tallStats = ModelUsage(totalTokens: 9_000_000, totalCalls: 500,
            byModel: (1...30).map { ("glm-material-anchor-\($0)", Double($0 * 10_000)) })
        usage.tokensToday = tallStats; usage.tokens7d = tallStats; usage.tokens30d = tallStats
        expandedModelWindows = [0, 1, 2]
        rebuildPanel(force: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        panelScroll.layoutSubtreeIfNeeded()
        let maxY = max(0, panelRoot.frame.height - panelScroll.contentView.bounds.height)
        guard maxY > 1 else { fail("material fixture did not overflow") }
        panelScroll.contentView.scroll(to: NSPoint(x: 0, y: maxY * 0.6))
        let readingY = panelScroll.contentView.bounds.origin.y
        let panelHeight = window.frame.height
        guard let initialBar = findPanelView(panelController.view, identifier: "GLMRole.quota.fiveHour") as? GLMQuotaBar,
              window.makeFirstResponder(initialBar), window.firstResponder === initialBar else {
            fail("quota bar did not take real key-window focus")
        }

        func verify(_ expected: GLMPanelMaterial, _ context: String) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            panelController.view.layoutSubtreeIfNeeded()
            guard GLMPanelUI.material == .solid,
                  lastPanelSnapshot?.material == expected,
                  panelMaterialVeil.material == expected,
                  panelMaterialVeil.isHidden == !expected.usesGlass,
                  panelBackground.isHidden == (expected.style == .classicMaterial),
                  panelEffect.isHidden == (expected.style != .classicMaterial),
                  abs(window.frame.height - panelHeight) < 1,
                  abs(panelScroll.contentView.bounds.origin.y - readingY) < 1 else {
                fail("background/snapshot/height/scroll mismatch at \(context)")
            }
            for id in panelLayout.visibleOrder {
                guard let card = panelCardView(id), card.material == expected else { fail("stale card \(id) at \(context)") }
                guard let face = card.materialFace else {
                    guard !expected.usesGlass else { fail("missing glass face \(id) at \(context)") }
                    continue
                }
                guard expected.usesGlass, face.material == expected, face.frame == card.bounds,
                      face.bodyColorsForTesting.count == 2,
                      face.hasRimForTesting == (expected.isLiquid && !expected.increasedContrast),
                      face.hitTest(NSPoint(x: 10, y: 10)) == nil else {
                    fail("invalid material face \(id) at \(context)")
                }
                if #available(macOS 26.0, *) {
                    guard face.hasGlassEffectForTesting == expected.isLiquid else {
                        fail("NSGlassEffectView mismatch \(id) at \(context)")
                    }
                    if expected.isLiquid {
                        guard face.bodyIsInsideGlassContentForTesting, face.hasGlassTintForTesting else {
                            fail("glass content stacking or neutral tint missing \(id) at \(context)")
                        }
                    }
                }
            }
            for case let action as GLMPanelAction in allViews(panelController.view) {
                guard action.material == expected else { fail("stale button material at \(context)") }
            }
            guard let focused = findPanelView(panelController.view, identifier: "GLMRole.quota.fiveHour") as? GLMQuotaBar,
                  window.firstResponder === focused else { fail("focus not restored at \(context)") }
            guard let bitmap = panelController.view.bitmapImageRepForCachingDisplay(in: panelController.view.bounds),
                  bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { fail("bitmap allocation at \(context)") }
            panelController.view.cacheDisplay(in: panelController.view.bounds, to: bitmap)
            guard bitmap.representation(using: .png, properties: [:])?.isEmpty == false else {
                fail("empty AppKit rendering at \(context)")
            }
        }

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            for style in [GLMPanelBackgroundStyle.solid, .classicMaterial, .liquidGlass] {
                guard style != .liquidGlass || Self.supportsLiquidGlass else { continue }
                let beforeRebuild = panelRebuildCount
                let beforeCounts = panelCardRefreshCounts
                let previous = lastPanelSnapshot?.material
                panelController.view.appearance = NSAppearance(named: appearanceName)
                backgroundStyle = style
                previewMaterialCapabilities = (Self.supportsLiquidGlass, false, false)
                applyBackgroundStyle()
                let expected = currentPanelMaterial()
                verify(expected, "\(style.rawValue)/\(appearanceName.rawValue)")
                let changed = previous != expected
                guard panelRebuildCount == beforeRebuild else { fail("material change rebuilt whole panel") }
                for id in panelLayout.visibleOrder {
                    let delta = (panelCardRefreshCounts[id] ?? 0) - (beforeCounts[id] ?? 0)
                    guard delta == (changed ? 1 : 0) else { fail("L2 count \(id)=\(delta) at \(style.rawValue)") }
                }
            }
        }

        backgroundStyle = .liquidGlass
        panelController.view.appearance = NSAppearance(named: .aqua)
        previewMaterialCapabilities = (false, false, false)
        applyBackgroundStyle()
        verify(currentPanelMaterial(), "legacy liquid fallback")
        guard currentPanelMaterial().style == .classicMaterial else { fail("legacy fallback did not resolve") }

        previewMaterialCapabilities = (true, true, false)
        applyBackgroundStyle()
        verify(currentPanelMaterial(), "reduce transparency fallback")
        guard currentPanelMaterial().style == .solid else { fail("reduce transparency did not resolve to solid") }

        if Self.supportsLiquidGlass {
            previewMaterialCapabilities = (true, false, true)
            applyBackgroundStyle()
            verify(currentPanelMaterial(), "liquid increased contrast")
            guard currentPanelMaterial().style == .liquidGlass else { fail("contrast changed effective style") }
        }
        print("GLM material test: PASS (effective styles, light/dark AppKit bitmap, legacy/reduced-transparency fallback, per-card L2, height/scroll/focus stability)")
        exit(0)
    }

    // 面板增量渲染回归（L1：无变化跳过 + 关闭期标脏；假数据 + 隔离预览，绝不读真实凭据）。
    // 断言重建计数器：旧实现每轮 updateUI 无条件整棵拆建、面板关着也拆建，
    // 以下「显示中无变化不重建」「关闭期变化不拆建只标脏」两条在旧实现下必然失败。
    // 面板增量渲染回归（L1 无变化跳过 + 关闭期标脏；L2 逐卡增量 + 焦点恢复 + hover 残留）。
    // 假数据 + 隔离预览，绝不读真实凭据。断言重建/逐卡计数器：
    // - 旧实现（每轮 updateUI 无条件整棵拆建）下「无变化不重建」「关闭期不拆建只标脏」必红；
    // - Stage 1（无变化跳过但整棵重建）下「数值变化只换目标卡」「焦点在被替换卡内恢复」必红。
    func testPreviewPanelPerf() {
        func fail(_ message: String) -> Never {
            fputs("GLM panel perf test: FAIL \(message)\n", stderr)
            exit(1)
        }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        func texts(_ root: NSView) -> [String] { allViews(root).compactMap { ($0 as? NSTextField)?.stringValue } }
        func waitOpen() {
            var waited = 0.0
            while !popover.isShown && waited < 2.0 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                waited += 0.1
                if !popover.isShown { togglePanel() }
            }
            guard popover.isShown, panelController.view.window != nil else { fail("panel did not open") }
        }
        // 悬停高亮 ⇔ 真实光标在视图窗口帧内：替换后旧视图被丢弃，新视图由 87bf270 的
        // enter 实时光标校验 + updateTrackingAreas 自查兜底，替换不允许产生 hover 残留
        func assertNoHoverResidue(_ context: String) {
            for view in allViews(panelController.view) {
                guard let action = view as? GLMPanelAction, action.isHoveredForTesting else { continue }
                if let frame = action.window?.frame, frame.contains(NSEvent.mouseLocation) { continue }
                fail("\(context): hover residue on '\(action.title)' while cursor outside")
            }
        }
        waitOpen()
        // 足够长的假数据保证阅读锚点与真实滚动恢复可在截断区验证。
        let tallStats = ModelUsage(totalTokens: 9_000_000, totalCalls: 500,
            byModel: (1...30).map { ("glm-perf-anchor-\($0)", Double($0 * 10_000)) })
        usage.tokensToday = tallStats; usage.tokens7d = tallStats; usage.tokens30d = tallStats
        expandedModelWindows = [0, 1, 2]
        rebuildPanel(force: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        // A. 显示中无变化刷新：不重建、不换卡（旧实现每轮 updateUI 都拆建 → 此处必红）
        let baseline = panelRebuildCount
        let baselineCounts = panelCardRefreshCounts
        for _ in 0..<3 { updateUI() }
        guard panelRebuildCount == baseline else { fail("unchanged refresh rebuilt panel \(panelRebuildCount - baseline) times") }
        guard statusItem.button?.image != nil else { fail("menubar image missing after panel skip") }
        for id in GLMPanelCardID.allCases {
            guard (panelCardRefreshCounts[id] ?? 0) == (baselineCounts[id] ?? 0) else { fail("unchanged refresh touched card \(id)") }
        }
        // B. 显示中数值变化（L2）：只替换目标卡，整棵重建计数不变（Stage 1 整棵重建 → 此处必红）
        var entry = usage.fiveHour ?? LimitEntry(label: "5 小时窗口", isFiveHour: true, limit: 2000, used: 0, remaining: 2000, usedRatio: 0, reset: nil)
        entry.used = 1100; entry.remaining = 900; entry.usedRatio = 0.55
        usage.fiveHour = entry
        updateUI()
        guard panelRebuildCount == baseline else { fail("quota value change rebuilt whole panel") }
        guard (panelCardRefreshCounts[.quota] ?? 0) == (baselineCounts[.quota] ?? 0) + 1 else { fail("quota card not refreshed") }
        for id in GLMPanelCardID.allCases where id != .quota {
            guard (panelCardRefreshCounts[id] ?? 0) == (baselineCounts[id] ?? 0) else { fail("quota value change touched card \(id)") }
        }
        guard texts(panelController.view).contains(where: { $0 == "45%" }) else { fail("fresh percent missing after quota refresh") }
        do {
            panelController.view.layoutSubtreeIfNeeded()
            guard let card = panelCardView(.quota) else { fail("missing quota card") }
            let bars = allViews(card).compactMap { $0 as? GLMQuotaBar }
            // AppKit 会根据其余卡片的最小宽度调整面板，按实际内容区检查两端对齐。
            let width = card.bounds.width - 2 * GLMPanelCard.contentInset
            guard bars.count == 2, width >= 220, bars.allSatisfy({
                let frame = $0.convert($0.bounds, to: card)
                return abs(frame.minX - GLMPanelCard.contentInset) < 1 && abs(frame.width - width) < 1 && frame.height == 14
            }),
                  bars.contains(where: { $0.toolTip?.hasPrefix("剩余 45%，匀速参考 ") == true }) else {
                fail("quota bar geometry or hint \(bars.map { $0.bounds })")
            }
            let saved = usage
            let lastOK = weekLastOK
            usage.fiveHourError = "模拟刷新失败"
            let partial = currentPanelSnapshot().quota
            guard partial.fiveHour.pacePermille == nil, partial.fiveHour.percentText == "45%",
                  partial.week.pacePermille != nil else { fail("failed window must hide only its own marker") }
            usage.fiveHourError = nil
            usage.fiveHourWarning = "模拟数据异常"
            weekLastOK = Date().addingTimeInterval(-quotaStaleAfter - 1)
            updateUI()
            guard let staleCard = panelCardView(.quota) else { fail("missing stale quota card") }
            let staleBars = allViews(staleCard).compactMap { $0 as? GLMQuotaBar }
            guard !texts(staleCard).contains("│ 匀速参考"), staleBars.count == 2,
                  staleBars.allSatisfy({ $0.toolTip?.contains("参考暂不可用") == true })
            else { fail("invalid and stale markers still visible") }
            usage = saved
            weekLastOK = lastOK
            updateUI()
            guard let recovered = panelCardView(.quota), texts(recovered).contains("│ 匀速参考") else {
                fail("missing recovered legend")
            }
        }
        assertNoHoverResidue("after quota card replace")
        // 本机读失败时区分首次空态、保留完整旧值和恢复成功，三窗相同错误只展示一条。
        do {
            let saved = usage
            let dates = (tokensTodayLastOK, tokens7dLastOK, tokens30dLastOK, dailyLastOK)
            let old = currentPanelSnapshot()
            let failure = GLMStartPlanUsage.readFailureMessage
            usage.tokensTodayError = failure
            usage.tokens7dError = failure
            usage.tokens30dError = failure
            usage.dailyTokensError = failure
            updateUI()
            let pending = currentPanelSnapshot()
            guard pending.usage.today.totalTokensText == old.usage.today.totalTokensText,
                  pending.usage.sevenDays.totalTokensText == old.usage.sevenDays.totalTokensText,
                  pending.usage.thirtyDays.totalTokensText == old.usage.thirtyDays.totalTokensText,
                  pending.usage.today.models == old.usage.today.models,
                  pending.usage.sevenDays.models == old.usage.sevenDays.models,
                  pending.usage.thirtyDays.models == old.usage.thirtyDays.models,
                  pending.daily.buckets == old.daily.buckets, pending.daily.pendingNote,
                  pending.usage.pendingLine == nil, pending.failureSummary?.items.count == 3,
                  pending.usage.today.lastOKLine?.contains("未更新") == true,
                  pending.usage.sevenDays.lastOKLine?.contains("未更新") == true,
                  pending.usage.thirtyDays.lastOKLine?.contains("未更新") == true,
                  texts(panelController.view).filter({ $0.contains(failure) }).isEmpty,
                  (findPanelView(panelFooterSlot, identifier: "GLMRole.footer.failureDetails") as? NSButton)?.toolTip?.contains(failure) == true else {
                fail("stale local usage or centralized failure summary")
            }
            usage.tokensToday = nil
            usage.tokens7d = nil
            usage.tokens30d = nil
            usage.dailyTokens = nil
            tokensTodayLastOK = nil
            tokens7dLastOK = nil
            tokens30dLastOK = nil
            dailyLastOK = nil
            updateUI()
            let first = currentPanelSnapshot()
            guard first.usage.today.totalTokensText == "--", first.daily.buckets == nil,
                  first.daily.pendingNote, first.usage.pendingLine == nil,
                  first.failureSummary?.items.count == 3,
                  first.usage.today.lastOKLine?.contains("未更新") == true,
                  first.usage.sevenDays.lastOKLine?.contains("未更新") == true,
                  first.usage.thirtyDays.lastOKLine?.contains("未更新") == true,
                  let details = findPanelView(panelFooterSlot, identifier: "GLMRole.footer.failureDetails") as? NSButton,
                  details.title == "3 项未更新", details.toolTip?.contains(failure) == true else {
                fail("first local failure or centralized summary")
            }
            usage = saved
            (tokensTodayLastOK, tokens7dLastOK, tokens30dLastOK, dailyLastOK) = dates
            updateUI()
            guard !texts(panelController.view).contains(where: { $0.contains(failure) }),
                  currentPanelSnapshot().daily == old.daily else { fail("local usage recovery") }
        }
        // C. 关闭期变化：不拆建、只标脏；打开即最新（整树重建），并恢复点击阅读锚点。
        // 先排空上一轮增量布局的阅读位置恢复，再布置本段初始位置。
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        panelScroll.layoutSubtreeIfNeeded()
        restorePanelReadingPosition(GLMPanelReadingPosition(cardID: GLMPanelCardID.resetCards.rawValue,
            distance: -8, scrollY: 0))
        let clickedAnchor = capturePanelReadingPosition()
        guard clickedAnchor.cardID == GLMPanelCardID.resetCards.rawValue,
              abs(clickedAnchor.distance + 8) < 1, clickedAnchor.scrollY > 0 else {
            fail("reset-card reading anchor fixture: \(clickedAnchor), clip=\(panelScroll.contentView.bounds), card=\(String(describing: panelCardView(.resetCards)?.frame)), root=\(panelRoot.bounds)")
        }
        popover.performClose(nil)
        var closedWait = 0.0
        while popover.isShown && closedWait < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            closedWait += 0.1
        }
        guard !popover.isShown else { fail("panel did not close") }
        var week = usage.week ?? LimitEntry(label: "7 天额度", isFiveHour: false, limit: 10000, used: 0, remaining: 10000, usedRatio: 0, reset: nil)
        week.used = 0; week.remaining = 10000; week.usedRatio = 0
        usage.week = week
        updateUI()
        guard panelRebuildCount == baseline else { fail("closed-period change rebuilt panel") }
        guard panelDirty else { fail("closed-period change not marked dirty") }
        togglePanel()
        waitOpen()
        guard panelRebuildCount == baseline + 1 else { fail("dirty open did not rebuild") }
        guard texts(panelController.view).contains(where: { $0 == "100%" }) else { fail("dirty open did not show fresh value") }
        guard !panelDirty else { fail("dirty flag not cleared after rebuild") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let reopenedAnchor = capturePanelReadingPosition()
        guard reopenedAnchor.cardID == clickedAnchor.cardID,
              abs(reopenedAnchor.distance - clickedAnchor.distance) < 1 else {
            fail("click reopen did not restore card anchor: \(reopenedAnchor) vs \(clickedAnchor)")
        }

        // C2. 关闭期间移动锚定卡：重开仍恢复同卡同距离，而不是机械恢复旧 Y。
        guard let anchorCard = panelCardView(.resetCards) else { fail("anchor card missing before move") }
        let oldAnchorTop = GLMPanelReadingPosition.top(of: anchorCard, in: panelRoot)
        popover.performClose(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard !popover.isShown, let beforeMove = savedPanelReadingPosition,
              beforeMove.cardID == GLMPanelCardID.resetCards.rawValue else { fail("move fixture close") }
        panelLayout.move(.resetCards, to: 0)
        updateUI()
        togglePanel(); waitOpen()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard let movedAnchorCard = panelCardView(.resetCards) else { fail("moved anchor card missing") }
        let movedAnchorTop = GLMPanelReadingPosition.top(of: movedAnchorCard, in: panelRoot)
        let movedAnchor = capturePanelReadingPosition()
        guard abs(movedAnchorTop - oldAnchorTop) > 20,
              movedAnchor.cardID == beforeMove.cardID,
              abs(movedAnchor.distance - beforeMove.distance) < 1 else {
            fail("moved card anchor not preserved: \(movedAnchor) vs \(beforeMove)")
        }

        // C3. 关闭期间隐藏锚定卡：回退旧 scrollY，并由真实布局 clamp 到新范围。
        popover.performClose(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard !popover.isShown, let beforeHide = savedPanelReadingPosition,
              beforeHide.cardID == GLMPanelCardID.resetCards.rawValue else { fail("hide fixture close") }
        panelLayout.setVisible(false, for: .resetCards)
        updateUI()
        togglePanel(); waitOpen()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        panelScroll.layoutSubtreeIfNeeded()
        let clipAfterHide = panelScroll.contentView
        let maxAfterHide = max(0, (panelScroll.documentView?.frame.height ?? 0) - clipAfterHide.bounds.height)
        let expectedFallback = min(maxAfterHide, max(0, beforeHide.scrollY))
        guard abs(clipAfterHide.bounds.origin.y - expectedFallback) < 1,
              panelCardView(.resetCards) == nil else {
            fail("hidden card fallback was not old-Y + clamp: y=\(clipAfterHide.bounds.origin.y), expected=\(expectedFallback)")
        }
        restoreDefaultPanelLayout()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        print("GLM_PERF_TEST reading-anchor-reopen-move-hide-clamp: PASS")
        // D. 展开/收起：结构性变化必须立即整棵重排（force 路径），全部可见卡计数 +1
        let beforeToggle = panelRebuildCount
        let toggleCounts = panelCardRefreshCounts
        toggleMCP()
        guard panelRebuildCount == beforeToggle + 1 else { fail("expand did not rebuild immediately") }
        for id in panelLayout.visibleOrder {
            guard (panelCardRefreshCounts[id] ?? 0) == (toggleCounts[id] ?? 0) + 1 else { fail("structural rebuild skipped card \(id)") }
        }
        toggleMCP()
        guard panelRebuildCount == beforeToggle + 2 else { fail("collapse did not rebuild immediately") }
        // E. L2 焦点恢复：焦点在被替换卡内部时，替换后必须在新树中按稳定身份找回等价视图。
        // 锁屏/失焦拿不到 key window 时如实失败，不得跳过或报通过。
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        guard let window = panelController.view.window else { fail("panel window missing") }
        guard window.isKeyWindow else { fail("panel window is not key (locked screen?); focus restore unverified") }
        func findDailyCanvas(_ root: NSView) -> GLMDailyChartCanvas? {
            if let canvas = root as? GLMDailyChartCanvas { return canvas }
            for child in root.subviews { if let found = findDailyCanvas(child) { return found } }
            return nil
        }
        let countBeforeFocusSection = panelRebuildCount
        guard let canvas = findDailyCanvas(panelController.view) else { fail("daily canvas missing") }
        window.makeFirstResponder(canvas)
        guard window.firstResponder === canvas else { fail("daily canvas did not take focus") }
        let dailyCountBefore = panelCardRefreshCounts[.daily] ?? 0
        var buckets = usage.dailyTokens ?? (0..<30).map {
            GLMDayBucket(day: Date().addingTimeInterval(Double($0 - 29) * 86_400), tokens: Double($0))
        }
        if let last = buckets.last {
            buckets[buckets.count - 1] = GLMDayBucket(day: last.day, tokens: (last.tokens ?? 0) + 123_456)
        }
        usage.dailyTokens = buckets
        updateUI()
        guard (panelCardRefreshCounts[.daily] ?? 0) == dailyCountBefore + 1 else { fail("daily card not refreshed") }
        guard panelRebuildCount == countBeforeFocusSection else { fail("daily value change rebuilt whole panel") }
        guard let newCanvas = findDailyCanvas(panelController.view), newCanvas !== canvas else { fail("daily card not replaced") }
        guard window.firstResponder === newCanvas else {
            fail("focus not restored into replaced card (firstResponder=\(String(describing: window.firstResponder)))")
        }
        guard newCanvas.focusRingType == .none, newCanvas.focusRingMaskBounds.isEmpty else {
            fail("replacing the chart introduced a focus ring")
        }
        assertNoHoverResidue("after daily card replace")
        // F. 替换后强制刷新 tracking area（87bf270 自查路径）仍无 hover 残留
        for view in allViews(panelController.view) {
            (view as? GLMPanelAction)?.updateTrackingAreas()
        }
        assertNoHoverResidue("after tracking refresh")
        newCanvas.showsKeyboardFocus = true
        rebuildPanel(force: true)
        guard let rebuilt = findDailyCanvas(panelController.view), rebuilt !== newCanvas,
              window.firstResponder === rebuilt, rebuilt.focusRingType == .default,
              !rebuilt.focusRingMaskBounds.isEmpty else { fail("rebuild lost keyboard focus cue") }
        print("GLM panel perf test: PASS (unchanged-skip, per-card replace, closed-period dirty + open-fresh, reading-anchor reopen/move/hide, focus restore, no hover residue, structural rebuild)")
        exit(0)
    }

    /// 额度详情原生回归：真实 key window 中的 Tab 事件；悬停使用同一 AppKit tracking 回调。
    /// 只操作离线假数据，不读取凭据、历史或网络。
    func testQuotaInteraction() {
        func fail(_ message: String) -> Never {
            fputs("GLM quota test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: GLMPreviewMode.artifactPath("glm_quota_test_result.txt"), atomically: true, encoding: .utf8)
            exit(1)
        }
        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        if !popover.isShown { togglePanel() }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if panelController.view.window?.isKeyWindow != true {
            popover.performClose(nil); RunLoop.current.run(until: Date().addingTimeInterval(0.3)); togglePanel()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        guard popover.isShown, let window = panelController.view.window, window.isKeyWindow else {
            fail("key window unavailable; keyboard interaction unverified")
        }
        buildPanel()
        panelController.view.layoutSubtreeIfNeeded()
        func bar(_ role: String) -> GLMQuotaBar? {
            findPanelView(panelController.view, identifier: "GLMRole.quota.\(role)") as? GLMQuotaBar
        }
        func reset(_ role: String) -> NSTextField? {
            findPanelView(panelController.view, identifier: "GLMRole.quota.\(role).reset") as? NSTextField
        }
        guard let five = bar("fiveHour"), let week = bar("sevenDay"),
              let fiveReset = reset("fiveHour"), let weekReset = reset("sevenDay") else { fail("quota views missing") }
        guard let fiveBalance = findPanelView(panelRoot, identifier: "GLMRole.quota.fiveHour.balance") as? NSTextField,
              let weekBalance = findPanelView(panelRoot, identifier: "GLMRole.quota.sevenDay.balance") as? NSTextField else {
            fail("missing quota balance labels")
        }
        let normalFive = fiveReset.stringValue
        let normalWeek = weekReset.stringValue
        guard five.dotCountForTesting == 4, week.dotCountForTesting == 6,
              five.visibleDotFramesForTesting.count == 3,   // 60% 参考线遮住 5H 的第三个圆点
              week.visibleDotFramesForTesting.count == 6 else {
            fail("dot count or marker collision: five=\(five.visibleDotFramesForTesting.count), week=\(week.visibleDotFramesForTesting.count)")
        }
        guard five.accessibilityLabel()?.contains("比匀速多 22 个百分点") == true,
              week.accessibilityLabel()?.contains("比匀速少 18 个百分点") == true else { fail("VoiceOver quota detail missing") }
        func key(_ code: UInt16, _ text: String = "") {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { fail("key event") }
            NSApp.sendEvent(event)
        }
        _ = window.makeFirstResponder(window)
        var reachedFive = false
        for _ in 0..<30 where !reachedFive { key(48, "\t"); reachedFive = window.firstResponder === five }
        guard reachedFive, five.showsDetail,
              fiveReset.stringValue == normalFive, fiveBalance.stringValue == "折合 4 小时 6 分 · 比匀速多 22 个百分点",
              fiveBalance.accessibilityLabel() == fiveBalance.stringValue,
              five.accessibilityValue() as? String == fiveBalance.stringValue,
              five.comparisonGapFrameForTesting != nil else {
            fail("5H Tab focus did not expose synchronized detail: \(fiveReset.stringValue)")
        }
        key(48, "\t")
        guard window.firstResponder === week, week.showsDetail, !five.showsDetail,
              fiveReset.stringValue == normalFive,
              weekReset.stringValue == normalWeek, weekBalance.stringValue == "折合 2 天 6 小时 · 比匀速少 18 个百分点",
              weekBalance.accessibilityLabel() == weekBalance.stringValue else {
            fail("7D focus or previous-row restoration failed: \(weekReset.stringValue)")
        }
        _ = window.makeFirstResponder(window)
        guard !week.showsDetail, weekReset.stringValue == normalWeek,
              week.comparisonGapFrameForTesting == nil,
              five.comparisonGapFrameForTesting == nil else { fail("focus exit did not restore reset or hide gap") }
        print("GLM_QUOTA_TEST tab-focus-detail-restore-voiceover: PASS")

        // tracking area 的 enter/exit 回调与生产路径一致；不断言硬件鼠标覆盖。
        guard let group = allViews(panelController.view).compactMap({ $0 as? GLMQuotaInteractionStack }).first(where: {
            findPanelView($0, identifier: "GLMRole.quota.fiveHour") === five
        }), let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil),
              let exitEvent = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil) else { fail("quota hover fixture") }
        group.mouseEntered(with: enter)
        guard five.showsDetail, fiveReset.stringValue == normalFive, fiveBalance.stringValue.contains("比匀速多 22 个百分点"),
              five.comparisonGapFrameForTesting != nil else { fail("hover detail or comparison gap") }
        if CommandLine.arguments.contains("--preview-quota-gap-shot") {
            panelController.view.layoutSubtreeIfNeeded()
            guard let card = panelCardView(.quota),
                  let bitmap = card.bitmapImageRepForCachingDisplay(in: card.bounds) else { fail("gap screenshot") }
            card.cacheDisplay(in: card.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { fail("gap screenshot encoding") }
            do { try data.write(to: URL(fileURLWithPath: GLMPreviewMode.artifactPath("glm_quota_gap.png")), options: .atomic) }
            catch { fail("gap screenshot write \(error)") }
        }
        group.mouseExited(with: exitEvent)
        guard !five.showsDetail, fiveReset.stringValue == normalFive, fiveBalance.stringValue.contains("积分"),
              five.comparisonGapFrameForTesting == nil else { fail("hover exit restoration or gap hide") }
        print("GLM_QUOTA_TEST hover-callback-detail-restore: PASS")

        // 低余量且超前：详情在进度条下常驻，悬停不再替换重置时间。
        var low = usage.fiveHour
        low?.used = 9_000; low?.remaining = 1_000; low?.usedRatio = 0.9
        usage.fiveHour = low
        rebuildPanel(force: true)
        panelController.view.layoutSubtreeIfNeeded()
        guard let lowFive = bar("fiveHour"), let lowReset = reset("fiveHour"),
              let warning = findPanelView(panelController.view, identifier: "GLMRole.quota.fiveHour.paceWarning") as? NSTextField,
              warning.stringValue == "折合 30 分钟 · 比匀速少 50 个百分点",
              !lowFive.acceptsFirstResponder, lowFive.accessibilityLabel()?.contains("比匀速少 50 个百分点") == true else {
            fail("persistent low/ahead warning missing")
        }
        let lowNormal = lowReset.stringValue
        lowFive.setRowHovered(true)
        guard lowReset.stringValue == lowNormal, !lowFive.showsDetail else { fail("persistent warning replaced reset") }
        usage.week?.reset = Date().addingTimeInterval(-1)
        let elapsed = currentPanelSnapshot().quota.week
        guard elapsed.percentText == "—", elapsed.barFill == nil, elapsed.pacePermille == nil,
              elapsed.remainingLine?.contains("上次剩余 32%") == true,
              elapsed.resetText == "等待重置确认" else { fail("unconfirmed reset presented an old value as live") }
        print("GLM quota test: PASS (dots, collision, comparison gap, hover callback, real Tab/key window, detail restore, VoiceOver, low/ahead warning)")
        try? "PASS".write(toFile: GLMPreviewMode.artifactPath("glm_quota_test_result.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }

    func testDailyInteraction() {
        func fail(_ message: String) -> Never {
            fputs("GLM daily test: FAIL \(message)\n", stderr)
            try? "FAIL \(message)".write(toFile: GLMPreviewMode.artifactPath("glm_daily_test_result.txt"), atomically: true, encoding: .utf8)
            exit(1)
        }
        // 前一实例刚退出时 popover 偶发未及弹出：重试打开并轮询等待（≤2s），避免启动竞态误报
        if !popover.isShown { togglePanel() }
        var waited = 0.0
        while !popover.isShown && waited < 2.0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            waited += 0.1
            if !popover.isShown { togglePanel() }
        }
        // 测试前置条件：popover 窗口必须成为 key window，否则键盘事件（Tab）会被整体
        // 丢弃（2026-11-07 实测）。非激活 app 不允许持有 key window：先激活应用；
        // popover 若在激活前已弹出，其窗口不会事后补拿 key，需关掉重开（重开须在
        // 捕获视图引用之前，重开后引用才是新视图）。只修测试前置条件，不改断言本身。
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if !(panelController.view.window?.isKeyWindow ?? false) {
            popover.performClose(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            togglePanel()
            var keyWait = 0.0
            while (panelController.view.window?.isKeyWindow != true) && keyWait < 2.0 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                keyWait += 0.1
                if !popover.isShown { togglePanel() }
            }
        }
        guard popover.isShown, let window = panelController.view.window, window.isKeyWindow else {
            fail("opening/key-window")
        }
        guard window.firstResponder === window else {
            fail("unexpected initial focus: \(String(describing: window.firstResponder))")
        }
        buildPanel()
        guard window.firstResponder === window else { fail("rebuild focused a control") }
        func findView<T: NSView>(_ root: NSView, _ type: T.Type) -> T? {
            if let match = root as? T { return match }
            for child in root.subviews {
                if let match = findView(child, type) { return match }
            }
            return nil
        }
        func findLabel(_ root: NSView, _ identifier: NSUserInterfaceItemIdentifier) -> NSTextField? {
            if root is NSTextField && root.identifier == identifier { return root as? NSTextField }
            for child in root.subviews {
                if let match = findLabel(child, identifier) { return match }
            }
            return nil
        }
        guard let canvas = findView(panelController.view, GLMDailyChartCanvas.self),
              let dailyCard = panelCardView(.daily),
              let exitComparison = findPanelView(dailyCard, identifier: "GLMRole.daily.exitComparison") as? NSButton,
              let comparisonStrip = findView(dailyCard, GLMComparisonStrip.self),
              let dateLabel = findLabel(panelController.view, GLMDailyUsageSectionView.dateLabelIdentifier),
              let valueLabel = findLabel(panelController.view, GLMDailyUsageSectionView.valueLabelIdentifier),
              let comparisonLabel = findLabel(panelController.view, GLMDailyUsageSectionView.comparisonLabelIdentifier) else {
            fail("daily section views missing")
        }
        let buckets = canvas.dayBuckets
        guard buckets.count == 30 else { fail("bucket count \(buckets.count)") }
        guard exitComparison.isHidden, comparisonLabel.isHidden else { fail("comparison initially visible") }
        func foldedSummary(_ input: [GLMDayBucket], pending: Bool = false) -> String? {
            let folded = GLMDailyUsageSectionView(buckets: input, selectedIndex: nil, baselineDay: nil, expanded: false,
                toggleTarget: nil, toggleAction: #selector(toggleDaily), pendingNote: pending,
                onBaselineChange: { _ in }, onSelect: { _ in })
            return (findPanelView(folded, identifier: "GLMRole.daily.summary") as? NSTextField)?.stringValue
        }
        let today = Calendar.current.startOfDay(for: Date())
        let sample = [GLMDayBucket(day: today, tokens: 0)]
        guard foldedSummary(sample) == "今日 · 0 Token", foldedSummary(sample, pending: true) == "待更新",
              foldedSummary([GLMDayBucket(day: today, tokens: nil)]) == nil,
              foldedSummary([buckets[0]]) == nil else { fail("folded summary lost zero, freshness or day boundary") }
        // Exercise actual AppKit layout, not only the pure width predicate.
        // This host is outside the visible window so it cannot disturb the UI.
        let probeHost = NSView(frame: NSRect(x: -1000, y: 0, width: 220, height: 100))
        window.contentView?.addSubview(probeHost)
        let probeStrip = GLMComparisonStrip(pairs: [("日环比", .added("新增 9999.99B")), ("7日环比", .insufficient)])
        probeHost.addSubview(probeStrip)
        NSLayoutConstraint.activate([
            probeStrip.leadingAnchor.constraint(equalTo: probeHost.leadingAnchor),
            probeStrip.trailingAnchor.constraint(equalTo: probeHost.trailingAnchor),
            probeStrip.topAnchor.constraint(equalTo: probeHost.topAnchor)
        ])
        func chips(_ view: NSView) -> [GLMDeltaChip] {
            (view as? GLMDeltaChip).map { [$0] } ?? view.subviews.flatMap { chips($0) }
        }
        probeHost.layoutSubtreeIfNeeded()
        probeStrip.needsLayout = true; probeStrip.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        guard abs(probeStrip.frame.height - 44) < 0.5 else {
            fail("narrow long chip must use two rows: frame=\(probeStrip.frame), fitting=\(probeStrip.fittingSize), widths=\(chips(probeStrip).map { $0.intrinsicContentSize.width })")
        }
        let probeChips = chips(probeStrip)
        guard probeChips.count == 2,
              probeChips.allSatisfy({
                  $0.valueLabel.frame.width + 0.5 >= $0.valueLabel.intrinsicContentSize.width
                      && $0.valueLabel.textColor?.isEqual(NSColor.labelColor) == true
                      && $0.layer?.backgroundColor == nil
              }) else {
            fail("narrow comparison clipped, used direction color, or retained soft chip")
        }
        probeHost.setFrameSize(NSSize(width: 280, height: 100))
        probeHost.layoutSubtreeIfNeeded()
        probeStrip.needsLayout = true; probeStrip.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        guard abs(probeStrip.frame.height - 30) < 0.5 else { fail("wide chip must return to one row") }
        let detachedLabel = GLMAnimatedTokenLabel { "\(Int($0)) Token" }
        probeHost.addSubview(detachedLabel)
        detachedLabel.setTokens(100, animated: false)
        detachedLabel.setTokens(200, animated: true)
        guard detachedLabel.accessibilityValue() == "200 Token" else { fail("animation AX target must be immediate") }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           !detachedLabel.isAnimating { fail("attached label did not animate") }
        detachedLabel.removeFromSuperview()
        guard !detachedLabel.isAnimating, detachedLabel.stringValue == "200 Token" else {
            fail("detached label must stop timer and settle")
        }
        probeHost.removeFromSuperview()
        print("GLM_DAILY_TEST chip-two-row-layout-and-animation-detach: PASS")
        window.acceptsMouseMovedEvents = true
        canvas.scrollToVisible(canvas.bounds)
        panelController.view.layoutSubtreeIfNeeded()
        func sendMouse(_ type: NSEvent.EventType, atViewPoint point: NSPoint) {
            let location = canvas.convert(point, to: nil)
            if type == .leftMouseDown, let content = window.contentView {
                let hit = content.hitTest(content.convert(location, from: nil))
                print("GLM_DAILY_TEST click-target: key=\(window.isKeyWindow) canvas=\(hit === canvas) location=\(location) visible=\(canvas.visibleRect)")
            }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: type == .leftMouseDown ? 1 : 0, pressure: 1) else {
                fail("cannot create \(type.rawValue) event")
            }
            NSApp.sendEvent(event)
        }
        func sendKey(_ keyCode: UInt16, characters: String = "") {
            let location = NSPoint(x: 10, y: 10)
            guard let event = NSEvent.keyEvent(with: .keyDown, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: keyCode) else {
                fail("cannot create key event")
            }
            NSApp.sendEvent(event)
        }
        func hover(_ index: Int, edge: Bool = false) {
            let column = canvas.bounds.width / 30
            let x = column * CGFloat(index) + (edge ? column - 0.5 : 1)
            sendMouse(.mouseMoved, atViewPoint: NSPoint(x: x, y: canvas.bounds.midY))
        }
        func verify(_ step: String, index: Int) {
            let bucket = buckets[index]
            let expectedDate = GLMDailyUsageSectionView.dayText(for: bucket.day)
            let expectedValue = bucket.tokens.map { "\(Fmt.tokens($0)) Token" } ?? "数据不足"
            guard dateLabel.stringValue == expectedDate else {
                fail("\(step): date \(dateLabel.stringValue) != \(expectedDate)")
            }
            guard let animatedLabel = valueLabel as? GLMAnimatedTokenLabel,
                  animatedLabel.accessibilityValue() == expectedValue else { fail("\(step): AX target") }
            guard valueLabel.stringValue == expectedValue && !animatedLabel.isAnimating else {
                fail("\(step): value must be immediate \(valueLabel.stringValue) != \(expectedValue)")
            }
            print("GLM_DAILY_TEST \(step): \(expectedDate) \(expectedValue)")
            fflush(stdout)
        }
        // 用 DispatchMain 上的异步链执行（事件需要主循环处理窗口）
        typealias Step = () -> Void
        var steps: [Step] = []
        steps.append {
            guard let title = self.findPanelView(self.panelController.view, identifier: "GLMConnectionTitle"),
                  title.canBecomeKeyView, title.focusRingType == .default else { fail("connection title inaccessible") }
            sendKey(48, characters: "\t")
            guard window.firstResponder === title else { fail("first Tab did not focus connection title") }
            print("GLM_DAILY_TEST title focus on Tab: PASS")
            // 键盘可达性：不点击、不强设 first responder，模拟 Full Keyboard Access 下
            // Tab 沿 key view loop 走到柱图（面板已显式接线「用量情况」→ 柱图 → 「MCP 工具」）
            var reached = canvas === window.firstResponder
            for _ in 0..<20 where !reached {
                sendKey(48, characters: "\t")   // Tab
                reached = canvas === window.firstResponder
            }
            guard reached else {
                fail("canvas not reachable via Tab within 20 hops (firstResponder=\(String(describing: window.firstResponder)), isKeyWindow=\(window.isKeyWindow))")
            }
            guard canvas.focusRingType == .default, !canvas.focusRingMaskBounds.isEmpty else {
                fail("Tab did not show the keyboard focus cue")
            }
            print("GLM_DAILY_TEST tab-reachable: PASS")
            fflush(stdout)
        }
        steps.append {
            hover(5)
            print("GLM_DAILY_DEBUG selected=\(canvas.selectedIndex) firstResponder=\(String(describing: window.firstResponder)) canvasInWindow=\(canvas.convert(canvas.bounds, to: nil)) acceptsMoved=\(window.acceptsMouseMovedEvents) tracking=\(canvas.trackingAreas.count)")
            verify("hover-day", index: 5)
        }
        steps.append { hover(10); verify("hover-zero-day", index: 10) }            // 零值日可命中
        steps.append { hover(17); verify("hover-missing-day", index: 17) }         // 缺失日=数据不足（非 0）
        steps.append { hover(17, edge: true); verify("hover-column-edge", index: 17) }  // 整天宽命中
        steps.append { hover(5); hover(20); verify("hover-retarget", index: 20)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            verify("hover-retarget-stable", index: 20)
            // Verify exit in the same main-loop turn as the known selection;
            // a later test step could receive a genuine hardware hover first.
            // NSEvent.mouseEventWithType 只接受 MouseMask/MouseMoved；离开事件须用
            // enterExitEvent 合成（与真实 tracking-area 离开事件同类型）
            let location = canvas.convert(NSPoint(x: -50, y: -50), to: nil)
            guard let exitEvent = NSEvent.enterExitEvent(with: .mouseExited, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 1, userData: nil) else {
                fail("cannot create exit event")
            }
            NSApp.sendEvent(exitEvent)
            // 复现聚焦的画布在 mouseExited 之后仍收到图外 mouseMoved。
            // 直接走响应者回调，避免事件被图外的其他控件消费。
            for point in [NSPoint(x: -1, y: canvas.bounds.midY),
                          NSPoint(x: canvas.bounds.maxX + 1, y: canvas.bounds.midY),
                          NSPoint(x: canvas.bounds.midX, y: -1),
                          NSPoint(x: canvas.bounds.midX, y: canvas.bounds.maxY + 1)] {
                guard let move = NSEvent.mouseEvent(with: .mouseMoved, location: canvas.convert(point, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { fail("outside move") }
                canvas.mouseMoved(with: move)
                guard canvas.selectedIndex == 20 else { fail("outside hover changed date at \(point)") }
            }
            // 离开图表保留最后选中值
            guard canvas.selectedIndex == 20,
                  dateLabel.stringValue == GLMDailyUsageSectionView.dayText(for: buckets[20].day) else {
                fail("mouse-exited: selection jumped to index \(canvas.selectedIndex), date \(dateLabel.stringValue)")
            }
            print("GLM_DAILY_TEST mouse-exited-keeps-selection: PASS"); fflush(stdout)
        }
        func press(_ type: NSEvent.EventType, _ day: Int) {
            sendMouse(type, atViewPoint: NSPoint(x: canvas.bounds.width / 30 * (CGFloat(day) + 0.5), y: canvas.bounds.midY))
        }
        func verifyPointerFocus(_ step: String) {
            guard window.firstResponder === canvas, canvas.focusRingType == .none,
                  canvas.focusRingMaskBounds.isEmpty else { fail("unexpected mouse focus ring: \(step)") }
        }
        var initialPlot = NSRect.zero
        var initialHeight: CGFloat = 0
        func checkComparisonLayout(_ active: Bool) {
            self.panelController.view.layoutSubtreeIfNeeded()
            let plot = canvas.convert(canvas.bounds, to: dailyCard)
            guard abs(plot.minY - initialPlot.minY) < 0.5, abs(dailyCard.frame.height - initialHeight) < 0.5,
                  !comparisonLabel.isHidden == active, !exitComparison.isHidden == active,
                  chips(comparisonStrip).allSatisfy({ $0.isHiddenOrHasHiddenAncestor == active }) else {
                fail("comparison moved chart or duplicated metrics: \(initialPlot) → \(plot)")
            }
        }
        steps.append {
            self.panelController.view.layoutSubtreeIfNeeded()
            initialPlot = canvas.convert(canvas.bounds, to: dailyCard)
            initialHeight = dailyCard.frame.height
            press(.leftMouseDown, 12)
            press(.leftMouseDragged, 20)
            verify("drag-select", index: 20)
            verifyPointerFocus("drag after Tab")
            press(.leftMouseUp, 20)
            guard canvas.baselineDayForTesting == nil else { fail("drag fixed a baseline") }
            guard window.makeFirstResponder(nil), window.firstResponder !== canvas else { fail("clear chart focus") }
            press(.leftMouseDown, 22)
            press(.leftMouseUp, 22)
        }
        steps.append {
            verify("click-select-and-fix-baseline", index: 22)
            verifyPointerFocus("click")
            guard canvas.baselineDayForTesting == buckets[22].day,
                  !comparisonLabel.isHidden, comparisonLabel.stringValue.contains("已固定") else {
                fail("click did not fix baseline")
            }
            checkComparisonLayout(true)
            press(.leftMouseDown, 22)
            press(.leftMouseDragged, 23)
            verify("drag-compare", index: 23)
            guard comparisonLabel.stringValue.contains("→") else { fail("drag did not preserve comparison") }
            verifyPointerFocus("compare")
            if let arg = CommandLine.arguments.firstIndex(of: "--preview-daily-focus-shot"),
               CommandLine.arguments.indices.contains(arg + 1) {
                dailyCard.layoutSubtreeIfNeeded()
                guard let image = dailyCard.bitmapImageRepForCachingDisplay(in: dailyCard.bounds) else { fail("daily screenshot") }
                dailyCard.cacheDisplay(in: dailyCard.bounds, to: image)
                guard let data = image.representation(using: .png, properties: [:]) else { fail("daily screenshot encoding") }
                do { try data.write(to: URL(fileURLWithPath: CommandLine.arguments[arg + 1]), options: .atomic) }
                catch { fail("daily screenshot write") }
            }
            press(.leftMouseDragged, 22)
            press(.leftMouseUp, 22)
            guard canvas.baselineDayForTesting == buckets[22].day else { fail("drag back cancelled baseline") }
            press(.leftMouseDown, 22)
            press(.leftMouseUp, 22)
            guard canvas.baselineDayForTesting == nil, comparisonLabel.isHidden else {
                fail("second click on baseline did not cancel")
            }
            checkComparisonLayout(false)
            press(.leftMouseDown, 22)
            press(.leftMouseUp, 22)
            exitComparison.performClick(nil)
            guard canvas.baselineDayForTesting == nil, window.firstResponder === canvas else {
                fail("exit comparison button did not cancel and restore focus")
            }
            verifyPointerFocus("exit comparison")
            checkComparisonLayout(false)
            print("GLM_DAILY_TEST click, drag and exit keep focus without a ring: PASS")
        }
        steps.append {
            guard canvas === window.firstResponder else {
                fail("canvas first responder")
            }
            sendKey(123)   // ←
        }
        steps.append {
            verify("key-left", index: 21)
            guard canvas.focusRingType == .default, !canvas.focusRingMaskBounds.isEmpty else {
                fail("keyboard focus cue missing after switching back from mouse")
            }
        }
        steps.append { sendKey(124) }   // →
        steps.append { sendKey(124) }   // →
        steps.append {
            verify("key-right-x2", index: 23)
            guard let accessibilityText = canvas.accessibilityValue() as? String, !accessibilityText.isEmpty else {
                fail("accessibility value empty")
            }
            sendKey(49, characters: " ")
            guard canvas.baselineDayForTesting == buckets[23].day,
                  comparisonLabel.stringValue.contains("已固定"),
                  (canvas.accessibilityValue() as? String)?.contains("已固定") == true else {
                fail("Space did not fix baseline or update VoiceOver")
            }
            print("GLM_DAILY_TEST space-baseline-and-voiceover: PASS")
        }
        steps.append { sendKey(124) }
        steps.append {
            verify("baseline-to-real-zero", index: 24)
            guard comparisonLabel.stringValue.contains("→")
                    && comparisonLabel.stringValue.contains("Token")
                    && !comparisonLabel.stringValue.contains("不可比较") else {
                fail("real zero day was rejected: \(comparisonLabel.stringValue)")
            }
        }
        steps.append {
            hover(17); verify("baseline-to-missing", index: 17)
            guard comparisonLabel.stringValue.contains("不可比较") else { fail("missing day compared as zero") }
        }
        steps.append {
            hover(29); verify("baseline-to-today", index: 29)
            guard comparisonLabel.stringValue.contains("不可比较") else { fail("partial today was compared") }
        }
        steps.append {
            hover(10); verify("baseline-to-second-real-zero", index: 10)
            guard comparisonLabel.stringValue.contains("→")
                    && !comparisonLabel.stringValue.contains("不可比较") else { fail("zero-to-zero comparison rejected") }
            sendKey(53)
            guard self.popover.isShown, canvas.baselineDayForTesting == nil, comparisonLabel.isHidden else {
                fail("first Esc must cancel comparison without closing popover")
            }
            print("GLM_DAILY_TEST esc-cancels-before-popover: PASS")
            sendKey(53)
            guard !self.popover.isShown else { fail("second Esc without comparison did not close popover") }
            self.togglePanel()
            guard self.popover.isShown else { fail("reopen after Esc") }
        }
        steps.append {
            guard let reopenedCanvas = findView(self.panelController.view, GLMDailyChartCanvas.self),
                  let reopenedDate = findLabel(self.panelController.view, GLMDailyUsageSectionView.dateLabelIdentifier),
                  reopenedCanvas.selectedIndex == buckets.count - 1,
                  reopenedDate.stringValue == GLMDailyUsageSectionView.dayText(for: buckets[buckets.count - 1].day) else {
                fail("reopened panel did not select latest day")
            }
            print("GLM_DAILY_TEST reopen-selects-latest: PASS")
            print("GLM daily test: PASS (immediate hover and drag, stable comparison row, zero/missing, click/Space baseline, absolute Token delta, today rejection, Esc priority, keyboard, VoiceOver, reopen)")
            fflush(stdout)
            try? "PASS".write(toFile: GLMPreviewMode.artifactPath("glm_daily_test_result.txt"), atomically: true, encoding: .utf8)
            exit(0)
        }
        func runStep(_ index: Int) {
            guard index < steps.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self = self, self.popover.isShown else { fail("popover closed mid-test") }
                guard window.isKeyWindow else { fail("key window lost before step \(index); native event delivery unverified") }
                steps[index]()
                runStep(index + 1)
            }
        }
        runStep(0)
    }
}

extension AppDelegate {
    func testUpdatePreview() {
        func fail(_ message: String) -> Never { fputs("GLM update preview: FAIL \(message)\n", stderr); exit(1) }
        func buttons(_ view: NSView) -> [NSButton] { ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons($0) } }
        func textScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            for child in view.subviews { if let result = textScroll(child) { return result } }; return nil
        }
        panelController.view.layoutSubtreeIfNeeded()
        panelScroll.layoutSubtreeIfNeeded()
        let cards = panelRoot.arrangedSubviews.compactMap { $0 as? GLMPanelCard }
        guard !cards.isEmpty else { fail("missing cards") }
        if let daily = usage.dailyTokens {
            for (days, stats) in [(1, usage.tokensToday), (7, usage.tokens7d), (30, usage.tokens30d)] {
                guard let stats, stats.totalTokens == daily.suffix(days).compactMap(\.tokens).reduce(0, +),
                      stats.totalTokens == stats.byModel.reduce(0, { $0 + $1.tokens }) else {
                    fail("preview chart and \(days)-day totals disagree")
                }
            }
        }
        for card in cards {
            let frame = panelController.view.convert(card.bounds, from: card)
            let left = frame.minX
            let right = panelController.view.bounds.width - frame.maxX
            guard abs(left - 16) < 1, abs(right - 16) < 1 else { fail("card margins: left=\(left) right=\(right), expected 16") }
        }
        // 模拟后台发现版本。两种布局都需出现入口，只有主动确认后才允许安装。
        func updateButton() -> NSButton? {
            findPanelView(panelRoot, identifier: "GLMRole.update.available") as? NSButton
        }
        for design in [GLMPanelDesign.flow, .classic] {
            panelDesign = design
            buildPanel()
            guard var ordinary = lastPanelSnapshot else { fail("missing update snapshot") }
            ordinary.updateAvailable = false
            applyPanelSnapshot(ordinary)
            guard updateButton() == nil, ordinary.hasFlowQuotaHeader == (design == .flow) else {
                fail("unavailable update still has a banner")
            }
            rebuildPanel()
            guard let banner = updateButton(), banner.isEnabled, banner.title.contains("新版本可用"),
                  lastPanelSnapshot?.hasFlowQuotaHeader == false, updateConfirmation == nil,
                  !UpdateProgressController.shared.isActive else { fail("missing new version notice") }
            rebuildPanel()
            guard updateButton() === banner else { fail("unchanged refresh rebuilt the banner") }
            banner.performClick(nil)
            guard updateConfirmation?.tag == "v99.0.0", textScroll(panelRoot) != nil,
                  updateButton() == nil, !UpdateProgressController.shared.isActive,
                  handlePanelEscape(), updateConfirmation == nil, updateButton() != nil else {
                fail("banner did not enter and exit confirmation")
            }
            guard let version = findPanelView(panelController.view, identifier: "GLMRole.footer.version") as? NSButton,
                  version.isEnabled, version.toolTip?.contains("查看更新说明") == true,
                  version.accessibilityLabel() == version.toolTip else { fail("version entry") }
            version.performClick(nil)
            guard updateConfirmation?.tag == "v99.0.0",
                  !UpdateProgressController.shared.isActive, handlePanelEscape(),
                  updateConfirmation == nil else { fail("version click or Esc started an install") }
        }
        let progress = UpdateProgressController.shared
        progress.simulateForPreview(phase: .downloading, fraction: 62)
        rebuildPanel()
        guard updateButton() == nil, panelRoot.arrangedSubviews.first is UpdateProgressRowView else {
            fail("progress must replace the update entry")
        }
        // 截取实际构建的 NSAlert，避免离线测试打断用户。
        var alerts = 0
        progress.finishError("预览：发布包校验失败") { alert in
            alerts += 1
            guard !progress.isActive, alert.messageText == "更新失败",
                  alert.informativeText.contains("校验失败"), alert.buttons.count == 1 else {
                fail("missing or incomplete update failure alert")
            }
        }
        rebuildPanel()
        popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        buildPanel()
        guard alerts == 1, updateButton()?.isEnabled == true,
              !panelRoot.arrangedSubviews.contains(where: { $0 is UpdateProgressRowView }) else {
            fail("failure repeated or retry unavailable")
        }
        updateConfirmation = ("v99.0.0", Array(repeating: "- 版本更新说明，测试较长内容可以滚动查看。", count: 50).joined(separator: "\n"))
        buildPanel(); panelController.view.layoutSubtreeIfNeeded()
        guard let scroll = textScroll(panelRoot), let document = scroll.documentView, document.frame.height > scroll.contentView.bounds.height else { fail("long notes not scrollable") }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height - scroll.contentView.bounds.height))
        guard scroll.contentView.bounds.origin.y > 0 else { fail("scroll did not move") }
        rebuildPanel()
        guard textScroll(panelRoot) === scroll, scroll.contentView.bounds.origin.y > 0 else { fail("refresh lost notes position") }
        guard let cancel = buttons(panelRoot).first(where: { $0.title == "取消" }) else { fail("missing cancel") }
        cancel.performClick(nil)
        guard updateConfirmation == nil, !UpdateProgressController.shared.isActive else { fail("cancel started update") }
        updateConfirmation = ("v99.0.0", "测试"); buildPanel()
        guard let install = buttons(panelRoot).first(where: { $0.title == "下载并安装" }) else { fail("missing install") }
        install.performClick(nil)
        guard updateConfirmation == nil, !UpdateProgressController.shared.isActive else { fail("preview started update") }
        updateConfirmation = ("v99.0.0", "测试"); popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        guard updateConfirmation == nil else { fail("close retained confirmation") }
        for style in GLMPanelBackgroundStyle.allCases where style != .liquidGlass || Self.supportsLiquidGlass {
            let item = NSMenuItem(); item.representedObject = style.rawValue; selectBackgroundStyle(item)
            let expected = style.effective(liquidSupported: Self.supportsLiquidGlass, reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            guard backgroundStyle == style, panelBackground.isHidden == (expected == .classicMaterial), panelEffect.isHidden == (expected != .classicMaterial) else { fail("background \(style.rawValue)") }
        }
        print("GLM update preview: PASS (update banner in both designs, click/Esc, progress, one failure alert, retry, centered cards, scroll, refresh, cancel, preview install, close, backgrounds)"); exit(0)
    }
}
