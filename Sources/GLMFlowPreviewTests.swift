import AppKit

extension AppDelegate {
    /// 真实 Popover、焦点和菜单动作，输入为预览夹具。任何时候都不读取生产账号或发送用卡。
    func testFlowPanel() {
        func fail(_ message: String) -> Never {
            fputs("GLM flow test: FAIL \(message)\n", stderr)
            exit(1)
        }
        func settle(_ seconds: Double = 0.08) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
            panelController.view.layoutSubtreeIfNeeded()
        }
        guard preview, previewPopover, historyCoordinator == nil else { fail("preview isolation") }
        NSApp.activate(ignoringOtherApps: true)
        settle(0.2)
        if panelController.view.window?.isKeyWindow != true {
            popover.performClose(nil); settle(0.3); togglePanel(); settle(0.5)
        }
        guard popover.isShown, let window = panelController.view.window, window.isKeyWindow else {
            fail("no key window; keyboard interaction unverified")
        }
        func view<T: NSView>(_ id: String, as type: T.Type = T.self) -> T {
            guard let result = findPanelView(panelController.view, identifier: id) as? T else { fail("missing \(id)") }
            return result
        }
        func click(_ id: String) {
            let button: NSButton = view(id)
            guard button.isEnabled, !button.isHiddenOrHasHiddenAncestor else { fail("disabled \(id)") }
            if id == "GLMRole.footer.details" {
                let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                guard window.contentView?.hitTest(point) === button else { fail("details hit testing") }
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { fail("mouse event") }
                    NSApp.sendEvent(event)
                }
            } else { button.performClick(nil) }
            settle()
        }
        func key(_ code: UInt16, _ text: String) {
            guard window.isKeyWindow, let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            else { fail("key event \(code) without focus") }
            NSApp.sendEvent(event)
        }
        func designMenuItem() -> NSMenuItem {
            guard let item = makePanelSettingsMenu().item(withTitle: "面板样式\t" + panelDesign.title) else {
                fail("missing panel design menu")
            }
            return item
        }
        func select(_ design: GLMPanelDesign) {
            guard let sub = designMenuItem().submenu,
                  sub.items.map(\.title) == ["经典", "流光 · 探索版"],
                  sub.items.filter({ $0.state == .on }).map(\.title) == [panelDesign.title],
                  let entry = sub.item(withTitle: design.title), let action = entry.action,
                  NSApp.sendAction(action, to: entry.target, from: entry) else { fail("style menu") }
            settle()
            guard panelDesign == design, popover.isShown, panelController.view.window === window else { fail("style change") }
        }
        func canvas() -> GLMDailyChartCanvas { view("GLMRole.daily.canvas") }
        func frame(_ v: NSView) -> CGRect {
            let r = v.convert(v.bounds, to: panelController.view)
            return CGRect(x: r.minX, y: panelController.view.bounds.height - r.maxY, width: r.width, height: r.height)
        }
        func verifyGeometry() {
            guard panelHeaderSlot.bounds.height <= 42, panelScroll.contentView.bounds.height > 80,
                  abs(panelScroll.contentView.bounds.width - panelContentWidth) < 1,
                  abs(panelRoot.frame.width - panelScroll.contentView.bounds.width) < 1 else {
                fail("viewport \(panelHeaderSlot.frame), \(panelScroll.contentView.bounds), \(panelRoot.frame)")
            }
            for id in lastPanelSnapshot?.displayedCards ?? [] {
                guard let card = panelCardView(id), card.bounds.height > 1, card.flow != nil,
                      abs(card.bounds.width - panelRoot.bounds.width) < 1 else { fail("section \(id)") }
            }
            for (role, height) in [("fiveHour", 7), ("sevenDay", 6)] {
                let bar: GLMQuotaBar = view("GLMRole.quota.\(role)")
                let box = frame(bar)
                guard abs(box.minX - 21) < 0.5, abs(box.maxX - (panelContentWidth - 21)) < 0.5,
                      box.height == 22, bar.trackFrame.width == box.width, bar.trackFrame.height == CGFloat(height),
                      let marker = bar.markerFrame, marker.size == CGSize(width: 4, height: 16),
                      marker.midY == bar.trackFrame.midY, bar.bounds.contains(marker) else {
                    fail("flow quota geometry \(role) \(box), \(bar.trackFrame), \(String(describing: bar.markerFrame))")
                }
            }
        }

        verifyFusionInteraction(in: window)
        let summaryOrder: [GLMPanelCardID] = [.quota, .peak, .daily, .resetCards]
        guard lastPanelSnapshot?.displayedCards == summaryOrder, panelCardView(.usage) == nil,
              view("GLMRole.footer.details", as: NSButton.self).title == "查看明细",
              findPanelView(panelRoot, identifier: "GLMRole.reset.use") == nil,
              !flowHeaderBackdrop.isHidden else { fail("default overview") }
        verifyGeometry()
        verifyFlowPullBackground(in: window)
        let peakNext: NSTextField = view("GLMRole.peak.next")
        guard peakNext.bounds.width + 1 >= peakNext.attributedStringValue.size().width else {
            fail("peak transition clipped \(peakNext.bounds.width) / \(peakNext.attributedStringValue.size().width)")
        }
        let top = window.frame.maxY
        let dailyFrame = frame(canvas())
        let five: GLMQuotaBar = view("GLMRole.quota.fiveHour")
        let seven: GLMQuotaBar = view("GLMRole.quota.sevenDay")
        let reset: NSTextField = view("GLMRole.quota.fiveHour.reset")
        let time = reset.stringValue
        _ = window.makeFirstResponder(window)
        for _ in 0..<30 where window.firstResponder !== five { key(48, "\t") }
        guard window.firstResponder === five, five.showsDetail,
              reset.stringValue == time, five.dotCountForTesting == 4, seven.dotCountForTesting == 6 else {
            fail("Tab to 5H without losing reset")
        }
        if let gap = five.comparisonGapFrameForTesting {
            guard let marker = five.markerFrame, gap.height == 2, marker.minY - gap.maxY == 1 else {
                fail("flow comparison line clearance")
            }
        }
        key(48, "\t")
        guard window.firstResponder === seven, seven.showsDetail else { fail("Tab to week") }
        guard window.makeFirstResponder(canvas()) else { fail("daily focus") }
        key(123, "\u{F702}")
        key(49, " ")
        let index = canvas().selectedIndex
        guard let baseline = dailyBaselineDay, canvas().baselineDayForTesting == baseline,
              view("GLMRole.daily.summary", as: NSTextField.self).stringValue == "近 30 天" else {
            fail("daily baseline or stale calls")
        }
        click("GLMRole.footer.details")
        let after = frame(canvas())
        guard abs(window.frame.maxY - top) < 1, abs(dailyFrame.minX - after.minX) < 1,
              abs(dailyFrame.minY - after.minY) < 1, dailyFrame.size == after.size,
              canvas().selectedIndex == index, canvas().baselineDayForTesting == baseline,
              panelCardView(.usage) != nil, lastPanelSnapshot?.displayedCards == GLMPanelLayout.flowDefault.visibleOrder,
              view("GLMRole.footer.details", as: NSButton.self).title == "收起明细" else {
            fail("detail jump \(dailyFrame) → \(after), anchor \(top) → \(window.frame.maxY)")
        }
        verifyGeometry()
        verifyFlowPullBackground(in: window)
        key(53, "\u{1b}")
        guard dailyBaselineDay == nil, popover.isShown else { fail("Escape must cancel comparison first") }
        let chart = canvas()
        let builds = panelRebuildCount
        let currentQuota = panelCardView(.quota)
        guard let cap = usage.fiveHour?.limit else { fail("5h fixture") }
        usage.fiveHour?.usedRatio = 0.94
        usage.fiveHour?.remaining = cap * 0.06
        usage.fiveHour?.used = cap * 0.94
        rebuildPanel()
        settle()
        guard panelRebuildCount == builds, panelCardView(.quota) !== currentQuota,
              canvas() === chart, canvas().selectedIndex == index,
              findPanelView(panelRoot, identifier: "GLMRole.quota.fiveHour.paceWarning") != nil else {
            fail("incremental quota")
        }
        usage.tokensToday?.totalCalls = 211
        rebuildPanel()
        settle()
        guard canvas() !== chart, canvas().selectedIndex == index else { fail("daily readout lost selection") }
        click("GLMRole.peak.toggle")
        guard flowPeakExpanded else { fail("peak explanation") }
        click("GLMRole.peak.toggle")
        click("GLMRole.reset.toggle")
        guard !view("GLMRole.reset.use", as: NSButton.self).isEnabled else { fail("preview reset enabled") }
        click("GLMRole.reset.toggle")
        click("GLMRole.usage.window.0")
        guard expandedModelWindows.contains(0) else { fail("models") }
        click("GLMRole.history.section")
        // 和真实故障相同：在状态前缀下交替悬停短、长周期说明，并保留选中后重新展开。
        if var state = historySnapshot?.state, state.closed.count >= 5 {
            let index = state.closed.count - 2
            state.closed[index].end = .unknownChange
            let fixtureID = String(repeating: "b", count: 64)
            state.operations[fixtureID] = .init(operationHash: fixtureID, originalRequestedAt: Date(),
                responseAt: Date(), isWeek: true, result: .confirmedUsed, baselineCycleID: nil, attributionProven: false)
            historySnapshot = .init(state: state, isVolatile: false, isProtected: false, isUnsaved: false)
            rebuildPanel(); settle()
            let originalWidth = window.frame.width
            guard let graph = historyCanvasForFocus, graph.records.count == 6 else { fail("history sample") }
            graph.scrollToVisible(graph.bounds); settle()
            for i in [5, 3, 0, 3, 5, 3] {
                let columns = GLMQuotaHistoryGeometry.columns(width: graph.bounds.width, height: graph.bounds.height, count: 6)
                let location = graph.convert(NSPoint(x: columns[i].midX, y: graph.bounds.midY), to: nil)
                guard let e = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 0, pressure: 0) else { fail("history move") }
                graph.mouseMoved(with: e); settle()
                guard graph.hover == graph.records[i].id, abs(window.frame.width - originalWidth) < 1,
                      graph.toolTip?.contains("本机用卡归属未确认") == true,
                      i != 3 || graph.toolTip?.contains("额度窗口变化（原因未确认）") == true else {
                    fail("history readout resized or lost tooltip at \(i)")
                }
                verifyGeometry()
            }
            graph.onClick?(graph.records[3].id)
            guard graph.comparisonID == graph.records[3].id, window.makeFirstResponder(graph) else {
                fail("history pin and keyboard focus")
            }
            key(124, "\u{F703}")
            let result: NSTextField = view("GLMRole.history.reading")
            guard graph.selected == graph.records[4].id, graph.comparisonID == graph.records[3].id,
                  result.stringValue.contains("已用"),
                  result.stringValue.contains("个百分点") || result.stringValue.contains("持平") else {
                fail("history compares observed usage")
            }
            key(53, "\u{1b}")
            guard graph.comparisonID == nil, popover.isShown else { fail("cancel history before popover") }
            key(123, "\u{F702}")
            key(49, " ")
            guard graph.comparisonID == graph.records[3].id else { fail("keyboard history pin") }
            // 真实弹层经 NSApp 的按键路由。键盘先选中一柱，鼠标再指向另一柱。
            let frames = GLMQuotaHistoryGeometry.columns(width: graph.bounds.width, height: graph.bounds.height, count: 6)
            let hoverPoint = graph.convert(CGPoint(x: frames[1].midX, y: frames[1].midY), to: nil)
            guard let move = NSEvent.mouseEvent(with: .mouseMoved, location: hoverPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0) else { fail("history hover") }
            graph.mouseMoved(with: move)
            key(49, " ")
            guard graph.comparisonID == graph.records[1].id && graph.accessibilityPerformPress()
                    && graph.comparisonID == nil else { fail("mixed input selected a different cycle") }
            graph.onClick?(graph.records[3].id)
            guard window.makeFirstResponder(canvas()) else { fail("daily focus with history pin") }
            key(49, " ")
            guard let current = flowBar(.sevenDay), window.makeFirstResponder(current) else { fail("quota focus") }
            key(49, " ")
            guard current.pinned, dailyBaselineDay != nil, graph.comparisonID != nil else { fail("concurrent pins") }
            key(53, "\u{1b}")
            guard !current.pinned, dailyBaselineDay != nil, graph.comparisonID != nil,
                  window.makeFirstResponder(graph) else { fail("Escape ignored quota focus") }
            key(53, "\u{1b}")
            guard graph.comparisonID == nil, dailyBaselineDay != nil else { fail("Escape ignored history focus") }
            key(53, "\u{1b}")
            guard dailyBaselineDay == nil, popover.isShown else { fail("Escape lost remaining comparison") }
            click("GLMRole.footer.details")
            click("GLMRole.footer.details")
            guard abs(window.frame.width - originalWidth) < 1,
                  historyCanvasForFocus?.selected == graph.records[3].id else { fail("pinned history resized") }
            verifyGeometry()
            print("GLM history width: PASS (long status, hover, selected, re-expanded)")
        }
        click("GLMRole.mcp.section")
        guard lastPanelSnapshot?.mcp.rows.count == 2, lastPanelSnapshot?.mcp.rows.first?.statA == "36 次" else {
            fail("MCP tool distribution")
        }
        click("SpeedCollapse")
        click("CacheCollapse")
        guard lastPanelSnapshot?.cache.rows.first?.ratio != nil else { fail("cache meters") }
        let speedChoice: NSButton = view("SpeedPeriod.0")
        speedChoice.scrollToVisible(speedChoice.bounds)
        settle()
        let point = speedChoice.convert(NSPoint(x: speedChoice.bounds.midX, y: speedChoice.bounds.midY), to: nil)
        guard window.contentView?.hitTest(point) === speedChoice else { fail("period hidden behind header") }
        click("SpeedPeriod.0")
        click("CachePeriod.2")
        guard speedStatsPeriod == .today, cacheStatsPeriod == .thirtyDays,
              panelLayout.expandedDetails == [.mcp, .speed, .cache] else { fail("independent periods") }
        verifyGeometry()
        guard let comparison = lastPanelSnapshot,
              comparison.speed.rows.map(\.name) == comparison.usage.today.models.map(\.name),
              comparison.cache.rows.dropFirst().map(\.name) == comparison.usage.thirtyDays.models.map(\.name),
              comparison.speed.rows.contains(where: { $0.statA == "—" && $0.statB == "—" }) else {
            fail("model list and missing samples")
        }
        let flowLayout = panelLayout
        let footer = frame(view("GLMRole.footer.details", as: NSButton.self))
        panelScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, panelRoot.bounds.height - panelScroll.contentView.bounds.height)))
        let offset = panelScroll.contentView.bounds.minY
        guard frame(view("GLMRole.footer.details", as: NSButton.self)) == footer else { fail("fixed footer") }
        showCardSettings()
        settle()
        guard let settings = cardSettingsEditor, settings.layout == flowLayout, !designMenuItem().isEnabled,
              flowPullBackground.isHidden else {
            fail("layout editor")
        }
        settings.move(.quota, direction: .down)
        guard settings.layout.order[1] == .quota, panelLayout == settings.layout else { fail("settings reorder") }
        settings.move(.quota, direction: .up)
        guard settings.layout == flowLayout else { fail("settings return") }
        guard handlePanelEscape() else { fail("escape editor") }
        settle()
        guard abs(panelScroll.contentView.bounds.minY - offset) < 1 else { fail("settings lost position") }
        click("GLMRole.footer.details")
        guard panelScroll.contentView.bounds.minY < 1, lastPanelSnapshot?.flowSummary == true,
              panelLayout == flowLayout else { fail("collapse overwrote layout") }
        let flowWidth = window.frame.width
        select(.classic)
        guard abs(window.frame.width - flowWidth) < 1, abs(panelController.view.bounds.width - panelContentWidth) < 1,
              flowHeaderBackdrop.isHidden, flowPullBackground.isHidden, flowBodyGlass == nil, panelLayout == .default,
              panelCardView(.quota)?.flow == nil, panelCardView(.history) != nil else { fail("classic isolation") }
        select(.flow)
        guard panelLayout == flowLayout, lastPanelSnapshot?.flowSummary == true,
              !flowPullBackground.isHidden else { fail("flow layout not restored") }
        for style in GLMPanelBackgroundStyle.allCases where style != .liquidGlass || Self.supportsLiquidGlass {
            backgroundStyle = style; applyBackgroundStyle(); settle()
            verifyGeometry()
            guard (flowBodyGlass != nil) == currentPanelMaterial().usesGlass else { fail("body material") }
        }
        previewMaterialCapabilities = (true, true, true)
        applyBackgroundStyle(); settle()
        guard flowBodyGlass == nil, lastPanelSnapshot?.material.style == .solid else { fail("reduce transparency") }
        click("GLMRole.footer.refresh")
        guard !view("GLMRole.footer.refresh", as: NSButton.self).isEnabled else { fail("manual refresh lock") }
        settle(0.4)
        guard view("GLMRole.footer.refresh", as: NSButton.self).isEnabled,
              !manualRefreshInFlight else { fail("manual refresh completion") }

        // 额度与峰谷一起下移时，两行都使用正文样式。隐藏前一张卡后自动衔接页眉。
        panelLayout.move(.usage, to: 0)
        rebuildPanel(); settle()
        guard panelCardView(.quota)?.flow?.kind == .quota else { fail("overview lost quota header") }
        click("GLMRole.footer.details")
        guard panelCardView(.quota)?.flow?.kind == .section, panelCardView(.quota)?.flow?.rule == true,
              panelCardView(.peak)?.flow?.kind == .section, panelCardView(.daily)?.flow?.rule == true,
              flowPullBackground.isHidden, findPanelView(panelRoot, identifier: "GLMRole.flow.mark") == nil else { fail("quota in body") }
        verifyGeometry()
        let weekBar: GLMQuotaBar = view("GLMRole.quota.sevenDay")
        let credit: NSTextField = view("GLMRole.quota.sevenDay.balance")
        let originalBalance = credit.stringValue
        if let detail = lastPanelSnapshot?.quota.week.comparison?.allowanceText, weekBar.acceptsFirstResponder {
            weekBar.setRowHovered(true)
            guard credit.stringValue == detail else { fail("inline quota inspection") }
            weekBar.setRowHovered(false)
            guard credit.stringValue == originalBalance else { fail("inline quota balance restore") }
        }
        panelLayout.setVisible(false, for: .usage)
        rebuildPanel(); settle()
        guard panelCardView(.quota)?.flow?.kind == .quota, panelCardView(.peak)?.flow?.kind == .attachedPeak,
              !flowPullBackground.isHidden, findPanelView(panelRoot, identifier: "GLMRole.flow.mark") != nil else { fail("restored quota header") }
        panelLayout = flowLayout
        rebuildPanel(); settle()
        click("GLMRole.footer.details")
        usage.fiveHourError = "模拟暂时失败"; usage.weekError = "模拟周读取失败"
        rebuildPanel(); settle()
        guard lastPanelSnapshot?.quota.fiveHour.flowPower == 0, lastPanelSnapshot?.quota.fiveHour.muted == true,
              lastPanelSnapshot?.quota.fiveHour.pacePermille == nil else { fail("old reading presented as current") }
        click("GLMRole.footer.failureDetails")
        guard showingFailureDetails, flowPullBackground.isHidden, !designMenuItem().isEnabled else { fail("failure details") }
        click("GLMRole.footer.failureDetails")
        guard !showingFailureDetails, !flowPullBackground.isHidden, lastPanelSnapshot?.flowSummary == true else { fail("return from failures") }

        // 自定义排序时，概览与明细里同一行的背景、文字和分隔线要一起切换。
        panelLayout.move(.peak, to: 5)
        panelLayout.setVisible(false, for: .mcp)
        rebuildPanel(); settle()
        guard panelCardView(.peak)?.flow?.kind == .attachedPeak else { fail("peak missing quota surface") }
        click("GLMRole.footer.details")
        let toggle: NSButton = view("GLMRole.peak.toggle")
        guard panelCardView(.peak)?.flow?.kind == .section, toggle.appearance == nil,
              panelCardView(.peak)?.flow?.rule == true, panelCardView(.speed)?.flow?.rule == true else {
            fail("reordered peak appearance or separators")
        }
        click("GLMRole.peak.toggle")
        guard flowPeakExpanded, panelCardView(.peak)?.flow?.kind == .section,
              view("GLMRole.peak.toggle", as: NSButton.self).appearance == nil else { fail("inline peak explanation") }
        click("GLMRole.peak.toggle")
        click("GLMRole.footer.details")
        guard panelCardView(.peak)?.flow?.kind == .attachedPeak, panelCardView(.daily)?.flow?.rule == false else {
            fail("overview peak surface not restored")
        }
        // 明细里的折叠、设置页的隐藏只作用于明细。概览仍能通过 Tab 操作日图。
        let chartHeight = panelCardView(.daily)?.bounds.height
        click("GLMRole.footer.details")
        click("GLMRole.daily.toggle")
        guard !dailyExpanded, findPanelView(panelRoot, identifier: "GLMRole.daily.canvas") == nil else {
            fail("folded daily in details")
        }
        click("GLMRole.footer.details")
        showCardSettings(); settle()
        guard let editor = cardSettingsEditor else { fail("settings from overview") }
        editor.setVisible(false, for: .quota)
        editor.setVisible(false, for: .daily)
        finishCardSettings(); settle()
        guard lastPanelSnapshot?.displayedCards == summaryOrder, panelCardView(.daily)?.bounds.height == chartHeight,
              !dailyExpanded, !panelLayout.isVisible(.daily), !panelLayout.isVisible(.quota),
              window.makeFirstResponder(view("GLMRole.peak.toggle", as: NSButton.self)) else {
            fail("hidden and folded overview")
        }
        key(48, "\t")
        guard window.firstResponder === canvas() else { fail("Tab to overview chart") }
        let data = usage.dailyTokens
        usage.dailyTokens = nil
        rebuildPanel(); settle()
        guard findPanelView(panelRoot, identifier: "GLMRole.daily.empty") != nil,
              findPanelView(panelRoot, identifier: "GLMRole.daily.canvas") == nil,
              panelCardView(.daily)?.bounds.height == chartHeight else { fail("empty chart geometry") }
        usage.dailyTokens = data
        rebuildPanel(); settle()
        guard canvas().bounds.height > 0, panelCardView(.daily)?.bounds.height == chartHeight else {
            fail("overview chart recovery")
        }
        click("GLMRole.footer.details")
        guard panelCardView(.usage) != nil, panelCardView(.quota) == nil, panelCardView(.daily) == nil,
              flowPullBackground.isHidden, !dailyExpanded else { fail("hidden detail cards restored unexpectedly") }
        for id in GLMPanelCardID.allCases { panelLayout.setVisible(id == .peak, for: id) }
        rebuildPanel(); settle()
        guard abs(panelScroll.contentView.bounds.height - panelRoot.frame.height) <= 2 else {
            fail("single row leaves extra space")
        }
        panelLayout.setVisible(false, for: .peak)
        rebuildPanel(); settle()
        guard flowPullBackground.isHidden, findPanelView(panelRoot, identifier: "GLMPanelEmptyState") != nil else { fail("all hidden") }
        click("GLMRole.footer.details")
        guard lastPanelSnapshot?.displayedCards == [.quota, .daily], canvas().bounds.height > 0,
              !flowPullBackground.isHidden, lastPanelSnapshot?.offersFlowDetails == false else { fail("all hidden overview") }
        print("GLM fixed overview: PASS (folded and hidden details, Tab, empty chart, recovery, all hidden)")
        restoreDefaultPanelLayout(); settle()
        guard lastPanelSnapshot?.displayedCards == summaryOrder else { fail("restore default") }
        click("GLMRole.footer.details")
        usage.accountEmail = "preview@example.com"
        usage.accountEmailIsZCode = true
        guard popover.isShown, !panelPresentedByHover else { fail("manual close setup") }
        togglePanel(); togglePanel(); settle(0.25)
        guard popover.isShown else { fail("rapid reopening lost to an old close") }
        togglePanel(); settle(0.25)
        guard !popover.isShown, pinnedFlowReading == nil else { fail("explicit close") }
        panelHoverController?.performShow(); settle(0.3)
        let masked: NSTextField = view("GLMRole.header.account")
        guard panelPresentedByHover, masked.stringValue == "当前账号", masked.toolTip == "当前账号",
              masked.accessibilityLabel() == "当前账号", lastPanelSnapshot?.flowSummary == true else { fail("hover privacy") }
        togglePanel(); settle()
        let unmasked: NSTextField = view("GLMRole.header.account")
        guard !panelPresentedByHover, unmasked.stringValue == "ZCode · preview@example.com",
              !flowDetails, dailySelectedIndex == nil, dailyBaselineDay == nil else { fail("pinned account") }
        // 只切换内存中的展示快照，不启动更新或连接流程。
        guard let original = lastPanelSnapshot else { fail("missing snapshot") }
        func verifyBanner(_ name: String, _ change: (inout GLMPanelSnapshot) -> Void) {
            var snapshot = original
            change(&snapshot)
            applyPanelSnapshot(snapshot)
            guard flowPullBackground.isHidden, panelCardView(.quota)?.flow?.kind == .section else { fail(name) }
            applyPanelSnapshot(original)
            guard !flowPullBackground.isHidden else { fail("return from \(name)") }
        }
        verifyBanner("available update") { $0.updateAvailable = true }
        verifyBanner("confirmation") { $0.updateConfirmation = .init(tag: "v99.0.0", notes: "模拟更新") }
        verifyBanner("progress") { $0.updateProgressActive = true }
        verifyBanner("repair") { $0.recoveryAction = .settings }
        print("GLM flow test: PASS (key window, Tab, mouse, geometry, chart, incremental and manual refresh, sections, periods, settings, styles, reordered quota, failures, single row, empty, privacy)")
        exit(0)
    }
}

extension AppDelegate {
    /// 临时允许裁剪区停在下拉位置，逐行检查固定页眉、留白和额度首行的交界。
    private func verifyFlowPullBackground(in window: NSWindow) {
        func fail(_ message: String) -> Never {
            fputs("GLM flow pull: FAIL \(message)\n", stderr)
            exit(1)
        }
        let root = panelController.view
        let clip = panelScroll.contentView
        guard panelScroll.verticalScrollElasticity != .none, panelScroll.documentView === panelRoot,
              let bar = flowBar(.fiveHour) else { fail("scroll configuration") }
        let origin = clip.bounds.origin, insets = clip.contentInsets
        defer {
            clip.contentInsets = insets
            clip.scroll(to: origin)
            panelScroll.reflectScrolledClipView(clip)
        }
        let top = panelScroll.convert(panelScroll.bounds, to: root).maxY
        let pixel = 1 / window.backingScaleFactor
        for pull in [0, pixel, 12, 7 * pixel, 0] {
            clip.contentInsets = NSEdgeInsets(top: pull, left: 0, bottom: 0, right: 0)
            clip.scroll(to: NSPoint(x: 0, y: -pull))
            panelScroll.reflectScrolledClipView(clip)
            root.layoutSubtreeIfNeeded()
            let distance = top - panelRoot.convert(panelRoot.bounds, to: root).maxY
            let point = bar.convert(NSPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil)
            guard abs(distance - pull) < 0.01, window.contentView?.hitTest(point) === bar else {
                fail("expected \(pull)pt, got \(distance)pt or missed quota bar")
            }
            let gap = root.convert(NSPoint(x: root.bounds.midX, y: top - pull / 2), to: nil)
            guard window.contentView?.hitTest(gap) !== flowPullBackground else { fail("background intercepted mouse") }
            let area = NSRect(x: 0, y: top - ceil(pull) - 2, width: root.bounds.width, height: ceil(pull) + 4)
            guard let image = root.bitmapImageRepForCachingDisplay(in: area) else { fail("bitmap") }
            root.cacheDisplay(in: area, to: image)
            // 比对页眉末行、全部下拉区域和额度卡首行。再往下是额度卡自身的渐变。
            let headerEnd = Int(((area.maxY - top) / pixel).rounded())
            let cardStart = headerEnd + Int((distance / pixel).rounded())
            guard headerEnd > 0, cardStart >= headerEnd, cardStart < image.pixelsHigh else { fail("sample bounds") }
            for x in [Int(12 / pixel), image.pixelsWide / 2, image.pixelsWide - Int(18 / pixel)] {
                guard let color = image.colorAt(x: x, y: headerEnd - 1)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.99,
                      max(color.redComponent, color.greenComponent, color.blueComponent) < 0.25 else { fail("header") }
                for y in headerEnd...cardStart {
                    guard let p = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), p.alphaComponent > 0.99,
                          max(abs(p.redComponent - color.redComponent), abs(p.greenComponent - color.greenComponent),
                              abs(p.blueComponent - color.blueComponent)) < 0.01 else {
                        fail("\(pull)pt at (\(x), \(y)): \(String(describing: image.colorAt(x: x, y: y))) vs \(color)")
                    }
                }
            }
        }
        print("GLM flow pull: PASS (\(flowDetails ? "details" : "overview"), \(window.backingScaleFactor)x, pixels and bar hit)")
    }

    /// 使用真实的 AppKit 树验证连续更新、同值短路和连接隔离。所有改动仅作用于内存夹具。
    private func verifyFusionInteraction(in window: NSWindow) {
        func fail(_ reason: String) -> Never {
            fputs("GLM fusion test: FAIL " + reason + "\n", stderr)
            exit(1)
        }
        func bar() -> GLMQuotaBar {
            guard let result = flowBar(.fiveHour) else { fail("missing quota") }
            return result
        }
        func press(_ code: UInt16, _ text: String) {
            guard window.isKeyWindow, let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            else { fail("key window required") }
            NSApp.sendEvent(event)
        }
        func chart() -> GLMDailyChartCanvas {
            guard let result = findPanelView(panelRoot, identifier: "GLMRole.daily.canvas") as? GLMDailyChartCanvas else {
                fail("missing daily plot")
            }
            return result
        }
        guard preview, historyCoordinator == nil, let five = usage.fiveHour, let week = usage.week,
              let reset = five.reset else { fail("isolation") }
        renderBar(force: true)
        let peak = Peak.evaluate(at: Date())
        let pace = menuBarPaceTiers(now: Date())
        let expected = StackImage.make(
            line1: .init(badge: peak.emoji ?? "", label: "5H", value: Fmt.pct(five.usedRemainingRatio), remaining: five.usedRemainingRatio,
                         paceTier: pace.line1),
            line2: .init(badge: "", label: "7D", value: Fmt.pct(week.usedRemainingRatio), remaining: week.usedRemainingRatio,
                         paceTier: pace.line2),
            expiringCard: false)
        guard let image = statusItem.button?.image?.tiffRepresentation,
              statusItem.button?.title == "", image == expected.tiffRepresentation else { fail("menu content changed") }
        let initial = bar()
        guard window.makeFirstResponder(initial) else { fail("quota focus") }
        press(49, " ")
        guard initial.pinned, initial.accessibilityValue() as? String != nil,
              window.makeFirstResponder(chart()), initial.showsDetail else { fail("keyboard pin") }
        press(53, "\u{1b}")
        guard !initial.pinned, popover.isShown else { fail("Esc priority") }
        let point = initial.convert(NSPoint(x: initial.bounds.midX, y: initial.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { fail("quota click") }
            NSApp.sendEvent(event)
        }
        guard initial.pinned else { fail("mouse pin") }
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        if let pace = lastPanelSnapshot?.quota.fiveHour.pacePermille, let level = initial.displayedRemaining {
            let width = abs(level - Double(pace) / 1_000) * initial.bounds.width
            guard abs((initial.comparisonGapFrameForTesting?.width ?? 0) - width) < 0.01 else {
                fail("comparison gap did not reach the actual reading")
            }
        }
        let level = initial.displayedRemaining
        func change(_ fraction: Double) {
            usage.fiveHour?.usedRatio = 1 - fraction
            usage.fiveHour?.remaining = fraction * five.limit
            usage.fiveHour?.used = (1 - fraction) * five.limit
            rebuildPanel()
        }
        change(0.51)
        let moving = bar()
        guard moving.pinned, GLMFlowMotion.reduced || (moving.animatingFill && moving.displayedRemaining == level) else {
            fail("same-cycle motion and persistent pin")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.045))
        let visible = moving.displayedRemaining
        change(0.73)
        guard !moving.animatingFill, GLMFlowMotion.reduced || bar().displayedRemaining == visible else {
            fail("interrupted fill did not resume at presentation")
        }
        let same = bar()
        rebuildPanel()
        guard bar() === same else { fail("unchanged update") }
        usage.fiveHour?.reset = reset.addingTimeInterval(1)
        change(0.36)
        guard !bar().animatingFill, !bar().pinned, pinnedFlowReading == nil else { fail("cycle isolation") }
        planConnectionGeneration &+= 1
        change(0.25)
        guard !bar().animatingFill else { fail("connection isolation") }
        GLMFlowMotion.$suppressMotion.withValue(true) { change(0.4) }
        guard !bar().animatingFill, bar().displayedRemaining == 0.4 else { fail("reduce motion") }
        usage.fiveHourError = "模拟暂时失败"
        rebuildPanel()
        guard !bar().acceptsFirstResponder, !bar().animatingFill, lastPanelSnapshot?.flowRefresh == .failure,
              lastPanelSnapshot?.quota.fiveHour.muted == true, lastPanelSnapshot?.quota.fiveHour.percentText == "40%",
              findPanelView(panelFooterSlot, identifier: "GLMRole.footer.retry") != nil else { fail("stale and retry") }
        usage.fiveHour = five
        usage.fiveHourError = nil
        rebuildPanel()
        guard !bar().animatingFill, lastPanelSnapshot?.flowRefresh == .idle else { fail("recovery") }
        guard let token = beginManualRefresh() else { fail("manual feedback session") }
        change(0.59)
        completeManualChannel(.quota, token: token)
        completeManualChannel(.slow, token: token)
        guard let mark = findPanelView(panelRoot, identifier: "GLMRole.flow.mark") as? GLMFlowMark,
              lastPanelSnapshot?.flowRefresh == .updated, lastPanelSnapshot?.quota.fiveHour.emphasized == true,
              mark.isIlluminated == (!GLMFlowMotion.reduced && lastPanelSnapshot?.material.increasedContrast == false)
              else { fail("confirmed change and glint") }
        GLMFlowMotion.cancel(in: panelRoot)
        guard !bar().animatingFill, !mark.isIlluminated else { fail("cancel pending motion") }
        invalidateManualRefreshSession()
        usage.fiveHour = five
        rebuildPanel()
        let range = NSMenuItem()
        range.tag = 7
        selectDailyRange(range)
        guard chart().dayBuckets.count == 7, window.makeFirstResponder(chart()) else { fail("daily range") }
        press(123, "\u{F702}")
        press(49, " ")
        guard dailySelectedIndex == 28, dailyBaselineDay == usage.dailyTokens?[28].day else { fail("range offset") }
        range.tag = 30
        selectDailyRange(range)
        guard chart().dayBuckets.count == 30, dailyBaselineDay == nil else { fail("reset day comparison") }
        window.makeFirstResponder(nil)
        print("GLM fusion interactions: PASS (menu image, mouse, Tab, Esc, interruption, window and connection, reduced motion, failure, glint, cancellation, 7/30 days)")
    }
}
