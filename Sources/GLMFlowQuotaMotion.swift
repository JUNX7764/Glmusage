import AppKit

/// 展示邮箱、订阅文案和四舍五入后的时间都不能用于判断同一窗口。
struct GLMFlowQuotaID: Equatable {
    let connection: UInt64
    let kind: GLMQuotaWindowKind
    let reset: Date
    let limit: Double
    var evidence = GLMQuotaWindowEvidence()
}

/// 成功用卡先于历史队列回调。只在内存中隔离旧余额，不改用卡、库存或周期归因。
struct GLMPanelResetBoundary {
    let confirmedAt: Date
    let baseline: LimitEntry
    let historyID: UUID?
}

extension AppDelegate {
    func notePanelReset(_ kind: GLMQuotaWindowKind, at now: Date) {
        guard let entry = kind == .sevenDay ? usage.week : usage.fiveHour else { return }
        panelResets[kind] = .init(confirmedAt: now, baseline: entry,
                                 historyID: kind == .sevenDay ? historySnapshot?.state.current?.id : nil)
    }

    func quotaWindowEvidence(_ kind: GLMQuotaWindowKind, at now: Date) -> GLMQuotaWindowEvidence {
        // 只信额度成功响应中的 level。订阅名称、显示等级和余额涨跌都不能证明换套餐。
        let fresh = !GLMFreshness.isStale(lastSuccess: planLevelLastOK, hasData: true, now: now, after: quotaStaleAfter)
        let level = fresh && usage.quotaError == nil ? GLMPlanTier.quota(usage.level).title : nil
        let history = kind == .sevenDay ? historySnapshot?.state : nil
        let current = history?.current
        var evidence = GLMQuotaWindowEvidence(level: level, historyID: current?.id)
        // 历史通常等待两次采样。若接口始终未反映重置，最长沿用历史策略的确认期。
        let horizon = GLMQuotaCyclePolicy().confirmationMaxDelay
        if let reset = panelResets[kind], reset.historyID == current?.id,
           now.timeIntervalSince(reset.confirmedAt) <= horizon {
            evidence.awaitingReset = true
        }
        if let history, let current {
            if history.pending?.reason == .redeemed || history.operations.values.contains(where: {
                $0.isWeek && $0.result == .confirmedUsed && $0.attributionProven && $0.baselineCycleID == current.id
                    && $0.responseAt.map { now.timeIntervalSince($0) <= horizon } == true
            }) {
                evidence.awaitingReset = true
            }
        }
        return evidence
    }

    /// 截止变化或明确回补后，第一帧直接落在新值。迟到的用卡前请求不能解除隔离。
    func reconcilePanelReset(_ kind: GLMQuotaWindowKind, entry: LimitEntry?, requestStartedAt: Date) {
        guard let reset = panelResets[kind], requestStartedAt >= reset.confirmedAt,
              let entry, entry.reset != nil else { return }
        if entry.reset != reset.baseline.reset || entry.limit != reset.baseline.limit
            || entry.remaining > reset.baseline.remaining {
            panelResets[kind] = nil
        }
    }
}

extension GLMPanelSnapshot.QuotaCard.Window {
    var flowID: GLMFlowQuotaID? {
        guard let cycle, !cycle.evidence.awaitingReset, !muted, pacePermille != nil, barFill != nil,
              resetPhase == .scheduled || resetPhase == .approaching else { return nil }
        return cycle
    }

    enum Change: Equatable { case replace, amount, renewed, invalidated, recovered, none }

    func change(from old: Self, at now: Date) -> Change {
        guard let cycle, let prior = old.cycle, cycle.connection == prior.connection,
              cycle.kind == prior.kind, cycle.limit == prior.limit,
              cycle.evidence == prior.evidence else { return .replace }
        guard flowID != nil else { return old.flowID != nil ? .invalidated : .none }
        guard cycle.reset == prior.reset else {
            // 服务端修正时间不等于已重置。只在旧窗口已到期且新读数有效时提示换轮。
            let advanced = cycle.reset.timeIntervalSince(prior.reset) > GLMQuotaCyclePolicy().resetJitter
            return advanced && prior.reset <= now && cycle.reset > now ? .renewed : .replace
        }
        guard old.flowID != nil else { return .recovered }
        return old.barFill != barFill || old.percentText != percentText ? .amount : .none
    }
}

extension AppDelegate {
    func flowBar(_ kind: GLMQuotaWindowKind) -> GLMQuotaBar? {
        guard let card = panelCardView(.quota) else { return nil }
        let role = kind == .fiveHour ? "fiveHour" : "sevenDay"
        return findPanelView(card, identifier: "GLMRole.quota." + role) as? GLMQuotaBar
    }

    func pinFlowReading(_ id: GLMFlowQuotaID?) {
        pinnedFlowReading = id
        for kind in [GLMQuotaWindowKind.fiveHour, .sevenDay] {
            flowBar(kind)?.setPinned(id?.kind == kind)
        }
    }

    func validateFlowReading(_ snapshot: GLMPanelSnapshot) {
        guard let id = pinnedFlowReading else { return }
        let window = id.kind == .fiveHour ? snapshot.quota.fiveHour : snapshot.quota.week
        if !snapshot.isFlow || !snapshot.displayedCards.contains(.quota)
            || id != window.flowID || window.comparison == nil {
            pinnedFlowReading = nil
        }
    }
}

extension AppDelegate {
    func bindFlowReading(_ bar: GLMQuotaBar, window: GLMPanelSnapshot.QuotaCard.Window, reset: NSTextField) {
        guard let id = window.flowID, window.comparison != nil else { return }
        bar.onPin = { [weak self, weak bar] active in
            guard let self, let bar, self.panelDisplayed, self.flowBar(id.kind) === bar,
                  bar.window === self.panelController.view.window else { return false }
            // 按下到松开之间也可能过期、切连接或收到新回调，不能只检查旧视图是否还在树上。
            let snapshot = self.currentPanelSnapshot()
            let live = id.kind == .fiveHour ? snapshot.quota.fiveHour : snapshot.quota.week
            guard live.flowID == id, live.comparison != nil, live.percentText == window.percentText else {
                self.rebuildPanel()
                return false
            }
            self.pinFlowReading(active ? id : nil)
            return true
        }
        let normal = reset.attributedStringValue
        bar.onPinChanged = { [weak reset] active in
            guard let reset else { return }
            let text = NSMutableAttributedString(string: "")
            if active, let symbol = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "已固定")?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .medium)) {
                let attachment = NSTextAttachment()
                attachment.image = symbol
                text.append(NSAttributedString(attachment: attachment))
                text.append(NSAttributedString(string: " "))
            }
            text.append(normal)
            reset.attributedStringValue = text
        }
        bar.setPinned(pinnedFlowReading == id)
    }
}
