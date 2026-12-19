import AppKit

extension AppDelegate {
    /// 在两种展开状态中共享读数、坐标与同一套柱图交互。概览固定基准日时借用日期刻度行。
    func makeFlowDaily(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.daily)
        let daily = s.daily
        let buckets = daily.buckets ?? []
        let expanded = s.structure.dailyExpanded
        let compact = s.flowSummary
        let narrow = panelContentWidth < 320
        let calls = s.flowTodayCalls
        let material = s.material
        card.content.spacing = 5

        let title = NSTextField(labelWithString: "每日用量")
        title.font = .systemFont(ofSize: narrow ? 12 : 13, weight: .medium)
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
        head.spacing = 5
        for field in [title, value] { head.addArrangedSubview(field) }
        head.addArrangedSubview(panelSpacer())
        head.addArrangedSubview(period)
        let toggle = GLMPanelAction(title: "", target: self, action: #selector(toggleDaily))
        toggle.identifier = .init("GLMRole.daily.toggle")
        toggle.isBordered = false; toggle.wantsLayer = true; toggle.layer?.cornerRadius = 5
        toggle.setAccessibilityLabel((expanded ? "收起" : "展开") + "每日用量")
        toggle.setAccessibilityExpanded(expanded)
        if compact {
            head.heightAnchor.constraint(equalToConstant: 24).isActive = true
            addCardContent(head, to: card)
        } else {
            let arrow = panelSymbol(expanded ? "chevron.down" : "chevron.right")
            arrow.symbolConfiguration = .init(pointSize: 10, weight: .medium)
            head.addArrangedSubview(arrow)
            head.translatesAutoresizingMaskIntoConstraints = false
            toggle.addSubview(head)
            NSLayoutConstraint.activate([
                toggle.heightAnchor.constraint(equalToConstant: 24),
                head.leadingAnchor.constraint(equalTo: toggle.leadingAnchor),
                head.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
                head.centerYAnchor.constraint(equalTo: toggle.centerYAnchor)
            ])
            addCardContent(toggle, to: card)
        }
        guard expanded else {
            if daily.pendingNote { period.stringValue = "待更新" }
            else if let last = buckets.last, Calendar.current.isDateInToday(last.day), let tokens = last.tokens {
                period.stringValue = "今日 · \(Fmt.tokens(tokens)) Token"
            } else { period.stringValue = "暂无数据" }
            toggle.setAccessibilityValue(period.stringValue)
            return card
        }
        guard let last = buckets.last else {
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
            period.stringValue = daily.pendingNote ? "待更新" : today ? (calls ?? "近 30 天") : "近 30 天"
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
        canvas.setAccessibilityLabel("近 30 天每日用量，左右方向键选择日期，空格固定比较日，Esc 取消比较")
        canvas.onSelect = { [weak self] index in
            show(index)
            self?.dailySelectedIndex = index
            self?.lastPanelSnapshot?.daily.selectedIndex = index
        }
        canvas.onBaselineChange = { [weak self] day in
            self?.dailyBaselineDay = day
            self?.lastPanelSnapshot?.daily.baselineDay = day
        }
        canvas.configure(buckets: buckets, initialIndex: daily.selectedIndex ?? buckets.count - 1,
                         baselineDay: daily.baselineDay)
        canvas.heightAnchor.constraint(equalToConstant: narrow ? 39 : 46).isActive = true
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
        let pair = GLMUsageComparison.dailyPair(buckets: buckets)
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
                band.heightAnchor.constraint(equalToConstant: 22)
            ])
            strip.bindComparison(to: canvas, replacing: ticks)
            addCardContent(band, to: card)
        } else {
            ticks.heightAnchor.constraint(equalToConstant: 22).isActive = true
            addCardContent(ticks, to: card)
            strip.bindComparison(to: canvas)
            addCardContent(strip, to: card)
        }
        return card
    }
}
