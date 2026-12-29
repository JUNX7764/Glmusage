import AppKit

extension AppDelegate {
    /// 在两种展开状态中共享读数、坐标与同一套柱图交互。概览固定基准日时借用日期刻度行。
    func makeFlowDaily(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.daily)
        let daily = s.daily
        let allDays = daily.buckets ?? []
        let buckets = Array(allDays.suffix(daily.visibleDays))
        let offset = allDays.count - buckets.count
        let rangeName = "近 \(daily.visibleDays) 天"
        let expanded = s.showsExpandedDaily
        let compact = s.flowSummary
        let narrow = panelContentWidth < 320
        let chartHeight: CGFloat = narrow ? 39 : 46
        let ticksHeight: CGFloat = 22
        let calls = s.flowTodayCalls
        let shortCalls = s.usage.today.totalCallsText + " 次"
        let material = s.material
        card.content.spacing = 5

        let title = NSTextField(labelWithString: "每日用量")
        title.font = expanded ? .systemFont(ofSize: narrow ? 12 : 13, weight: .medium)
                              : .systemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = material.foreground(.labelColor)
        title.identifier = GLMDailyUsageSectionView.dateLabelIdentifier
        let value = NSTextField(labelWithString: "")
        value.identifier = GLMDailyUsageSectionView.valueLabelIdentifier
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        let period = NSTextField(labelWithString: "")
        period.identifier = .init("GLMRole.daily.summary")
        period.font = .systemFont(ofSize: 11.5)
        period.textColor = material.foreground(.secondaryLabelColor)
        period.lineBreakMode = .byTruncatingTail
        period.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let head = panelRow()
        head.spacing = expanded ? 5 : 6
        head.addArrangedSubview(title)
        if expanded { head.addArrangedSubview(value) }
        let canFilter = expanded && allDays.count > 7
        if canFilter && !compact { head.addArrangedSubview(panelDisclosure(expanded: true)) }
        head.addArrangedSubview(panelSpacer())
        if !canFilter { head.addArrangedSubview(period) }
        let toggle = GLMPanelAction(title: "", target: self, action: #selector(toggleDaily))
        toggle.identifier = .init("GLMRole.daily.toggle")
        toggle.isBordered = false; toggle.wantsLayer = true; toggle.layer?.cornerRadius = 5
        toggle.setAccessibilityLabel((expanded ? "收起" : "展开") + "每日用量")
        toggle.setAccessibilityExpanded(expanded)
        let holder = NSView()
        let top: NSView
        if compact {
            head.heightAnchor.constraint(equalToConstant: 24).isActive = true
            top = head
        } else {
            if !canFilter { head.addArrangedSubview(panelDisclosure(expanded: expanded)) }
            head.translatesAutoresizingMaskIntoConstraints = false
            toggle.addSubview(head)
            NSLayoutConstraint.activate([
                toggle.heightAnchor.constraint(equalToConstant: 24),
                head.leadingAnchor.constraint(equalTo: toggle.leadingAnchor),
                head.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
                head.centerYAnchor.constraint(equalTo: toggle.centerYAnchor)
            ])
            top = toggle
        }
        if canFilter {
            // 与展开按钮并列命中，筛选范围不触发折叠，调用量和环比仍使用完整数据。
            let range = GLMPanelAction(title: "", target: self, action: #selector(showDailyRange(_:)))
            range.identifier = .init("GLMRole.daily.range")
            range.isBordered = false
            range.wantsLayer = true
            range.layer?.cornerRadius = 5
            range.contentTintColor = GLMFlowPalette.accent
            let caret = panelSymbol("chevron.up.chevron.down", color: GLMFlowPalette.accent)
            caret.symbolConfiguration = .init(pointSize: 9, weight: .medium)
            for v in [period, caret] { v.translatesAutoresizingMaskIntoConstraints = false; range.addSubview(v) }
            range.toolTip = "切换每日用量范围 · " + rangeName
            range.setAccessibilityLabel(range.toolTip)
            for v in [top, range] { v.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(v) }
            NSLayoutConstraint.activate([
                top.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                top.topAnchor.constraint(equalTo: holder.topAnchor),
                top.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                top.trailingAnchor.constraint(equalTo: range.leadingAnchor, constant: -1),
                period.leadingAnchor.constraint(equalTo: range.leadingAnchor, constant: 4),
                period.centerYAnchor.constraint(equalTo: range.centerYAnchor),
                caret.leadingAnchor.constraint(equalTo: period.trailingAnchor, constant: 4),
                caret.centerYAnchor.constraint(equalTo: range.centerYAnchor),
                caret.trailingAnchor.constraint(equalTo: range.trailingAnchor, constant: -2),
                range.heightAnchor.constraint(equalToConstant: 24),
                range.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                range.trailingAnchor.constraint(equalTo: holder.trailingAnchor)
            ])
            addCardContent(holder, to: card)
        } else { addCardContent(top, to: card) }
        guard expanded else {
            if daily.pendingNote { period.stringValue = "待更新" }
            else if let last = buckets.last, Calendar.current.isDateInToday(last.day), let tokens = last.tokens {
                period.stringValue = "今日 · \(Fmt.tokens(tokens)) Token"
            } else { period.stringValue = "暂无数据" }
            toggle.setAccessibilityValue(period.stringValue)
            return card
        }
        guard let last = buckets.last else {
            if compact {
                // 沿用柱图和日期行的高度，首次加载和恢复时不挤动下方卡片。
                title.stringValue = "今日用量"
                value.stringValue = "—"
                period.stringValue = rangeName
                let empty = NSView()
                empty.identifier = .init("GLMRole.daily.empty")
                let note = panelLabel(daily.pendingNote ? "每日用量待更新" : "每日用量暂不可用", color: .secondaryLabelColor)
                note.translatesAutoresizingMaskIntoConstraints = false
                empty.addSubview(note)
                NSLayoutConstraint.activate([
                    empty.heightAnchor.constraint(equalToConstant: chartHeight + card.content.spacing + ticksHeight),
                    note.centerXAnchor.constraint(equalTo: empty.centerXAnchor),
                    note.centerYAnchor.constraint(equalTo: empty.centerYAnchor)
                ])
                addCardContent(empty, to: card)
                return card
            }
            period.stringValue = daily.pendingNote ? "待更新" : "暂不可用"
            toggle.setAccessibilityValue(period.stringValue)
            return card
        }

        // 只有今日汇总含调用量，查看历史日时不得继续显示今天的调用次数。
        func show(_ index: Int) {
            guard buckets.indices.contains(index) else { return }
            let bucket = buckets[index]
            let today = Calendar.current.isDateInToday(bucket.day)
            title.stringValue = today ? "今日用量" : Fmt.monthDay(bucket.day)
            let text = bucket.tokens.map(Fmt.tokens) ?? "数据不足"
            let reading = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: narrow ? 14 : 16, weight: .semibold),
                .foregroundColor: material.foreground(daily.pendingNote ? .secondaryLabelColor : .labelColor)])
            if bucket.tokens != nil {
                reading.append(NSAttributedString(string: " Token", attributes: [
                    .font: NSFont.systemFont(ofSize: 11), .foregroundColor: material.foreground(.secondaryLabelColor)]))
            }
            value.attributedStringValue = reading
            var caption = rangeName
            if today, let calls {
                let days = " · \(daily.visibleDays) 天"
                let available = panelContentWidth - 2 * GLMFlowPalette.inset - (compact ? 33 : 47)
                    - title.intrinsicContentSize.width - reading.size().width
                caption = [calls + days, shortCalls + days, calls].first { candidate in
                    (candidate as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5)]).width <= available
                } ?? rangeName
            }
            period.stringValue = daily.pendingNote ? "待更新" : caption
            period.toolTip = today ? [rangeName, calls].compactMap { $0 }.joined(separator: " · ") : rangeName
            let detail = GLMDailyUsageSectionView.dayText(for: bucket.day) + " " + reading.string + " " + period.stringValue
            toggle.setAccessibilityValue(detail)
            value.setAccessibilityLabel(detail)
        }

        let canvas = GLMDailyChartCanvas()
        canvas.flow = true
        canvas.focusRingType = .none
        canvas.identifier = .init("GLMRole.daily.canvas")
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.group)
        canvas.setAccessibilityLabel(rangeName + "每日用量，左右方向键选择日期，空格固定比较日，Esc 取消比较")
        // 回调使用该图创建时的偏移量，旧树事件不能写回新范围或新连接。
        let connection = s.connection
        let isCurrent = { [weak self, weak card] in
            guard let self, let card else { return false }
            return self.planConnectionGeneration == connection && self.flowDailyDays == daily.visibleDays
                && self.panelCardView(.daily) === card && self.panelDisplayed
        }
        canvas.onSelect = { [weak self] index in
            guard isCurrent(), buckets.indices.contains(index) else { return }
            show(index)
            GLMFlowMotion.enter(value, opacity: 0.66, duration: GLMFlowMotion.quick)
            self?.dailySelectedIndex = index + offset
            self?.lastPanelSnapshot?.daily.selectedIndex = index + offset
        }
        canvas.onBaselineChange = { [weak self] day in
            guard isCurrent() else { return }
            self?.dailyBaselineDay = day
            self?.lastPanelSnapshot?.daily.baselineDay = day
        }
        canvas.configure(buckets: buckets, initialIndex: daily.selectedIndex.map { $0 - offset } ?? buckets.count - 1,
                         baselineDay: daily.baselineDay)
        canvas.heightAnchor.constraint(equalToConstant: chartHeight).isActive = true
        addCardContent(canvas, to: card)
        show(canvas.selectedIndex)

        let ticks = panelRow()
        ticks.distribution = .fillEqually
        ticks.spacing = 0
        let dates = [buckets[0].day, buckets[buckets.count / 2].day, last.day]
        for (day, alignment) in zip(dates, [NSTextAlignment.left, .center, .right]) {
            let tick = NSTextField(labelWithString: Calendar.current.isDateInToday(day) ? "今天" : Fmt.dayTick(day))
            tick.font = .systemFont(ofSize: 11)
            tick.textColor = material.foreground(.secondaryLabelColor)
            tick.alignment = alignment
            ticks.addArrangedSubview(tick)
        }
        let pair = GLMUsageComparison.dailyPair(buckets: allDays)
        let strip = GLMComparisonStrip(pairs: [("日环比", pair.dayOnDay), ("7 日环比", pair.weekOnWeek)], continuous: true)
        if compact {
            let band = NSView()
            ticks.translatesAutoresizingMaskIntoConstraints = false
            band.addSubview(ticks)
            band.addSubview(strip)
            NSLayoutConstraint.activate([
                ticks.leadingAnchor.constraint(equalTo: band.leadingAnchor),
                ticks.trailingAnchor.constraint(equalTo: band.trailingAnchor),
                ticks.centerYAnchor.constraint(equalTo: band.centerYAnchor),
                strip.leadingAnchor.constraint(equalTo: band.leadingAnchor),
                strip.trailingAnchor.constraint(equalTo: band.trailingAnchor),
                strip.centerYAnchor.constraint(equalTo: band.centerYAnchor),
                band.heightAnchor.constraint(equalToConstant: ticksHeight)
            ])
            strip.bindComparison(to: canvas, replacing: ticks)
            addCardContent(band, to: card)
        } else {
            ticks.heightAnchor.constraint(equalToConstant: ticksHeight).isActive = true
            addCardContent(ticks, to: card)
            strip.bindComparison(to: canvas)
            addCardContent(strip, to: card)
        }
        return card
    }

    @objc private func showDailyRange(_ sender: NSButton) {
        let menu = NSMenu()
        for days in [7, 30] {
            let item = menu.addItem(withTitle: "近 \(days) 天", action: #selector(selectDailyRange(_:)), keyEquivalent: "")
            item.target = self
            item.tag = days
            item.state = flowDailyDays == days ? .on : .off
        }
        presentPanelMenu(menu, from: sender)
    }

    @objc func selectDailyRange(_ item: NSMenuItem) {
        guard panelDesign == .flow, [7, 30].contains(item.tag), flowDailyDays != item.tag else { return }
        flowDailyDays = item.tag
        dailySelectedIndex = nil
        dailyBaselineDay = nil
        rebuildPanel()
        GLMFlowMotion.enter(findPanelView(panelRoot, identifier: "GLMRole.daily.canvas"))
    }
}
