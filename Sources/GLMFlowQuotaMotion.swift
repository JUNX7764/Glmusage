import AppKit

/// 只保留连接代次和官方窗口边界。展示邮箱、套餐文案和四舍五入后的时间都不能用于判断同一窗口。
struct GLMFlowQuotaID: Equatable {
    let connection: UInt64
    let kind: GLMQuotaWindowKind
    let reset: Date
    let limit: Double
}

extension GLMPanelSnapshot.QuotaCard.Window {
    var flowID: GLMFlowQuotaID? {
        guard let cycle, !muted, pacePermille != nil, barFill != nil,
              resetPhase == .scheduled || resetPhase == .approaching else { return nil }
        return cycle
    }

    enum Change: Equatable { case replace, amount, renewed, invalidated, recovered, none }

    func change(from old: Self, at now: Date) -> Change {
        guard let cycle, let prior = old.cycle, cycle.connection == prior.connection,
              cycle.kind == prior.kind, cycle.limit == prior.limit else { return .replace }
        guard flowID != nil else { return old.flowID != nil ? .invalidated : .none }
        guard cycle.reset == prior.reset else {
            // 服务端修正时间不等于已重置。只在旧窗口已到期且新读数有效时提示换轮。
            return prior.reset <= now && cycle.reset > now ? .renewed : .replace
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
            guard let self, let bar, self.flowBar(id.kind) === bar else { return }
            self.pinFlowReading(active ? id : nil)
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
