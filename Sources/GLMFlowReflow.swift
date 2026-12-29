import AppKit

/// 记录旧树中正在阅读的几何位置，布局完成后只对移动过的行施加反向偏移。
/// 不抓屏、不保存视图，旧账号的内容也不会被绘制在新树上。
struct GLMFlowReflow {
    private let old: GLMPanelSnapshot
    private var tops: [GLMPanelCardID: CGFloat] = [:]
    private var usageRows: [String: CGFloat] = [:]
    private var levels: [GLMQuotaWindowKind: Double] = [:]
    private let rearranging: Bool

    init?(_ app: AppDelegate, to next: GLMPanelSnapshot) {
        app.validateFlowReading(next)
        guard next.isFlow, let previous = app.lastPanelSnapshot, previous.isFlow,
              app.panelDisplayed, GLMFlowMotion.allowed(app.panelRoot) else { return nil }
        old = previous
        rearranging = previous.containsStructuralChange(to: next)
            || previous.flowPeakExpanded != next.flowPeakExpanded
            || previous.resetCards.expanded != next.resetCards.expanded
        if previous.quota != next.quota {
            for kind in [GLMQuotaWindowKind.fiveHour, .sevenDay] {
                levels[kind] = app.flowBar(kind)?.displayedRemaining
            }
        }
        guard rearranging, !previous.isSecondaryPage else { return }
        for id in old.displayedCards {
            guard let card = app.panelCardView(id) else { continue }
            tops[id] = card.frame.minY - app.panelScroll.contentView.bounds.minY
            if id == .usage {
                for row in card.content.arrangedSubviews {
                    if let key = row.identifier?.rawValue { usageRows[key] = row.frame.minY }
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
        if old.accountEmail != next.accountEmail {
            motion.enter(app.findPanelView(app.panelHeaderSlot, identifier: "GLMRole.header.account"), x: -3)
        }
        if old.flowRefresh != next.flowRefresh {
            motion.enter(footer("refresh"), y: 2, opacity: 0.32)
            motion.enter(footer("updatedAt") ?? footer("failureDetails") ?? footer("retry"), y: 2)
        }
        if old.material != next.material {
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                motion.enter(app.flowBodyGlass ?? app.panelBackground, opacity: 0.76)
            }
        }
        if old.isSecondaryPage != next.isSecondaryPage || old.showingCardSettings != next.showingCardSettings {
            motion.enter(app.panelRoot, x: next.isSecondaryPage ? 18 : -12)
            return
        }
        guard !next.isSecondaryPage else { return }
        if old.updateButtonVisible != next.updateButtonVisible || old.updateConfirmation != next.updateConfirmation
            || old.updateProgressActive != next.updateProgressActive {
            motion.enter(app.panelRoot.arrangedSubviews.first, y: -4)
            motion.enter(app.findPanelView(app.panelHeaderSlot, identifier: "GLMRole.footer.version"), y: 2)
        }
        if old.quota != next.quota {
            animateQuota(app, next: next)
        }
        if old.peak.isPeak != next.peak.isPeak {
            motion.enter(app.findPanelView(app.panelRoot, identifier: "GLMRole.peak.next"), y: 2)
        }
        if old.history.browser.pageAnchorID != next.history.browser.pageAnchorID {
            let earlier = next.history.browser.visibleRange(next.history.records).lowerBound
                < old.history.browser.visibleRange(old.history.records).lowerBound
            motion.enter(app.historyCanvasForFocus, x: earlier ? -9 : 9)
        }
        guard rearranging else { return }
        if old.flowSummary != next.flowSummary {
            motion.enter(footer("details"), y: next.flowSummary ? -2 : 2)
        }
        for id in next.displayedCards {
            guard let card = app.panelCardView(id) else { continue }
            let y = card.frame.minY - app.panelScroll.contentView.bounds.minY
            guard y < app.panelScroll.contentView.bounds.height, y + card.bounds.height > 0 else { continue }
            guard let prior = tops[id] else {
                motion.enter(card, y: 8, opacity: 0.18)
                continue
            }
            // 大幅滚动和收起明细跨越多个区块时，不让原来屏外的按钮穿过当前命中区域。
            let delta = prior - y
            if abs(delta) < app.panelScroll.contentView.bounds.height {
                motion.offset(card, y: min(56, max(-56, delta)))
            }
            if id == .usage, old.structure.modelExpandedWindows != next.structure.modelExpandedWindows {
                for row in card.content.arrangedSubviews {
                    guard let key = row.identifier?.rawValue else { continue }
                    if let start = usageRows[key] {
                        motion.offset(row, y: start - row.frame.minY)
                    } else { motion.enter(row, y: -5, opacity: 0.12) }
                }
            }
            if expanded(id, in: old) != expanded(id, in: next) {
                let expanded = expanded(id, in: next)
                if let arrow = app.findPanelView(card, identifier: "GLMFlowDisclosure") {
                    motion.animate(arrow.layer, "transform.rotation.z", from: expanded ? Double.pi / 2 : -Double.pi / 2,
                                   to: 0, duration: motion.content, additive: true)
                }
                if expanded {
                    for row in card.content.arrangedSubviews.dropFirst() { motion.enter(row, y: -5, opacity: 0.2) }
                } else { motion.enter(card.content.arrangedSubviews.first, opacity: 0.7) }
            }
            if id == .speed || id == .cache {
                let from = (id == .speed ? old.speed : old.cache).period
                let to = (id == .speed ? next.speed : next.cache).period
                guard from != to else { continue }
                if let lens = app.findPanelView(card, identifier: "GLMFlowPeriodLens") {
                    let distance = CGFloat(from.rawValue - to.rawValue) * (lens.bounds.width + 2)
                    motion.offset(lens, x: distance)
                }
                for row in card.content.arrangedSubviews.dropFirst() {
                    motion.enter(row, x: to.rawValue > from.rawValue ? 6 : -6, opacity: 0.21)
                }
            }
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
            if emphasize || change == .renewed {
                GLMFlowMotion.enter(percent, y: -4, opacity: 0.24)
                if change == .renewed { GLMFlowMotion.enter(bar, opacity: 0.36) }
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
