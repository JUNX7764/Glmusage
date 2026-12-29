import Cocoa

// MARK: - 每日用量柱状图（近 30 天，含今日部分累计）
//
// 数据只来自慢项刷新缓存（GLMDayBucket）：悬停/点击/键盘选择全部读内存，
// 不联网、不重算历史、入场结束后不再重绘。命中区域覆盖整天宽度（缺失/零值日也能读取）；
// 鼠标离开保留最后选中值，拖动或左右方向键切换日期，单击或空格固定比较日。

final class GLMDailyChartCanvas: NSView, GLMFlowMotionStopping {
    let reveal = GLMPlotReveal()
    func stopMotion() { reveal.finish() }

    private var buckets: [GLMDayBucket] = []
    private(set) var selectedIndex = 0
    private var comparisonState = GLMDailyComparisonState()
    /// 选中变化回调（含键盘/鼠标）；上层仅记录状态用于面板重建，不触发刷新
    var onSelect: ((Int) -> Void)?
    var onBaselineChange: ((Date?) -> Void)?
    var onComparisonChange: ((String?) -> Void)? { didSet { refreshReading() } }
    private var trackingArea: NSTrackingArea?
    private var clickOrigin: NSPoint?

    // 点击后仍接收方向键，但只有键盘导航需要显示系统焦点框。
    var showsKeyboardFocus: Bool {
        get { focusRingType != .none }
        set {
            guard newValue != showsKeyboardFocus else { return }
            focusRingType = newValue ? .default : .none
            noteFocusRingMaskChanged()
        }
    }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { showsKeyboardFocus ? bounds : .zero }
    override func drawFocusRingMask() {
        guard showsKeyboardFocus else { return }
        NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
    }
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        showsKeyboardFocus = (window?.keyViewSelectionDirection ?? .directSelection) != .directSelection
        return true
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        showsKeyboardFocus = false
        return true
    }

    /// 当前全部日桶（只读暴露给区块视图与离线测试）
    var dayBuckets: [GLMDayBucket] { buckets }
    var baselineDayForTesting: Date? { comparisonState.baselineDay }

    func configure(buckets: [GLMDayBucket], initialIndex: Int, baselineDay: Date? = nil) {
        self.buckets = buckets
        selectedIndex = clamped(initialIndex)
        comparisonState = GLMDailyComparisonState(baselineDay: baselineDay)
        if comparisonState.validate(buckets: buckets, now: Date()) { onBaselineChange?(nil) }
        needsDisplay = true
        refreshReading()
    }

    private func clamped(_ index: Int) -> Int {
        guard !buckets.isEmpty else { return 0 }
        return max(0, min(buckets.count - 1, index))
    }

    private var columnWidth: CGFloat {
        bounds.width / CGFloat(max(1, buckets.count))
    }

    private func dayIndex(atX x: CGFloat) -> Int {
        clamped(Int(x / max(1, columnWidth)))
    }

    private func select(_ index: Int) {
        let next = clamped(index)
        guard next != selectedIndex else { return }
        reveal.finish()
        selectedIndex = next
        moveGuide(animated: true)
        needsDisplay = true
        refreshReading()
        onSelect?(next)
    }

    var flow = false
    private let guide = GLMFlowGuide()
    private func moveGuide(animated: Bool) {
        guard !buckets.isEmpty else { return }
        let width: CGFloat = flow ? (GLMFlowMotion.increasedContrast ? 2 : 1) : columnWidth
        let x = (CGFloat(selectedIndex) + 0.5) * columnWidth
        guide.move(in: self, to: CGRect(x: x - width / 2, y: 0, width: width, height: bounds.height),
                   color: accent.withAlphaComponent(flow ? 0.40 : 0.11), animated: animated)
    }
    private var accent: NSColor { flow ? GLMFlowPalette.accent : GLMPeakTint.accent }

    override func draw(_ dirtyRect: NSRect) {
        if !flow {
            NSColor.labelColor.withAlphaComponent(0.15).setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        }
        guard !buckets.isEmpty else { return }
        let maxTokens = buckets.compactMap { $0.tokens }.max() ?? 0
        let chartHeight = bounds.height - 3
        let width = flow ? min(buckets.count <= 7 ? 14 : 6.5, columnWidth * 0.68) : min(6, columnWidth)
        let inset = (columnWidth - width) / 2
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let unselected = flow ? accent.withAlphaComponent(contrast ? 0.67 : (dark ? 0.49 : 0.39))
                              : NSColor.labelColor.withAlphaComponent(contrast ? 0.56 : 0.29)
        for (index, bucket) in buckets.enumerated() {
            guard let tokens = bucket.tokens else { continue }   // 缺失日 = 缺口，不画、不当 0
            let x = CGFloat(index) * columnWidth + inset
            if bucket.day == comparisonState.baselineDay {
                NSColor.labelColor.setFill()
                if flow { NSRect(x: x - 1, y: 0, width: width + 2, height: 2).fill() }
            } else if index == selectedIndex {
                accent.setFill()
            } else {
                unselected.setFill()
            }
            if tokens == 0 {
                GLMPanelVisuals.dailyPath(in: NSRect(x: x, y: 1, width: width, height: 2), isZero: true).fill()   // 有记录的零日 = 基线短柱
            } else {
                let height = maxTokens > 0 ? max(3, chartHeight * CGFloat(tokens / maxTokens)) : 3
                let fraction = reveal.fraction(column: index, count: buckets.count)
                let bar = NSRect(x: x, y: 1, width: width, height: min(chartHeight, height * fraction))
                GLMPanelVisuals.dailyPath(in: bar, isZero: false).fill()
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea()
    }

    // 面板每 10s 重建、Popover 关开切换：不依赖 AppKit 时机，入窗/布局时主动重挂
    // （.inVisibleRect 让命中区跟随可见矩形，滚动后无需重建）
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopMotion() }
        clickOrigin = nil
        installTrackingArea()
    }

    override func layout() {
        super.layout()
        moveGuide(animated: false)
        installTrackingArea()
    }

    private func installTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old); trackingArea = nil }
        guard window != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 键盘聚焦后，AppKit 也可能把图外的移动交给当前响应者。
        // visibleRect 在未裁切的父视图中可能大于画布，不能单靠它判断命中。
        guard bounds.contains(point), visibleRect.contains(point) else { return }
        let localX = point.x
        if ProcessInfo.processInfo.environment["GLM_DAILY_DEBUG"] != nil {
            NSLog("GLM_DAILY_DEBUG mouseMoved localX=\(localX) idx=\(dayIndex(atX: localX))")
        }
        select(dayIndex(atX: localX))
    }

    override func mouseDown(with event: NSEvent) {
        reveal.finish()   // 即使按下的是当前列，也要立即显示可比较的最终高度。
        showsKeyboardFocus = false   // 已经通过 Tab 聚焦时，点击不会重新触发 becomeFirstResponder
        let point = convert(event.locationInWindow, from: nil)
        clickOrigin = point
        select(dayIndex(atX: point.x))
        window?.makeFirstResponder(self)   // 点击后即可用方向键继续切换
    }

    // 只在抬起时确认单击。一旦跨列或明显移动，拖回原列也不会误切换基准日。
    private func trackPress(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = dayIndex(atX: point.x)
        if let start = clickOrigin,
           index != dayIndex(atX: start.x) || hypot(point.x - start.x, point.y - start.y) >= 3
            || !bounds.contains(point) || !visibleRect.contains(point) {
            clickOrigin = nil
        }
        select(index)
    }

    override func mouseDragged(with event: NSEvent) {
        trackPress(event)
    }

    override func mouseUp(with event: NSEvent) {
        trackPress(event)
        if clickOrigin != nil { toggleBaseline() }
        clickOrigin = nil
    }

    // 鼠标离开图表：保留最后选中值，不跳回末日
    override func mouseExited(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 124:
            showsKeyboardFocus = true
            select(selectedIndex + (event.keyCode == 123 ? -1 : 1))
        case 49:
            showsKeyboardFocus = true
            toggleBaseline()
        case 53: if !cancelComparison() { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    private func toggleBaseline() {
        reveal.finish()
        guard comparisonState.toggle(index: selectedIndex, buckets: buckets, now: Date()) else { return }
        needsDisplay = true
        onBaselineChange?(comparisonState.baselineDay)
        refreshReading()
    }

    @discardableResult
    func cancelComparison() -> Bool {
        guard comparisonState.cancel() else { return false }
        clickOrigin = nil
        needsDisplay = true
        onBaselineChange?(nil)
        refreshReading()
        return true
    }

    fileprivate func restoreFocusAfterComparison() {
        window?.makeFirstResponder(self)
        showsKeyboardFocus = NSApp.currentEvent?.type == .keyDown
    }

    @objc func exitComparison() {
        restoreFocusAfterComparison()
        cancelComparison()
    }

    private var comparisonText: String? {
        guard let baseline = comparisonState.baselineDay,
              let baseIndex = buckets.firstIndex(where: { $0.day == baseline }),
              buckets.indices.contains(selectedIndex) else { return nil }
        let base = buckets[baseIndex]
        let baseText = Fmt.dayTick(base.day)
        if selectedIndex == baseIndex { return "已固定 \(baseText) · 选择另一天" }
        let current = buckets[selectedIndex]
        if let delta = GLMDailyComparisonState.difference(from: base, to: current, now: Date()) {
            let sign = delta > 0 ? "+" : (delta < 0 ? "−" : "")
            return "\(baseText) → \(Fmt.dayTick(current.day))  \(sign)\(Fmt.tokens(abs(delta))) Token"
        }
        let reason = current.tokens == nil ? "数据缺失" : "今日未结束"
        return "\(baseText) · \(reason)，不可比较"
    }

    private func refreshReading() {
        let comparison = comparisonText
        onComparisonChange?(comparison)
        guard let bucket = buckets.indices.contains(selectedIndex) ? buckets[selectedIndex] : nil else {
            setAccessibilityValue(""); return
        }
        let tokens = bucket.tokens.map { "\(Fmt.tokens($0)) Token" } ?? "数据不足"
        let reading = "\(GLMDailyUsageSectionView.dayText(for: bucket.day)) \(tokens)"
        setAccessibilityValue(reading + (comparison.map { "，" + $0 } ?? ""))
    }
}

// 两项比较：单行浅底圆角条 + 中间竖分隔线，两半各「标签+数值」靠近并整体居中，
// 高约 30pt；数值统一正文色等宽数字、无方向色 soft chip，缺数文案留在对应半区。
final class GLMComparisonStrip: NSView {
    private struct Entry {
        let caption: NSTextField
        let chip: GLMDeltaChip
        let row: NSStackView
    }
    private var entries: [Entry] = []
    private let metrics = NSStackView()
    private var stripHeight: NSLayoutConstraint!
    private var stackHeight: NSLayoutConstraint!
    private var dividerHeights: [NSLayoutConstraint] = []
    private var isTwoRows = false

    init(pairs: [(label: String, outcome: GLMUsageComparison.Outcome)], continuous: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stripHeight = heightAnchor.constraint(equalToConstant: 30)
        stripHeight.isActive = true
        let background = GLMPillBackground()
        background.radius = 6; background.backgroundAlpha = continuous ? 0 : 0.02
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        let stack = metrics
        stack.orientation = .horizontal; stack.distribution = .fill
        stack.alignment = .centerY; stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stackHeight = stack.heightAnchor.constraint(equalToConstant: 30)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor), stackHeight,
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
        ])
        var firstHalf: NSView?
        for (index, pair) in pairs.enumerated() {
            if index > 0 {
                let divider = NSBox(); divider.boxType = .separator
                divider.alphaValue = continuous ? 0 : 1
                divider.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(divider)
                let h = divider.heightAnchor.constraint(equalToConstant: 18)
                dividerHeights.append(h)
                NSLayoutConstraint.activate([divider.widthAnchor.constraint(equalToConstant: 1), h])
            }
            let half = NSView()
            half.translatesAutoresizingMaskIntoConstraints = false
            half.toolTip = index == 0 ? "今日（未结束）与前一日比较" : "最近 7 天（含今日）与此前 7 天比较"
            stack.addArrangedSubview(half)
            half.heightAnchor.constraint(equalTo: stack.heightAnchor).isActive = true
            if let firstHalf {
                half.widthAnchor.constraint(equalTo: firstHalf.widthAnchor).isActive = true
            } else { firstHalf = half }
            let caption = NSTextField(labelWithString: pair.label)
            caption.font = .systemFont(ofSize: continuous ? 11.5 : 10)
            caption.textColor = .secondaryLabelColor
            let chip = GLMDeltaChip(text: pair.outcome.text)
            if continuous { chip.valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium) }
            let row = NSStackView(views: [caption, chip])
            row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 4
            row.translatesAutoresizingMaskIntoConstraints = false
            half.addSubview(row)
            NSLayoutConstraint.activate([
                continuous ? (index == 0 ? row.leadingAnchor.constraint(equalTo: half.leadingAnchor, constant: -4)
                                        : row.trailingAnchor.constraint(equalTo: half.trailingAnchor, constant: 4))
                    : row.centerXAnchor.constraint(equalTo: half.centerXAnchor),
                row.centerYAnchor.constraint(equalTo: half.centerYAnchor),
                row.widthAnchor.constraint(lessThanOrEqualTo: half.widthAnchor)
            ])
            entries.append(Entry(caption: caption, chip: chip, row: row))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    /// 共用环比条原有的 30 / 44 pt 高度，选基准日不会移动已命中的柱子。
    func bindComparison(to canvas: GLMDailyChartCanvas, replacing ticks: NSView? = nil) {
        let label = NSTextField(wrappingLabelWithString: "")
        label.identifier = GLMDailyUsageSectionView.comparisonLabelIdentifier
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = GLMPanelUI.material.foreground(.labelColor)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byWordWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityElement(true)
        let exit = GLMPanelAction(title: "退出比较", target: canvas, action: #selector(GLMDailyChartCanvas.exitComparison))
        exit.identifier = NSUserInterfaceItemIdentifier("GLMRole.daily.exitComparison")
        exit.isBordered = false
        exit.wantsLayer = true
        exit.layer?.cornerRadius = 6
        exit.font = .systemFont(ofSize: 11, weight: .medium)
        exit.contentTintColor = GLMPeakTint.accent
        exit.toolTip = "退出比较（Esc）"
        for view in [label, exit] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: exit.leadingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            exit.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            exit.centerYAnchor.constraint(equalTo: centerYAnchor),
            exit.widthAnchor.constraint(equalToConstant: 54),
            exit.heightAnchor.constraint(equalToConstant: 24)
        ])
        canvas.onComparisonChange = { [weak self, weak canvas] text in
            if text == nil, let window = exit.window, window.firstResponder === exit {
                canvas?.restoreFocusAfterComparison()
            }
            if let ticks {
                ticks.isHidden = text != nil
                self?.isHidden = text == nil
            }
            self?.metrics.isHidden = text != nil
            label.isHidden = text == nil
            exit.isHidden = text == nil
            if canvas?.flow == true, text != nil, label.stringValue != text {
                GLMFlowMotion.enter(label, y: 1, opacity: 0.65, duration: GLMFlowMotion.quick)
            }
            label.stringValue = text ?? ""
            label.toolTip = text
            label.setAccessibilityLabel(text ?? "")
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, !entries.isEmpty else { return }
        let available = bounds.width - 8 - CGFloat(max(0, entries.count - 1))
        let halfWidth = max(0, available / CGFloat(entries.count))
        let next = entries.contains {
            GLMDeltaChip.requiresTwoRows(halfWidth: halfWidth,
                captionWidth: $0.caption.intrinsicContentSize.width,
                chipWidth: $0.chip.intrinsicContentSize.width)
        }
        guard next != isTwoRows else { return }
        isTwoRows = next
        for entry in entries {
            entry.row.orientation = next ? .vertical : .horizontal
            entry.row.alignment = next ? .centerX : .centerY
            entry.row.spacing = next ? 2 : 4
        }
        stripHeight.constant = next ? 44 : 30
        stackHeight.constant = next ? 44 : 30
        dividerHeights.forEach { $0.constant = next ? 30 : 18 }
    }
}

// 「每日用量」整块：标题行 + 选中行 + 柱图 + 刻度 + 比较条。
// buckets=nil（无数据）显示明确空态：暂不可用 + 两项数据不足，
// 不画假柱、不补零、不写开发说明。
final class GLMDailyUsageSectionView: NSView {
    static let dateLabelIdentifier = NSUserInterfaceItemIdentifier("GLMDailyDateLabel")
    static let valueLabelIdentifier = NSUserInterfaceItemIdentifier("GLMDailyValueLabel")
    static let comparisonLabelIdentifier = NSUserInterfaceItemIdentifier("GLMDailyComparisonLabel")

    /// 选中日文案：今日柱为未走完的部分累计，日期加「（今日未结束）」后缀
    /// （CodexUsage 简析图同款口径）；跨午夜后选中的昨日自动不再带后缀。
    static func dayText(for day: Date, now: Date = Date()) -> String {
        let text = Fmt.monthDay(day)
        return day == Calendar.current.startOfDay(for: now) ? text + "（今日未结束）" : text
    }

    private let dateLabel = NSTextField(wrappingLabelWithString: "")
    private let valueLabel = GLMAnimatedTokenLabel { "\(Fmt.tokens($0)) Token" }
    private let canvas = GLMDailyChartCanvas()

    /// 柱图（供面板把每日图接进 key view loop，Tab/FKA 可达）
    var chartCanvas: GLMDailyChartCanvas { canvas }

    /// 折叠/展开按钮（供面板按可见顺序把每日图标题接进 key view loop）
    private(set) var toggleControl: NSView?

    init(buckets: [GLMDayBucket]?, selectedIndex: Int?, baselineDay: Date?, expanded: Bool,
         toggleTarget: AnyObject?, toggleAction: Selector, pendingNote: Bool = false,
         onBaselineChange: @escaping (Date?) -> Void, onSelect: @escaping (Int) -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = GLMPanelStack()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor)])

        // 标题行：折叠按钮与用量情况/MCP 同款（chevron + 整行可点，PRD §6.4）
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage(systemSymbolName: GLMPanelVisuals.dailySymbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = GLMPanelUI.material.foreground(.secondaryLabelColor)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = NSTextField(wrappingLabelWithString: "每日用量")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = GLMPanelUI.material.foreground(.labelColor)
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let chevron = NSImageView(image: NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil) ?? NSImage())
        chevron.identifier = .init("GLMFlowDisclosure")
        chevron.contentTintColor = GLMPanelUI.material.foreground(.secondaryLabelColor)
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        chevron.widthAnchor.constraint(equalToConstant: 14).isActive = true
        chevron.heightAnchor.constraint(equalToConstant: 22).isActive = true
        header.addArrangedSubview(icon)
        header.addArrangedSubview(title)
        header.addArrangedSubview(spacer)
        let summary: String?
        if pendingNote {
            summary = "待更新"
        } else if !expanded, let today = buckets?.last, Calendar.current.isDateInToday(today.day),
                  let tokens = today.tokens, tokens.isFinite, tokens >= 0 {
            summary = "今日 · \(Fmt.tokens(tokens)) Token"
        } else {
            summary = expanded && buckets?.count == 30 ? "近 30 天" : nil
        }
        if let summary {
            let note = NSTextField(labelWithString: summary)
            note.identifier = NSUserInterfaceItemIdentifier("GLMRole.daily.summary")
            note.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            note.textColor = GLMPanelUI.material.foreground(.secondaryLabelColor)
            note.lineBreakMode = .byTruncatingTail
            header.addArrangedSubview(note)
        }
        header.addArrangedSubview(chevron)
        // 整行可点折叠（与 section() 的板块标题同款）；状态在 AppDelegate，点击走 rebuildPanel
        header.translatesAutoresizingMaskIntoConstraints = false
        let toggle = GLMPanelAction(title: "", target: toggleTarget, action: toggleAction)
        toggle.isBordered = false
        toggle.wantsLayer = true
        toggle.layer?.cornerRadius = 6
        // 稳定身份（面板逐卡替换后按角色找回焦点 / 动态 key view 链按标识定位）
        toggle.identifier = NSUserInterfaceItemIdentifier("GLMRole.daily.toggle")
        let actionTitle = (expanded ? "收起" : "展开") + "每日用量"
        toggle.setAccessibilityLabel(actionTitle)
        toggle.setAccessibilityExpanded(expanded)
        if let summary { toggle.setAccessibilityValue(summary) }
        toggle.toolTip = actionTitle + (summary.map { " · " + $0 } ?? "")
        toggle.addSubview(header)
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: toggle.leadingAnchor),
                                     header.trailingAnchor.constraint(equalTo: toggle.trailingAnchor),
                                     header.centerYAnchor.constraint(equalTo: toggle.centerYAnchor)])
        toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
        stack.addArrangedSubview(toggle)
        toggle.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        toggleControl = toggle

        // 折叠：仅保留标题行（待更新提示仍在），日期/柱图/刻度/比较条全部不入层级
        guard expanded else { return }

        // 选中行：所选日期 + Token 值；悬停立即切换，缺数据时显示「暂不可用」
        dateLabel.identifier = Self.dateLabelIdentifier
        dateLabel.font = .systemFont(ofSize: 11)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.lineBreakMode = .byTruncatingTail
        dateLabel.maximumNumberOfLines = 1
        valueLabel.identifier = Self.valueLabelIdentifier
        valueLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.maximumNumberOfLines = 1
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let selectionRow = NSStackView()
        selectionRow.orientation = .horizontal
        selectionRow.alignment = .centerY
        selectionRow.spacing = 6
        selectionRow.translatesAutoresizingMaskIntoConstraints = false
        selectionRow.addArrangedSubview(dateLabel)
        let midSpacer = NSView()
        midSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        midSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        selectionRow.addArrangedSubview(midSpacer)
        selectionRow.addArrangedSubview(valueLabel)
        stack.addArrangedSubview(selectionRow)
        selectionRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        guard let buckets = buckets, !buckets.isEmpty else {
            dateLabel.stringValue = "暂不可用"
            valueLabel.stringValue = ""
            canvas.isHidden = true
            let strip = GLMComparisonStrip(pairs: comparisonPairs(for: nil))
            stack.addArrangedSubview(strip)
            strip.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return
        }

        // 默认选中最新一日（含今日窗口下即今日，未走完的部分累计），即使数据缺失也展示该日状态；
        // 面板打开期间重建保留选择。
        let defaultIndex = selectedIndex ?? buckets.count - 1
        canvas.focusRingType = .none
        canvas.identifier = NSUserInterfaceItemIdentifier("GLMRole.daily.canvas")   // 稳定身份：焦点恢复/键盘链定位
        canvas.onSelect = { [weak self] index in
            self?.syncSelection(index)
            onSelect(index)
        }
        canvas.onBaselineChange = onBaselineChange
        canvas.configure(buckets: buckets, initialIndex: defaultIndex, baselineDay: baselineDay)
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.group)
        canvas.setAccessibilityLabel("近 30 天每日用量柱状图，左右方向键选择日期，空格固定或取消比较，Esc 取消比较")
        canvas.heightAnchor.constraint(equalToConstant: 62).isActive = true
        stack.addArrangedSubview(canvas)
        canvas.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 日期刻度：首/中/末（与柱图两端对齐）
        let ticks = NSStackView()
        ticks.orientation = .horizontal
        ticks.distribution = .fillEqually
        ticks.spacing = 0
        ticks.translatesAutoresizingMaskIntoConstraints = false
        let tickDates = [buckets.first?.day, buckets[buckets.count / 2].day, buckets.last?.day].compactMap { $0 }
        let alignments: [NSTextAlignment] = [.left, .center, .right]
        for (tickDate, alignment) in zip(tickDates, alignments) {
            let tick = NSTextField(wrappingLabelWithString: Fmt.dayTick(tickDate))
            tick.font = .systemFont(ofSize: 10)
            tick.textColor = .secondaryLabelColor
            tick.alignment = alignment
            tick.lineBreakMode = .byTruncatingTail
            tick.maximumNumberOfLines = 1
            ticks.addArrangedSubview(tick)
        }
        stack.addArrangedSubview(ticks)
        ticks.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let strip = GLMComparisonStrip(pairs: comparisonPairs(for: buckets))
        strip.bindComparison(to: canvas)
        stack.addArrangedSubview(strip)
        strip.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        stack.setCustomSpacing(6, after: ticks)
        syncSelection(canvas.selectedIndex)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func syncSelection(_ index: Int) {
        let buckets = canvas.dayBuckets
        guard buckets.indices.contains(index) else { return }
        let bucket = buckets[index]
        dateLabel.stringValue = Self.dayText(for: bucket.day)
        valueLabel.textColor = bucket.tokens == nil ? .secondaryLabelColor : .labelColor
        // 选日时日期、柱色、数值及辅助功能读数必须属于同一天。
        valueLabel.setTokens(bucket.tokens, animated: false)
        GLMFlowMotion.enter(valueLabel, opacity: 0.66, duration: GLMFlowMotion.quick)
    }

    private func comparisonPairs(for buckets: [GLMDayBucket]?) -> [(label: String, outcome: GLMUsageComparison.Outcome)] {
        let outcomes = GLMUsageComparison.dailyPair(buckets: buckets ?? [])
        return [("日环比", outcomes.dayOnDay), ("7日环比", outcomes.weekOnWeek)]
    }
}
