import AppKit

extension AppDelegate {
    /// 两个窗口使用同一份额度快照。Logo 只读取 5 小时窗口，周余额另行标记。
    func makeFlowQuota(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.quota)
        let narrow = panelContentWidth < 320
        let highContrast = s.material.increasedContrast
        let secondary = highContrast ? NSColor.white : GLMFlowPalette.secondary
        card.content.spacing = 6

        func label(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular,
                   _ color: NSColor = .white) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: size, weight: weight)
            field.textColor = color
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }

        func percent(_ w: GLMPanelSnapshot.QuotaCard.Window, role: String, size: CGFloat) -> NSTextField {
            let color = w.muted || w.barFill == nil ? secondary.withAlphaComponent(0.81)
                : w.emphasized ? GLMFlowPalette.mint : .white
            let text = w.percentText as NSString
            let value = NSMutableAttributedString(string: w.percentText, attributes: [
                .foregroundColor: color,
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold),
                .kern: -size * 0.03])
            if text.hasSuffix("%") {
                value.addAttribute(.kern, value: 1.5, range: NSRange(location: text.length - 2, length: 1))
                value.addAttributes([.font: NSFont.systemFont(ofSize: size * 0.53, weight: .medium), .kern: 0],
                                    range: NSRange(location: text.length - 1, length: 1))
            }
            let field = NSTextField(labelWithAttributedString: value)
            field.identifier = .init("GLMRole.quota.\(role).percent")
            field.setContentCompressionResistancePriority(.required, for: .horizontal)
            field.setAccessibilityLabel((w.emphasized ? "已更新，" : "") + w.percentText)
            return field
        }

        func reset(_ w: GLMPanelSnapshot.QuotaCard.Window, role: String) -> NSTextField {
            let field = label(w.resetText, narrow ? 11 : 11.5, w.resetPhase == .approaching ? .medium : .regular,
                              w.resetPhase == .approaching ? GLMFlowPalette.mint : secondary)
            field.identifier = .init("GLMRole.quota.\(role).reset")
            field.setAccessibilityLabel(w.resetText)
            field.toolTip = w.resetOriginalText
            return field
        }

        func track(_ w: GLMPanelSnapshot.QuotaCard.Window, role: String, name: String) -> GLMQuotaBar {
            let bar = GLMQuotaBar(name: name, window: w, flow: true)
            bar.identifier = .init("GLMRole.quota.\(role)")
            let area = GLMQuotaInteractionStack(progress: bar)
            area.addArrangedSubview(bar)
            bar.widthAnchor.constraint(equalTo: area.widthAnchor).isActive = true
            addCardContent(area, to: card)
            return bar
        }

        func note(_ text: String?, color: NSColor = GLMFlowPalette.amber, role: String? = nil) {
            guard let text, !text.isEmpty else { return }
            let field = panelLabel(text, size: 11, color: color)
            if let role { field.identifier = .init("GLMRole.quota.\(role).paceWarning") }
            addCardContent(field, to: card)
        }

        func status(_ w: GLMPanelSnapshot.QuotaCard.Window, role: String) {
            if w.resetPhase == .elapsed { note(w.remainingLine, color: secondary) }
            note(w.lastOKLine ?? w.errorLine, color: w.lastOKLine == nil ? GLMFlowPalette.warning : secondary)
            note(w.warningLine)
            note(w.staleLine)
        }

        let five = s.quota.fiveHour
        let first = NSView()
        let mark = GLMFlowMark(window: five, highContrast: highContrast)
        mark.identifier = .init("GLMRole.flow.mark")
        let title = label(five.muted && five.barFill != nil ? "5 小时上次剩余" : "5 小时剩余",
                          narrow ? 13 : 14, .medium)
        let reading = percent(five, role: "fiveHour", size: narrow ? 48 : 57)
        let normalCredit = five.resetPhase == .elapsed ? "上个窗口已结束" : five.remainingLine ?? "暂无数据"
        let credits = label(normalCredit, narrow ? 11.5 : 12.5, .medium, secondary)
        credits.identifier = .init("GLMRole.quota.fiveHour.balance")
        credits.toolTip = normalCredit
        let time = reset(five, role: "fiveHour")
        let height: CGFloat = narrow ? 112 : 129
        for v in [mark, title, reading, credits, time] {
            v.translatesAutoresizingMaskIntoConstraints = false
            first.addSubview(v)
        }
        for v in [title, reading, credits, time] {
            v.leadingAnchor.constraint(equalTo: first.leadingAnchor).isActive = true
            v.trailingAnchor.constraint(lessThanOrEqualTo: first.trailingAnchor,
                                        constant: narrow ? -93 : -116).isActive = true
        }
        NSLayoutConstraint.activate([
            first.heightAnchor.constraint(equalToConstant: height),
            title.topAnchor.constraint(equalTo: first.topAnchor),
            reading.topAnchor.constraint(equalTo: title.bottomAnchor, constant: narrow ? 0 : 2),
            time.bottomAnchor.constraint(equalTo: first.bottomAnchor),
            credits.bottomAnchor.constraint(equalTo: time.topAnchor, constant: -3),
            mark.centerYAnchor.constraint(equalTo: first.centerYAnchor),
            mark.trailingAnchor.constraint(equalTo: first.trailingAnchor, constant: 17),
            mark.widthAnchor.constraint(equalToConstant: narrow ? 149 : 177),
            mark.heightAnchor.constraint(equalToConstant: narrow ? 116 : 140)
        ])
        addCardContent(first, to: card)
        let bar = track(five, role: "fiveHour", name: "5 小时")
        if let comparison = five.comparison {
            let originalTitle = title.stringValue
            bar.onInteraction = { [weak title, weak credits] inspecting in
                title?.stringValue = inspecting ? comparison.allowanceText : originalTitle
                credits?.stringValue = inspecting ? comparison.statusText : normalCredit
                credits?.textColor = inspecting ? five.flowDeltaTint : secondary
            }
        }
        note(five.persistentPaceWarning, color: GLMFlowPalette.warning, role: "fiveHour")
        status(five, role: "fiveHour")

        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = GLMFlowPalette.divider.cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        addCardContent(line, to: card)
        card.content.setCustomSpacing(10, after: line)
        let week = s.quota.week
        let weekHead = panelRow()
        weekHead.spacing = narrow ? 5 : 8
        let weekTitle = label(week.muted && week.barFill != nil ? "7 天上次剩余" : "7 天剩余",
                              narrow ? 12 : 13, .medium, secondary)
        weekTitle.setContentCompressionResistancePriority(.required, for: .horizontal)
        let weekTime = reset(week, role: "sevenDay")
        weekTime.alignment = .right
        let weekValue = percent(week, role: "sevenDay", size: narrow ? 22 : 26)
        let width = panelContentWidth - 2 * GLMFlowPalette.inset
        let timeBelow = weekTitle.intrinsicContentSize.width + weekTime.intrinsicContentSize.width
            + weekValue.intrinsicContentSize.width + 3 * weekHead.spacing > width
        weekHead.addArrangedSubview(weekTitle)
        weekHead.addArrangedSubview(weekValue)
        weekHead.addArrangedSubview(panelSpacer())
        if !timeBelow { weekHead.addArrangedSubview(weekTime) }
        addCardContent(weekHead, to: card)
        if timeBelow {
            weekTime.alignment = .left
            addCardContent(weekTime, to: card)
        }
        let weekTrack = track(week, role: "sevenDay", name: "7 天")
        if week.resetPhase != .elapsed {
            let credit = label(week.remainingLine ?? "暂无数据", 11.5, .regular, secondary)
            credit.identifier = .init("GLMRole.quota.sevenDay.balance")
            credit.toolTip = credit.stringValue
            let row = panelRow()
            row.addArrangedSubview(credit)
            row.addArrangedSubview(panelSpacer())
            var secondLine: NSTextField?
            if let comparison = week.comparison {
                let urgent = week.persistentPaceWarning != nil
                let value = urgent ? comparison.detailText : comparison.statusText
                let delta = label(value, 11.5, urgent ? .semibold : .regular, week.flowDeltaTint)
                if urgent { delta.identifier = .init("GLMRole.quota.sevenDay.paceWarning") }
                let space = credit.intrinsicContentSize.width + delta.intrinsicContentSize.width + 9
                if space > width {
                    secondLine = delta
                } else { row.addArrangedSubview(delta) }
                let normal = credit.stringValue
                weekTrack.onInteraction = { [weak credit] inspecting in
                    credit?.stringValue = inspecting ? comparison.allowanceText : normal
                }
            }
            addCardContent(row, to: card)
            if let secondLine { addCardContent(secondLine, to: card) }
        }
        status(week, role: "sevenDay")
        if s.planTier.title == nil { note(s.quota.subscriptionLine, color: secondary) }
        note(s.quota.subscriptionErrorLine ?? s.quota.subscriptionStaleLine)
        return card
    }

    func makeFlowPeak(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.peak)
        let p = s.peak
        let attached = card.flow?.kind == .attachedPeak
        let color = attached ? (p.isPeak ? GLMFlowPalette.amber : GLMFlowPalette.mint)
                             : (p.isPeak ? GLMPeakTint.warm : GLMFlowPalette.accent)
        let title: NSColor = attached ? .white : (s.flowPeakExpanded ? GLMFlowPalette.ink : .labelColor)
        let secondary: NSColor = attached ? GLMFlowPalette.secondary : .secondaryLabelColor
        let next = p.nextTime + (p.isPeak ? " 起享 5 折" : " 进入高峰")
        let button = GLMPanelAction(title: "", target: self, action: #selector(toggleFlowPeak))
        button.identifier = .init("GLMRole.peak.toggle")
        if attached { button.appearance = NSAppearance(named: .darkAqua) }
        button.isBordered = false
        button.wantsLayer = true; button.layer?.cornerRadius = 5
        button.setAccessibilityLabel("\(p.badge)，模型\(p.discount)，北京时间\(next)，峰谷说明")
        button.setAccessibilityExpanded(s.flowPeakExpanded)
        let row = panelRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = panelContentWidth < 320 ? 4 : 6
        let icon = panelSymbol(p.isPeak ? "sun.max" : "moon", color: color)
        icon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        row.addArrangedSubview(icon)
        row.addArrangedSubview(panelLabel(p.badge, size: 12, bold: true, color: title))
        row.addArrangedSubview(panelLabel("模型 " + p.discount, size: 12, bold: true, color: color))
        row.addArrangedSubview(panelSpacer())
        let change = panelLabel(next, size: panelContentWidth < 320 ? 10.5 : 11.5, color: secondary)
        change.maximumNumberOfLines = 1
        change.lineBreakMode = .byTruncatingTail
        row.addArrangedSubview(change)
        let arrow = panelSymbol(s.flowPeakExpanded ? "chevron.up" : "chevron.down", color: secondary)
        arrow.symbolConfiguration = .init(pointSize: 9, weight: .medium)
        row.addArrangedSubview(arrow)
        button.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
        addCardContent(button, to: card)
        if s.flowPeakExpanded {
            addCardContent(panelLabel("北京时间周一至周五 14:00–18:00 按原价计费，其余时间（含周末）享 5 折。余额已计入折扣。",
                                      size: 11.5, color: secondary), to: card)
        }
        return card
    }
}
