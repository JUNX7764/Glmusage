import AppKit

extension AppDelegate {
    /// 独立假数据窗口，直接向实际控件投递事件。系统按键路由和 Tab 另由 --preview-flow-test 验证。
    func testFlowContinuity() {
        func fail(_ message: String) -> Never {
            fputs("GLM continuity: FAIL \(message)\n", stderr)
            exit(1)
        }
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { fail(message) }
        }
        guard preview, !previewPopover, panelDesign == .flow, historyCoordinator == nil,
              let window = previewWindow, window.isVisible, let initial = usage.week, let reset = initial.reset,
              let savedHistory = historySnapshot, savedHistory.state.closed.count >= 5 else {
            fail("requires offline --preview-quota-history --preview-quota-history-state=normal")
        }
        func view<T: NSView>(_ role: String, as type: T.Type = T.self) -> T {
            guard let found = findPanelView(panelController.view, identifier: "GLMRole." + role) as? T else { fail(role) }
            return found
        }
        func bar() -> GLMQuotaBar { view("quota.sevenDay") }
        func chart() -> GLMDailyChartCanvas { view("daily.canvas") }
        func key(_ view: NSView, _ code: UInt16, _ char: String) {
            guard window.makeFirstResponder(view), window.firstResponder === view,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: code) else { fail("responder") }
            view.keyDown(with: event)
        }
        func balance(_ percent: Double) {
            usage.week?.usedRatio = 1 - percent / 100
            usage.week?.remaining = initial.limit * percent / 100
            usage.week?.used = initial.limit * (1 - percent / 100)
        }
        func manual(_ change: () -> Void) {
            guard let token = beginManualRefresh() else { fail("manual session") }
            change()
            completeManualChannel(.quota, token: token)
            completeManualChannel(.slow, token: token)
        }
        func unmarked(_ reason: String) {
            check(manualRefreshReceipt == nil && lastPanelSnapshot?.refreshReceipt == nil
                  && lastPanelSnapshot?.quota.week.emphasized == false, reason)
        }

        planConnectionGeneration = 1
        usage.accountEmail = "previous@example.invalid"
        usage.accountEmailIsZCode = false
        balance(73)
        rebuildPanel()
        updateConfirmation = ("v99.0.0", Array(repeating: "- 更新确认阅读位置测试", count: 60).joined(separator: "\n"))
        rebuildPanel()
        panelController.view.layoutSubtreeIfNeeded()
        guard let banner = panelRoot.arrangedSubviews.first,
              let notes = banner.subviews.compactMap({ $0 as? NSScrollView }).first,
              let text = notes.documentView as? NSTextView else { fail("notes") }
        notes.contentView.scroll(to: CGPoint(x: 0, y: 64))
        check(window.makeFirstResponder(text), "focus release notes")
        text.setSelectedRange(NSRange(location: 16, length: 3))
        let y = notes.contentView.bounds.minY
        check(y > 0 && bar().accessibilityPerformPress() && bar().pinned, "initial pin")
        let old = bar()
        let oldChart = chart()
        planConnectionGeneration = 2
        usage.accountEmail = "current@example.invalid"
        balance(54)
        check(!old.accessibilityPerformPress(), "old connection accepted before rebuild")
        rebuildPanel()
        oldChart.onSelect?(2)
        check(dailySelectedIndex == nil && old.window == nil && !old.accessibilityPerformPress()
              && pinnedFlowReading == nil && !bar().animatingFill
              && view("header.account", as: NSTextField.self).stringValue == usage.accountEmail
              && view("quota.sevenDay.percent", as: NSTextField.self).stringValue == "54%", "live account")
        let stale = bar()
        weekLastOK = Date().addingTimeInterval(-quotaStaleAfter - 1)
        check(!stale.accessibilityPerformPress(), "stale callback")
        rebuildPanel()
        check(!bar().acceptsFirstResponder && lastPanelSnapshot?.quota.week.staleLine != nil, "stale quota")
        weekLastOK = Date()
        usage.week?.reset = Date().addingTimeInterval(-1)
        rebuildPanel()
        check(lastPanelSnapshot?.quota.week.resetPhase == .elapsed && !bar().accessibilityPerformPress(), "elapsed")
        usage.week?.reset = reset
        usage.quotaError = "HTTP 401"
        usage.weekError = usage.quotaError
        usage.fiveHourError = usage.quotaError
        rebuildPanel()
        check(lastPanelSnapshot?.flowRefresh == .failure && !bar().acceptsFirstResponder
              && findPanelView(panelRoot, identifier: "GLMRole.repair") != nil
              && view("footer.updatedAt", as: NSTextField.self).stringValue == "2 项未更新"
              && window.firstResponder === text, "failure / repair / focus")
        usage.quotaError = nil
        usage.weekError = nil
        usage.fiveHourError = nil
        rebuildPanel()
        let range = NSMenuItem()
        for days in [7, 30, 7] {
            let detached = chart()
            range.tag = days
            selectDailyRange(range)
            let live = chart()
            key(live, 123, "\u{F702}")
            key(live, 49, " ")
            detached.onSelect?(1)
            detached.onBaselineChange?(nil)
            check(live.dayBuckets.count == days && dailySelectedIndex == 28 && live.selectedIndex == days - 2
                  && dailyBaselineDay == usage.dailyTokens?[28].day, "range / stale callback \(days)")
        }
        check(panelRoot.arrangedSubviews.first === banner && notes.contentView.bounds.minY == y
              && text.selectedRange() == NSRange(location: 16, length: 3)
              && handlePanelEscape() && updateConfirmation == nil && !UpdateProgressController.shared.isActive,
              "confirmation contents and position")
        check(chart().dayBuckets.count == 7 && chart().selectedIndex == 5 && dailySelectedIndex == 28
              && chart().dayBuckets[5].day == dailyBaselineDay, "date after cancelling update")
        range.tag = 30
        selectDailyRange(range)
        print("GLM continuity: PASS (confirmation, selection, account, expiry, failure, 7/30, detached callbacks)")

        usage.level = "PRO"
        planLevelLastOK = Date()
        rebuildPanel()
        check(bar().accessibilityPerformPress(), "pin before plan switch")
        manual {
            usage.level = "MAX"
            balance(98)
            rebuildPanel()
            check(!bar().animatingFill && !bar().pinned && pinnedFlowReading == nil, "specification motion")
        }
        check(manualRefreshReceipt?.text == "额度窗口已更新" && manualRefreshReceipt?.changedWindows.isEmpty == true,
              "equal-limit plan switch compared")
        usage.level = nil
        usage.subscription = .init(name: "GLM Coding Pro", expireDate: nil)
        rebuildPanel()
        check(bar().accessibilityPerformPress(), "unknown plan")
        usage.subscription = .init(name: "GLM Coding Max", expireDate: nil)
        balance(96)
        rebuildPanel()
        check(bar().pinned && (GLMFlowMotion.reduced || bar().animatingFill), "subscription invented a quota change")
        usage.level = "PRO"
        balance(54)
        rebuildPanel()

        let reducer = GLMQuotaCycleReducer(policy: GLMQuotaCyclePolicy())
        let now = Date()
        func sample(_ offset: Double, _ percent: Double, level: String = "PRO") -> GLMQuotaObservation {
            let start = now.addingTimeInterval(offset)
            return .init(requestStartedAt: start, observedAt: start.addingTimeInterval(0.1),
                         limitCredits: initial.limit, reportedUsedCredits: initial.limit * (1 - percent / 100),
                         remainingCredits: initial.limit * percent / 100, resetAt: reset, planLevel: level)
        }
        var history = GLMQuotaCycleState()
        func publish() {
            historySnapshot = .init(state: history, isVolatile: true, isProtected: false, isUnsaved: false)
            rebuildPanel()
        }
        reducer.ingest(sample(-50, 54), into: &history)
        publish()
        let id = history.current?.id
        check(bar().accessibilityPerformPress(), "week pin")
        manual {
            notePanelReset(.sevenDay, at: now)
            rebuildPanel()
            check(pinnedFlowReading == nil && !bar().accessibilityPerformPress(), "confirmation not yet published")
            reconcilePanelReset(.sevenDay, entry: usage.week, requestStartedAt: now.addingTimeInterval(-1))
            balance(98)
            rebuildPanel()
            check(!bar().animatingFill, "early redemption blended")
        }
        unmarked("early redemption receipt")
        panelResets = [:]
        balance(54)
        rebuildPanel()
        check(bar().accessibilityPerformPress(), "pin before asynchronous history")
        let hash = String(repeating: "a", count: 64)
        reducer.record(.init(operationHash: hash, originalRequestedAt: now.addingTimeInterval(-40),
            responseAt: now.addingTimeInterval(-35), isWeek: true, result: .confirmedUsed,
            baselineCycleID: id, attributionProven: true), into: &history)
        publish()
        check(!bar().pinned && pinnedFlowReading == nil, "attributed evidence")
        balance(98)
        reducer.ingest(sample(-30, 98), into: &history)
        publish()
        check(history.pending?.reason == .redeemed && !bar().animatingFill, "pending redemption")
        reducer.ingest(sample(-18, 98), into: &history)
        publish()
        check(history.current?.id != id && history.current?.startKind == .redeemed && !bar().animatingFill
              && bar().accessibilityPerformPress(), "confirmed same-deadline redemption")
        balance(97)
        rebuildPanel()
        check(bar().pinned && (GLMFlowMotion.reduced || bar().animatingFill), "same-cycle consumption")
        manual {
            reducer.ingest(sample(-15, 99, level: "MAX"), into: &history)
            reducer.ingest(sample(-3, 99, level: "MAX"), into: &history)
            balance(99)
            publish()
        }
        check(history.current?.startKind == .specificationChanged && !bar().animatingFill && !bar().pinned
              && manualRefreshReceipt?.changedWindows.isEmpty == true, "history-only identity")
        print("GLM continuity: PASS (official level, history UUID, same-deadline redemption, pre-publication barrier)")

        historySnapshot = savedHistory
        rebuildPanel()
        func settlement() {
            usage.week = initial
            weekLastOK = Date()
            usage.weekError = nil
            usage.weekWarning = nil
            balance(74)
            rebuildPanel()
            manual { balance(73) }
            check(lastPanelSnapshot?.quota.week.emphasized == true && manualRefreshReceipt?.text == "7D 74% → 73%",
                  "manual delta")
        }
        settlement()
        balance(72)
        usage.week?.reset = reset.addingTimeInterval(60)
        rebuildPanel()
        unmarked("automatic renewal")
        settlement()
        usage.week?.reset = reset.addingTimeInterval(1)
        rebuildPanel()
        unmarked("one-second correction")
        settlement()
        balance(72.9)
        rebuildPanel()
        unmarked("different raw value in same display band")
        settlement()
        usage.weekWarning = "模拟警告"
        rebuildPanel()
        unmarked("warning")
        settlement()
        weekLastOK = Date().addingTimeInterval(-quotaStaleAfter - 1)
        rebuildPanel()
        unmarked("stale settlement")
        settlement()
        usage.weekError = "模拟失败"
        rebuildPanel()
        unmarked("failed settlement")
        manual { usage.weekError = nil; weekLastOK = Date(); balance(62) }
        check(lastPanelSnapshot?.flowRefresh == .updated && manualRefreshReceipt?.changedWindows.isEmpty == true
              && view("footer.updatedAt", as: NSTextField.self).stringValue == "刷新已恢复"
              && view("footer.refresh", as: NSButton.self).accessibilityLabel()?.contains("刷新已恢复") == true,
              "successful retry must not manufacture a delta")
        RunLoop.main.run(until: Date().addingTimeInterval(GLMManualRefreshState.receiptDuration + 0.15))
        unmarked("recovery expiry")
        print("GLM continuity: PASS (settled value, time, renewal, failure, warning, stale and retry expiry)")

        usage.tokensToday = .init(totalTokens: 100, totalCalls: 7, byModel: [("A", 35), (" a ", 40), ("B", 80)])
        rebuildPanel()
        let models = lastPanelSnapshot?.usage.today.models ?? []
        check(models.map(\.tokensText) == [Fmt.tokens(80), Fmt.tokens(75)] && models.allSatisfy { $0.share == nil },
              "impossible shares")
        usage.tokensToday?.totalTokens = 155
        rebuildPanel()
        check(lastPanelSnapshot?.usage.today.models.allSatisfy { $0.share != nil } == true, "valid shares lost")
        toggleFlowDetails()
        toggleHistory()
        panelController.view.layoutSubtreeIfNeeded()
        guard let historyCanvas = historyCanvasForFocus, historyCanvas.records.count == 6 else { fail("history canvas") }
        historyCanvas.scrollToVisible(historyCanvas.bounds)
        func hover(_ index: Int) {
            let frames = GLMQuotaHistoryGeometry.columns(width: historyCanvas.bounds.width,
                height: historyCanvas.bounds.height, count: historyCanvas.records.count)
            let point = historyCanvas.convert(CGPoint(x: frames[index].midX, y: frames[index].midY), to: nil)
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0) else { fail("move") }
            historyCanvas.mouseMoved(with: event)
            let label = GLMQuotaCycleDetails.dateLabel(historyCanvas.records[index])
            check(historyCanvas.activeID == historyCanvas.records[index].id
                  && view("history.reading", as: NSTextField.self).stringValue.hasPrefix(label)
                  && (historyCanvas.accessibilityValue() as? String)?.hasPrefix(label) == true, "active ID and label")
        }
        key(historyCanvas, 123, "\u{F702}")
        hover(1)
        key(historyCanvas, 49, " ")
        check(historyCanvas.comparisonID == historyCanvas.records[1].id, "space used stale selection")
        hover(3)
        check(historyCanvas.accessibilityPerformPress() && historyCanvas.comparisonID == historyCanvas.records[3].id,
              "accessibility used stale selection")
        key(chart(), 123, "\u{F702}")
        key(chart(), 49, " ")
        key(bar(), 49, " ")
        check(dailyBaselineDay != nil && historyBrowser.comparisonID != nil && bar().pinned, "three active pins")
        check(handlePanelEscape() && !bar().pinned && dailyBaselineDay != nil && historyBrowser.comparisonID != nil,
              "quota focus")
        check(window.makeFirstResponder(historyCanvas) && handlePanelEscape() && historyBrowser.comparisonID == nil
              && dailyBaselineDay != nil, "history focus")
        check(handlePanelEscape() && dailyBaselineDay == nil && !handlePanelEscape(), "remaining comparison")
        print("GLM continuity: PASS (shares, hover + space, accessibility press, responder-based Esc)")

        func stationary(_ control: NSView) {
            var node: NSView? = control
            while let view = node {
                check(view.layer?.animation(forKey: GLMFlowMotion.prefix + "position") == nil, "moving hit target")
                node = view.superview
            }
        }
        restorePanelReadingPosition(nil)
        toggleFlowPeak()
        stationary(chart())
        showCardSettings()
        guard let editor = cardSettingsEditor else { fail("editor") }
        editor.move(.quota, direction: .down)
        guard let button = findPanelView(editor, identifier: "CardMoveUp.quota") as? NSButton else { fail("move target") }
        stationary(button)
        let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        check(window.contentView?.hitTest(point) === button, "moved checkbox hit")
        button.performClick(nil)
        check(editor.layout.order.first == .quota, "moved button action")
        print("GLM continuity: PASS (stationary controls and live reorder hit test)")
        exit(0)
    }
}
