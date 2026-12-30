import AppKit

/// 记录旧树的阅读位置。交互区域只在新位置淡入，位移仅用于装饰层。
/// 不抓屏、不保存视图，旧账号的内容也不会被绘制在新树上。
struct GLMFlowReflow {
    private let old: GLMPanelSnapshot
    private var tops: [GLMPanelCardID: CGFloat] = [:]
    private var bottoms: [GLMPanelCardID: GLMCardMotion.Edge] = [:]
    private var usageRows: Set<String> = []
    private var levels: [GLMQuotaWindowKind: Double] = [:]
    private var lensPositions: [GLMPanelCardID: CGFloat] = [:]
    private var chartStart: TimeInterval?
    private var markStart: TimeInterval?
    private var barStarts: [GLMQuotaWindowKind: TimeInterval] = [:]
    private var detailsRotation: CGFloat = 0
    private var disclosureTurns: [GLMPanelCardID: (angle: CGFloat, scale: CGFloat)] = [:]
    private let rearranging: Bool

    private static func currentTurn(_ arrow: NSView?) -> (angle: CGFloat, scale: CGFloat)? {
        // 同一事务内再次切换时，新图层可能还没有呈现帧，用上次起点接续。
        guard let layer = arrow?.layer,
              let turn = layer.animation(forKey: GLMFlowMotion.prefix + "transform") as? CABasicAnimation,
              let t = layer.presentation()?.transform ?? (turn.fromValue as? NSValue)?.caTransform3DValue,
              !CATransform3DIsIdentity(t) else { return nil }
        return (atan2(t.m12, t.m11), hypot(t.m11, t.m12))
    }

    init?(_ app: AppDelegate, to next: GLMPanelSnapshot) {
        app.validateFlowReading(next)
        guard let previous = app.lastPanelSnapshot,
              app.panelDisplayed, GLMFlowMotion.allowed(app.panelRoot) else { return nil }
        old = previous
        rearranging = previous.containsStructuralChange(to: next)
            || previous.flowPeakExpanded != next.flowPeakExpanded
            || previous.resetCards.expanded != next.resetCards.expanded
        let sameScene = previous.design == next.design && previous.connection == next.connection
            && previous.accountEmail == next.accountEmail && previous.accountEmailIsZCode == next.accountEmailIsZCode
            && previous.material == next.material
        defer {
            // 先逐卡采样，再一次移除旧树中所有折叠光线。其他装饰与控件不受影响。
            if rearranging || !sameScene {
                for line in GLMCardMotion.lines(in: app) { line.removeFromSuperlayer() }
            }
        }
        if previous.connection == next.connection && previous.design == next.design && previous.quota != next.quota {
            for kind in [GLMQuotaWindowKind.fiveHour, .sevenDay] {
                levels[kind] = app.flowBar(kind)?.displayedRemaining
            }
            // 悬停期间同一轮额度更新会重建整张卡。沿用起点，避免截断或从头聚合。
            if !rearranging, sameScene, previous.hasFlowQuotaHeader, next.hasFlowQuotaHeader,
               let id = previous.quota.fiveHour.flowID, next.quota.fiveHour.flowID == id {
                let mark = app.findPanelView(app.panelRoot, identifier: "GLMRole.flow.mark") as? GLMFlowMark
                markStart = mark?.reveal.startedAt
            }
        }
        guard rearranging, !previous.isSecondaryPage else { return }
        // 快速进入明细时，不能让正在长出的同一张图突然跳到满高。只交接起始时刻。
        if previous.flowSummary != next.flowSummary, sameScene {
            if previous.daily == next.daily, previous.showsExpandedDaily, next.showsExpandedDaily {
                let canvas = app.findPanelView(app.panelRoot, identifier: "GLMRole.daily.canvas") as? GLMDailyChartCanvas
                chartStart = canvas?.reveal.startedAt
            }
            if previous.hasFlowQuotaHeader == next.hasFlowQuotaHeader {
                for (a, b) in [(previous.quota.fiveHour, next.quota.fiveHour), (previous.quota.week, next.quota.week)]
                    where a.cycle == b.cycle && a.barFill == b.barFill && a.muted == b.muted {
                    barStarts[b.kind] = app.flowBar(b.kind)?.reveal.startedAt
                    if b.kind == .fiveHour {
                        let mark = app.findPanelView(app.panelRoot, identifier: "GLMRole.flow.mark") as? GLMFlowMark
                        markStart = mark?.reveal.startedAt
                    }
                }
            }
        }
        if previous.flowSummary != next.flowSummary,
           let button = app.findPanelView(app.panelFooterSlot, identifier: "GLMRole.footer.details"),
           let turn = Self.currentTurn(app.findPanelView(button, identifier: "GLMActionSymbol")) {
            detailsRotation = turn.angle
        }
        for id in old.displayedCards {
            guard let card = app.panelCardView(id) else { continue }
            tops[id] = card.frame.minY - app.panelScroll.contentView.bounds.minY
            let toggled = expanded(id, in: old) != expanded(id, in: next)
            if sameScene && ((id == .daily && previous.flowSummary != next.flowSummary) || toggled) {
                bottoms[id] = GLMCardMotion.bottom(card, in: app)
            }
            if toggled {
                disclosureTurns[id] = Self.currentTurn(app.findPanelView(card, identifier: "GLMFlowDisclosure"))
            }
            if id == .speed || id == .cache,
               let lens = app.findPanelView(card, identifier: "GLMFlowPeriodLens") as? GLMPeriodLens {
                lensPositions[id] = lens.displayedX
            }
            if id == .usage {
                for row in card.content.arrangedSubviews {
                    if let key = row.identifier?.rawValue { usageRows.insert(key) }
                }
            }
        }
    }

    func apply(_ app: AppDelegate, _ next: GLMPanelSnapshot) {
        guard GLMFlowMotion.allowed(app.panelRoot) else { return }
        let motion = GLMFlowMotion.self
        func footer(_ role: String) -> NSView? {
            app.findPanelView(app.panelFooterSlot, identifier: "GLMRole.footer." + role)
        }
        if old.design != next.design || old.connection != next.connection
            || old.isSecondaryPage != next.isSecondaryPage || old.showingCardSettings != next.showingCardSettings {
            // 只对落定后的新视图做入场。不抓旧树，不从另一个连接或另一种布局的额度开始插值。
            app.animatePanelSwitch()
            return
        }
        if old.accountEmail != next.accountEmail || old.planTier != next.planTier {
            motion.enter(app.panelHeaderSlot, opacity: 0.55)
            motion.enter(app.findPanelView(app.panelHeaderSlot, identifier: "GLMRole.header.account"), x: -4)
        }
        if old.flowRefresh != next.flowRefresh || old.refreshReceipt != next.refreshReceipt {
            let refresh = footer("refresh")
            let status = footer("updatedAt") ?? footer("failureDetails") ?? footer("retry")
            motion.enter(status, opacity: 0.45)
            if next.flowRefresh != .idle {
                motion.pulse(refresh, color: next.flowRefresh == .failure ? .systemOrange : GLMPeakTint.accent)
                if let refresh {
                    let icon = app.findPanelView(refresh, identifier: "GLMActionSymbol")
                    motion.turn(icon, radians: next.isFlow ? -0.4 : -1.6, scale: 0.66, duration: motion.geometry)
                }
            }
        }
        if old.material != next.material && !motion.solid {
            motion.enter(app.flowBodyGlass ?? app.panelBackground, opacity: 0.76)
            motion.enter(app.panelRoot, opacity: 0.66)
        }
        guard !next.isSecondaryPage else { return }
        if old.updateButtonVisible != next.updateButtonVisible || old.updateConfirmation != next.updateConfirmation
            || old.updateProgressActive != next.updateProgressActive {
            motion.enter(app.panelRoot.arrangedSubviews.first)
            motion.enter(app.findPanelView(app.panelHeaderSlot, identifier: "GLMRole.footer.version") ?? footer("version"))
        }
        if old.quota != next.quota {
            animateQuota(app, next: next)
        }
        if let markStart, let mark = app.findPanelView(app.panelRoot, identifier: "GLMRole.flow.mark") as? GLMFlowMark,
           !mark.isIlluminated {
            mark.illuminate(continuing: markStart)
        }
        if old.peak.isPeak != next.peak.isPeak {
            motion.enter(app.findPanelView(app.panelRoot, identifier: "GLMRole.peak.next"), y: 2)
        }
        if old.history.browser.pageAnchorID != next.history.browser.pageAnchorID {
            if let graph = app.historyCanvasForFocus {
                graph.reveal.start(in: graph)
                motion.enter(graph)
            }
        }
        if old.daily.visibleDays != next.daily.visibleDays {
            app.revealDailyChart()
            motion.pulse(app.findPanelView(app.panelRoot, identifier: "GLMRole.daily.range"), color: GLMFlowPalette.accent)
        }
        guard rearranging else { return }
        if old.flowSummary != next.flowSummary, let details = footer("details") {
            if let chartStart, let chart = app.findPanelView(app.panelRoot, identifier: "GLMRole.daily.canvas") as? GLMDailyChartCanvas {
                chart.reveal.start(in: chart, continuing: chartStart)
            }
            for (kind, start) in barStarts { app.flowBar(kind)?.illuminate(continuing: start) }
            motion.pulse(details, color: GLMFlowPalette.accent)
            // 新箭头与旧箭头的静止朝向相反。把上一帧换算到新符号，再沿最短路径回正。
            let angle = detailsRotation + (next.flowSummary ? -.pi : .pi)
            motion.turn(app.findPanelView(details, identifier: "GLMActionSymbol"),
                        radians: atan2(sin(angle), cos(angle)))
        }
        var entering = 0
        for id in next.displayedCards {
            guard let card = app.panelCardView(id) else { continue }
            let y = card.frame.minY - app.panelScroll.contentView.bounds.minY
            guard y < app.panelScroll.contentView.bounds.height, y + card.bounds.height > 0 else { continue }
            guard let prior = tops[id] else {
                let delay = Double(min(entering, 4)) * motion.stagger
                GLMCardMotion.reveal(card, delay: delay)
                motion.enter(card.content, opacity: 0.32, duration: motion.geometry, delay: delay)
                app.revealPlot(id, delay: delay)
                entering += 1
                continue
            }
            if abs(prior - y) > 0.5 { motion.enter(card.content, opacity: 0.72) }
            if let bottom = bottoms[id] {
                GLMCardMotion.join(card, from: bottom, in: app)
                if id == .daily, old.flowSummary, !next.flowSummary, next.showsExpandedDaily,
                   let strip = card.content.arrangedSubviews.last as? GLMComparisonStrip {
                    motion.enter(strip, opacity: 0.24, duration: motion.geometry)
                }
            }
            if id == .usage, old.structure.modelExpandedWindows != next.structure.modelExpandedWindows {
                let toggled = old.structure.modelExpandedWindows.symmetricDifference(next.structure.modelExpandedWindows)
                for index in toggled {
                    motion.pulse(app.findPanelView(card, identifier: "GLMRole.usage.window.\(index)"), color: GLMPeakTint.accent)
                }
                revealRows(card.content.arrangedSubviews.filter { row in
                    guard let key = row.identifier?.rawValue else { return false }
                    return !usageRows.contains(key)
                })
            }
            if expanded(id, in: old) != expanded(id, in: next) {
                let expanded = expanded(id, in: next)
                let arrow = app.findPanelView(card, identifier: "GLMFlowDisclosure")
                // 右、下两个静止字形相差 90°。换算到新字形时保留在途缩放。
                let priorTurn = disclosureTurns[id]
                let angle = (priorTurn?.angle ?? 0) + (expanded ? .pi / 2 : -.pi / 2)
                motion.turn(arrow, radians: angle, scale: priorTurn?.scale ?? 0.8)
                if expanded {
                    revealRows(Array(card.content.arrangedSubviews.dropFirst()))
                    app.revealPlot(id, delay: motion.stagger)
                } else {
                    motion.enter(card.content.arrangedSubviews.first, opacity: 0.58)
                }
            }
            if id == .speed || id == .cache {
                let from = (id == .speed ? old.speed : old.cache).period
                let to = (id == .speed ? next.speed : next.cache).period
                guard from != to else { continue }
                if let lens = app.findPanelView(card, identifier: "GLMFlowPeriodLens") as? GLMPeriodLens,
                   let x = lensPositions[id] {
                    lens.select(from: x)
                    motion.pulse(lens, color: GLMFlowPalette.accent)
                }
                revealRows(Array(card.content.arrangedSubviews.dropFirst(next.isFlow ? 1 : 2)))
            }
        }
    }

    private func revealRows(_ rows: [NSView]) {
        for (index, row) in rows.enumerated() where !row.visibleRect.isEmpty {
            GLMFlowMotion.enter(row, opacity: 0.28, delay: Double(min(index, 4)) * GLMFlowMotion.stagger)
        }
    }

    private func expanded(_ id: GLMPanelCardID, in s: GLMPanelSnapshot) -> Bool {
        switch id {
        case .quota: return true
        case .peak: return s.flowPeakExpanded
        case .daily: return s.showsExpandedDaily
        case .resetCards: return s.resetCards.expanded
        case .history: return s.structure.historyExpanded
        case .usage: return s.structure.tokenExpanded
        case .speed, .cache, .mcp: return s.layout.expandedDetails.contains(id)
        }
    }

    private func animateQuota(_ app: AppDelegate, next: GLMPanelSnapshot) {
        guard let quota = app.panelCardView(.quota), old.hasFlowQuotaHeader == next.hasFlowQuotaHeader else { return }
        let mark = app.findPanelView(quota, identifier: "GLMRole.flow.mark") as? GLMFlowMark
        for (role, a, b) in [("fiveHour", old.quota.fiveHour, next.quota.fiveHour),
                             ("sevenDay", old.quota.week, next.quota.week)] {
            guard let bar = app.flowBar(b.kind) else { continue }
            let change = b.change(from: a, at: Date())
            let percent = app.findPanelView(quota, identifier: "GLMRole.quota." + role + ".percent")
            if change == .amount || (change == .none && b.flowID != nil) {
                bar.continueFill(from: levels[b.kind])
            }
            let emphasize = !a.emphasized && b.emphasized && b.flowID != nil && b.flowID == a.flowID
            if (change == .amount && a.percentText != b.percentText) || emphasize || change == .renewed {
                GLMFlowMotion.enter(percent, y: change == .amount && b.bandPercent < a.bandPercent ? -4 : 4,
                                    opacity: 0.42, duration: GLMFlowMotion.geometry)
            }
            if emphasize || change == .renewed {
                bar.illuminate()
                if b.kind == .fiveHour { mark?.illuminate() }
            }
            if b.kind == .fiveHour, let mark {
                if change == .invalidated {
                    GLMFlowMotion.animate(mark.layer, "opacity", from: 1, to: mark.alphaValue, duration: GLMFlowMotion.content)
                } else if change == .recovered {
                    GLMFlowMotion.enter(mark, y: 3, opacity: 0.44)
                }
            }
        }
    }
}

extension AppDelegate {
    /// 开窗只恢复正在进行的刷新和更新指示，卡片、读数、图表和标志直接显示最终状态。
    func syncPanelIndicators() {
        let refresh = findPanelView(panelFooterSlot, identifier: "GLMRole.footer.refresh") as? GLMIconAction
        refresh?.syncBusyIndicator()
        (panelRoot.arrangedSubviews.first as? UpdateProgressRowView)?.sync()
    }

    /// 仅在已打开的面板内切换样式、连接或页面时分层展示新内容。
    fileprivate func animatePanelSwitch() {
        syncPanelIndicators()
        let motion = GLMFlowMotion.self
        guard motion.allowed(panelController.view) else { return }
        motion.enter(panelHeaderSlot, opacity: 0.52)
        motion.enter(panelFooterSlot, opacity: 0.60, delay: motion.stagger * 2)
        var index = 0
        for view in panelRoot.arrangedSubviews where !view.visibleRect.isEmpty {
            let delay = Double(min(index, 5)) * motion.stagger
            if let card = view as? GLMPanelCard {
                GLMCardMotion.reveal(card, delay: delay)
                motion.enter(card.content, opacity: panelDesign == .flow ? 0.38 : 0.48,
                             duration: motion.geometry, delay: delay)
                if let raw = card.identifier?.rawValue.split(separator: ".").last,
                   let id = GLMPanelCardID(rawValue: String(raw)) {
                    revealPlot(id, delay: delay)
                }
            } else if let editor = view as? GLMCardSettingsView {
                editor.revealRows()
            } else {
                motion.enter(view, opacity: 0.52, delay: delay)
            }
            index += 1
        }
    }

    fileprivate func revealDailyChart(delay: TimeInterval = 0) {
        if let canvas = findPanelView(panelRoot, identifier: "GLMRole.daily.canvas") as? GLMDailyChartCanvas {
            canvas.reveal.start(in: canvas, delay: delay)
        }
    }

    fileprivate func revealPlot(_ id: GLMPanelCardID, delay: TimeInterval) {
        switch id {
        case .quota:
            for (index, role) in ["fiveHour", "sevenDay"].enumerated() {
                let kind: GLMQuotaWindowKind = index == 0 ? .fiveHour : .sevenDay
                flowBar(kind)?.illuminate(delay: delay + Double(index) * GLMFlowMotion.stagger * 2)
                let percent = findPanelView(panelRoot, identifier: "GLMRole.quota." + role + ".percent")
                GLMFlowMotion.enter(percent, y: index == 0 && panelDesign == .flow ? 7 : 3,
                                    opacity: 0.50, duration: GLMFlowMotion.geometry)
            }
            if let mark = findPanelView(panelRoot, identifier: "GLMRole.flow.mark") as? GLMFlowMark {
                mark.illuminate()
            }
        case .daily: revealDailyChart(delay: delay)
        case .history:
            if let graph = historyCanvasForFocus { graph.reveal.start(in: graph, delay: delay) }
        default: break
        }
    }
}
