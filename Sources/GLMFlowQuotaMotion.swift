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
    var baseline: LimitEntry?
    let historyID: UUID?
    var lastRequest: Date?
}

private extension GLMQuotaCycleState {
    // 180 秒只约束候选采样之间的间隔，已归属的成功操作在基准轮结束前一直有效。
    var currentWeekReset: Date? {
        guard let id = current?.id else { return nil }
        return operations.values.lazy.filter {
            $0.isWeek && $0.result == .confirmedUsed && $0.attributionProven && $0.baselineCycleID == id
        }.compactMap(\.responseAt).max()
    }
}

extension AppDelegate {
    func notePanelReset(_ kind: GLMQuotaWindowKind, at now: Date, tracksHistory: Bool = true) {
        let week = kind == .sevenDay
        panelResets[kind] = .init(confirmedAt: now, baseline: week ? usage.week : usage.fiveHour,
                                 historyID: week && tracksHistory ? historySnapshot?.state.current?.id : nil)
    }

    func quotaWindowEvidence(_ kind: GLMQuotaWindowKind, at now: Date) -> GLMQuotaWindowEvidence {
        // 官方等级可能比展示枚举更新。只规范空白和大小写，不借用订阅名称或展示标签。
        let fresh = !GLMFreshness.isStale(lastSuccess: planLevelLastOK, hasData: true, now: now, after: quotaStaleAfter)
        let level = fresh && usage.quotaError == nil
            ? usage.level?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() : nil
        let history = kind == .sevenDay ? historySnapshot?.state : nil
        let awaiting = panelResets[kind] != nil || history?.pending?.reason == .redeemed || history?.currentWeekReset != nil
        return .init(level: level?.isEmpty == false ? level : nil, historyID: history?.current?.id, awaitingReset: awaiting)
    }

    /// 额度与历史分开交付。只有周期已切换，且面板也收到了该轮的有效读数，才能重新比较。
    func reconcilePanelHistory() {
        guard let reset = panelResets[.sevenDay], let id = reset.historyID,
              let current = historySnapshot?.state.current, current.id != id,
              let request = reset.lastRequest, request >= current.lastObservation.requestStartedAt else { return }
        panelResets[.sevenDay] = nil
    }

    func reconcilePanelReset(_ kind: GLMQuotaWindowKind, entry: LimitEntry?, requestStartedAt: Date) {
        // 切回已有分区时，内存历史可能是唯一的归属证据，同样要等额度和历史对齐。
        if kind == .sevenDay, panelResets[kind] == nil, let confirmed = historySnapshot?.state.currentWeekReset {
            notePanelReset(kind, at: confirmed)
        }
        guard var reset = panelResets[kind], requestStartedAt >= reset.confirmedAt,
              let entry, let deadline = entry.reset, deadline > requestStartedAt,
              entry.isFiveHour == (kind == .fiveHour), entry.limit.isFinite, entry.limit > 0,
              (0...entry.limit).contains(entry.remaining) else { return }
        if reset.historyID != nil {
            panelResets[kind]?.lastRequest = requestStartedAt
            reconcilePanelHistory()
            return
        }
        // 5H 和没有历史基准的周卡独立核对。先到的普通消耗只更新余额低点，不能当作回补。
        if let baseline = reset.baseline {
            let moved = baseline.reset.map {
                abs(deadline.timeIntervalSince($0)) > GLMQuotaCyclePolicy().resetJitter
            } ?? false
            if moved || entry.limit != baseline.limit || entry.remaining > baseline.remaining {
                panelResets[kind] = nil
                return
            }
        }
        let originalDeadline = reset.baseline?.reset
        reset.baseline = entry
        reset.baseline?.reset = originalDeadline ?? deadline
        panelResets[kind] = reset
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
