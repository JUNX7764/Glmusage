import AppKit

extension AppDelegate {
    /// 两个窗口使用同一份额度快照。Logo 只读取 5 小时窗口，周余额另行标记。
    func makeFlowQuota(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.quota)
        let narrow = panelContentWidth < 320
        let highContrast = s.material.increasedContrast
        let header = card.flow?.kind == .quota
        let primary = header ? NSColor.white : s.material.foreground(.labelColor)
        let secondary = header ? (highContrast ? NSColor.white : GLMFlowPalette.secondary)
                               : s.material.foreground(.secondaryLabelColor)
        let accent = header ? GLMFlowPalette.mint : GLMFlowPalette.accent
        let warning = header ? GLMFlowPalette.warning : GLMRemainingColor.color(0.1)
        let amber = header ? GLMFlowPalette.amber : GLMPeakTint.warm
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
                : w.emphasized ? accent : primary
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
                              w.resetPhase == .approaching ? accent : secondary)
            field.identifier = .init("GLMRole.quota.\(role).reset")
            field.setAccessibilityLabel(w.resetText)
            field.toolTip = w.resetOriginalText
            return field
        }

        func track(_ w: GLMPanelSnapshot.QuotaCard.Window, role: String, name: String,
                   mark: GLMFlowMark? = nil) -> GLMQuotaBar {
            let bar = GLMQuotaBar(name: name, window: w, style: header ? .flowHeader : .flowBody)
            bar.identifier = .init("GLMRole.quota.\(role)")
            let area = GLMQuotaInteractionStack(progress: bar)
            if let mark { area.onBarEnter = { [weak mark] in mark?.illuminate() } }
            area.addArrangedSubview(bar)
            bar.widthAnchor.constraint(equalTo: area.widthAnchor).isActive = true
            // 画布向上下各扩展 2pt，等量收回相邻间距，保持轨道和文字的原有位置。
            if let previous = card.content.arrangedSubviews.last {
                card.content.setCustomSpacing(4, after: previous)
            }
            addCardContent(area, to: card)
            card.content.setCustomSpacing(4, after: area)
            return bar
        }

        func note(_ text: String?, color: NSColor? = nil, role: String? = nil) {
            guard let text, !text.isEmpty else { return }
            let field = panelLabel(text, size: 11, color: color ?? amber)
            if let role { field.identifier = .init("GLMRole.quota.\(role).paceWarning") }
            addCardContent(field, to: card)
        }

        func status(_ w: GLMPanelSnapshot.QuotaCard.Window) {
            if w.resetPhase == .elapsed { note(w.remainingLine, color: secondary) }
            note(w.lastOKLine ?? w.errorLine, color: w.lastOKLine == nil ? warning : secondary)
            note(w.warningLine)
            note(w.staleLine)
        }

        func addHeaderReading(_ five: GLMPanelSnapshot.QuotaCard.Window) {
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
            let bar = track(five, role: "fiveHour", name: "5 小时", mark: mark)
            if let comparison = five.comparison, five.persistentPaceWarning == nil {
                let originalTitle = title.stringValue
                bar.onInteraction = { [weak title, weak credits] inspecting in
                    GLMFlowMotion.enter(credits, y: 2, duration: GLMFlowMotion.quick)
                    title?.stringValue = inspecting ? comparison.allowanceText : originalTitle
                    credits?.stringValue = inspecting ? comparison.statusText : normalCredit
                    credits?.textColor = inspecting ? five.flowDeltaTint : secondary
                }
            }
            bindFlowReading(bar, window: five, reset: time)
            note(five.persistentPaceWarning, color: GLMFlowPalette.warning, role: "fiveHour")
            status(five)
        }

        // 正文中的两个窗口与顶部周额度共用排版，窄屏按实际宽度折行。
        func addWindow(_ w: GLMPanelSnapshot.QuotaCard.Window, name: String, role: String) {
            let row = panelRow()
            row.spacing = narrow ? 5 : 8
            let old = w.muted && w.barFill != nil
            let title = label(name + (old ? "上次剩余" : "剩余"), narrow ? 12 : 13,
                              header ? .medium : .semibold, header ? secondary : primary)
            title.setContentCompressionResistancePriority(.required, for: .horizontal)
            let time = reset(w, role: role)
            let valueSize: CGFloat = header ? (narrow ? 22 : 26) : (narrow ? 17 : 19)
            let value = percent(w, role: role, size: valueSize)
            let width = panelContentWidth - 2 * GLMFlowPalette.inset
            let timeBelow = title.intrinsicContentSize.width + time.intrinsicContentSize.width
                + value.intrinsicContentSize.width + 3 * row.spacing > width
            row.addArrangedSubview(title)
            row.addArrangedSubview(value)
            row.addArrangedSubview(panelSpacer())
            if !timeBelow {
                time.alignment = .right
                row.addArrangedSubview(time)
            }
            addCardContent(row, to: card)
            if timeBelow { addCardContent(time, to: card) }
            let bar = track(w, role: role, name: name)
            if w.resetPhase != .elapsed {
                let normal = w.remainingLine ?? "暂无数据"
                let balanceSize: CGFloat = 11.5
                let credit = label(normal, balanceSize, .regular, secondary)
                credit.identifier = .init("GLMRole.quota.\(role).balance")
                credit.toolTip = normal
                let balance = panelRow()
                balance.addArrangedSubview(credit)
                balance.addArrangedSubview(panelSpacer())
                var secondLine: NSTextField?
                if let comparison = w.comparison {
                    let urgent = w.persistentPaceWarning != nil
                    let text = urgent ? comparison.detailText : comparison.statusText
                    let foreground = header ? w.flowDeltaTint : (urgent ? warning : w.detailColor)
                    let delta = label(text, balanceSize, urgent ? .semibold : .regular, foreground)
                    if urgent { delta.identifier = .init("GLMRole.quota.\(role).paceWarning") }
                    // 悬停时切到折合时长，预留两种文本中较宽的一项，避免挤掉差值。
                    let allowance = (comparison.allowanceText as NSString)
                        .size(withAttributes: [.font: NSFont.systemFont(ofSize: balanceSize)]).width
                    let space = max(credit.intrinsicContentSize.width, allowance) + delta.intrinsicContentSize.width + 9
                    if space > width { secondLine = delta } else { balance.addArrangedSubview(delta) }
                    if !urgent {
                        bar.onInteraction = { [weak credit] inspecting in
                            GLMFlowMotion.enter(credit, y: 2, duration: GLMFlowMotion.quick)
                            credit?.stringValue = inspecting ? comparison.allowanceText : normal
                        }
                    }
                }
                addCardContent(balance, to: card)
                if let secondLine { addCardContent(secondLine, to: card) }
            }
            bindFlowReading(bar, window: w, reset: time)
            status(w)
        }

        if header {
            addHeaderReading(s.quota.fiveHour)
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = GLMFlowPalette.divider.cgColor
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
            addCardContent(line, to: card)
            card.content.setCustomSpacing(10, after: line)
        } else {
            addWindow(s.quota.fiveHour, name: "5 小时", role: "fiveHour")
            if let last = card.content.arrangedSubviews.last { card.content.setCustomSpacing(12, after: last) }
        }
        addWindow(s.quota.week, name: "7 天", role: "sevenDay")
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
        let narrow = panelContentWidth < 320
        let button = GLMPanelAction(title: "", target: self, action: #selector(toggleFlowPeak))
        button.identifier = .init("GLMRole.peak.toggle")
        if attached { button.appearance = NSAppearance(named: .darkAqua) }
        button.isBordered = false
        button.wantsLayer = true; button.layer?.cornerRadius = 5
        let description = "\(p.badge)，模型\(p.discount)，北京时间\(next)"
        button.toolTip = description
        button.setAccessibilityLabel(description + "，峰谷说明")
        button.setAccessibilityExpanded(s.flowPeakExpanded)
        let row = panelRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = narrow ? 4 : 6
        let icon = panelSymbol(p.isPeak ? "sun.max" : "moon", color: color)
        icon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        row.addArrangedSubview(icon)
        row.addArrangedSubview(panelLabel(p.badge, size: 12, bold: true, color: title))
        row.addArrangedSubview(panelLabel(narrow ? p.discount : "模型 " + p.discount, size: 12, bold: true, color: color))
        row.addArrangedSubview(panelSpacer())
        let change = panelLabel(next, size: narrow ? 10.5 : 11.5, color: secondary)
        change.identifier = .init("GLMRole.peak.next")
        change.maximumNumberOfLines = 1
        change.lineBreakMode = .byTruncatingTail
        row.addArrangedSubview(change)
        row.addArrangedSubview(panelDisclosure(expanded: s.flowPeakExpanded, color: secondary))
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
