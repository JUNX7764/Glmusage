import AppKit

enum GLMQuotaHistoryGeometry {
    static let canvasHeight: CGFloat = 92
    static let plotBaseline: CGFloat = 31
    static func percentageFrame(in column: CGRect) -> CGRect {
        CGRect(x: column.minX, y: 1, width: column.width, height: 14)
    }
    static func dateFrame(in column: CGRect) -> CGRect {
        CGRect(x: column.minX, y: 16, width: column.width, height: 12)
    }
    static func usedPercentLabel(_ percent: Double) -> String {
        guard percent.isFinite, (0...100).contains(percent) else { return "—" }
        if percent > 0 && percent < 1 { return "<1%" }
        if percent > 99 && percent < 100 { return ">99%" }
        return "\(Int(percent.rounded()))%"
    }
    static func columns(width: CGFloat, height: CGFloat, count: Int) -> [CGRect] {
        guard count > 0 else { return [] }
        let axis: CGFloat = min(20, max(0, width)), available = max(0, width - axis)
        let visibleCount = min(count, 6)
        let firstSlot = 6 - visibleCount
        func boundary(_ index: Int) -> CGFloat { index == 6 ? width : axis + available * CGFloat(index) / 6 }
        return (0..<visibleCount).map { index in
            let slot = firstSlot + index
            return CGRect(x: boundary(slot), y: 0, width: boundary(slot + 1) - boundary(slot), height: height)
        }
    }
}

final class GLMQuotaHistoryCanvas: NSView, GLMFlowMotionStopping {
    let reveal = GLMPlotReveal()
    func stopMotion() { reveal.finish() }
    var records: [GLMQuotaCycleRecord] = []
    var selected: UUID?
    var hover: UUID?
    var activeID: UUID? { hover ?? selected }
    var flow = false
    var comparisonID: UUID?
    var onCancelComparison: (() -> Void)?
    private let guide = GLMFlowGuide()

    private func moveGuide(animated: Bool) {
        let frames = GLMQuotaHistoryGeometry.columns(width: bounds.width, height: bounds.height, count: records.count)
        let frame = records.firstIndex { $0.id == activeID }.map { index -> CGRect in
            let column = frames[index].insetBy(dx: 2, dy: 0)
            guard !flow else { return column }
            let baseline = GLMQuotaHistoryGeometry.plotBaseline
            return CGRect(x: column.minX, y: baseline - 2, width: column.width, height: max(0, column.height - baseline + 2))
        }
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        guide.move(in: self, to: frame, color: accent.withAlphaComponent(contrast ? 0.20 : 0.10), animated: animated)
    }
    override func layout() {
        super.layout()
        moveGuide(animated: false)
    }
    func updateHighlight() {
        reveal.finish()
        moveGuide(animated: true)
        needsDisplay = true
    }
    var accent = NSColor.systemGreen
    var onHover: ((UUID?) -> Void)?
    var onClick: ((UUID) -> Void)?
    var onArrow: ((Int) -> Void)?
    private var tracking: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopMotion() }
        window?.acceptsMouseMovedEvents = true
    }
    override var isFlipped: Bool { false }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }
    private func record(at point: NSPoint) -> UUID? {
        let p = convert(point, from: nil)
        let frames = GLMQuotaHistoryGeometry.columns(width: bounds.width, height: bounds.height, count: records.count)
        return frames.firstIndex(where: { $0.contains(p) }).map { records[$0].id }
    }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), visibleRect.contains(point) else { return }
        let id = record(at: event.locationInWindow)
        guard id != hover else { return }
        hover = id
        updateHighlight()
        onHover?(id)
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        guard hover != nil else { return }
        hover = nil
        updateHighlight()
        onHover?(nil)
    }
    override func mouseDown(with event: NSEvent) {
        guard let id = record(at: event.locationInWindow) else { return }
        window?.makeFirstResponder(self)
        selected = id
        updateHighlight()
        onClick?(id)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 123 { onArrow?(-1) }
        else if event.keyCode == 124 { onArrow?(1) }
        else if flow, event.keyCode == 49 || event.keyCode == 36 {
            if !event.isARepeat { _ = accessibilityPerformPress() }
        } else if flow, event.keyCode == 53, comparisonID != nil {
            onCancelComparison?()
        } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard flow, window != nil, let activeID, let onClick else { return false }
        onClick(activeID)
        return true
    }
    override func draw(_ dirtyRect: NSRect) {
        let frames = GLMQuotaHistoryGeometry.columns(width: bounds.width, height: bounds.height, count: records.count)
        let labelAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor]
        let percentageAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.labelColor]
        ("100%" as NSString).draw(at: NSPoint(x: 0, y: bounds.height - 13), withAttributes: labelAttributes)
        for (i, rect) in frames.enumerated() {
            let record = records[i], highlighted = activeID == record.id
            let baseline = GLMQuotaHistoryGeometry.plotBaseline
            let pinned = flow && record.id == comparisonID
            if pinned {
                NSColor.labelColor.setFill()
                NSBezierPath(roundedRect: CGRect(x: rect.midX - 8, y: baseline - 3, width: 16, height: 2),
                             xRadius: 1, yRadius: 1).fill()
            }
            if !flow && !highlighted && (record.end == nil || record.id == selected) {
                accent.withAlphaComponent(record.id == selected ? 0.08 : 0.05).setFill()
                let background = NSRect(x: rect.minX + 1, y: baseline - 2,
                    width: max(0, rect.width - 2), height: max(0, rect.height - baseline + 2))
                NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
            }
            let center = rect.midX
            let geometry = GLMPanelVisuals.historyBar(in: rect,
                baseline: GLMQuotaHistoryGeometry.plotBaseline,
                usedPercent: record.lastObservation.usedPercent)
            let trackPath = NSBezierPath(roundedRect: geometry.track, xRadius: 2, yRadius: 2)
            NSColor.secondaryLabelColor.withAlphaComponent(0.25).setFill()
            trackPath.fill()
            if var fill = geometry.fill {
                fill.size.height *= reveal.fraction(column: i, count: frames.count)
                NSGraphicsContext.saveGraphicsState()
                trackPath.addClip()
                let tint = pinned ? NSColor.labelColor : accent.withAlphaComponent(highlighted ? 1 : (flow ? 0.48 : 0.72))
                tint.setFill()
                // 填充与灰槽完全同位，底部被 trackPath 裁剪为同一轮廓。
                GLMPanelVisuals.topRoundedPath(in: fill, radius: 2).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            let text = GLMQuotaCycleDetails.dateLabel(record)
            let size = (text as NSString).size(withAttributes: labelAttributes)
            let dateFrame = GLMQuotaHistoryGeometry.dateFrame(in: rect)
            (text as NSString).draw(at: NSPoint(x: center - size.width / 2, y: dateFrame.minY), withAttributes: labelAttributes)
            let percentage = GLMQuotaHistoryGeometry.usedPercentLabel(record.lastObservation.usedPercent)
            let percentageSize = (percentage as NSString).size(withAttributes: percentageAttributes)
            let percentageFrame = GLMQuotaHistoryGeometry.percentageFrame(in: rect)
            (percentage as NSString).draw(at: NSPoint(x: center - percentageSize.width / 2, y: percentageFrame.minY), withAttributes: percentageAttributes)
        }
    }
}

final class GLMQuotaHistorySectionView: NSStackView {
    let canvas = GLMQuotaHistoryCanvas()
    private let firstLine = NSTextField(labelWithString: "")
    private let reading = NSTextField(labelWithString: "")
    private var records: [GLMQuotaCycleRecord]
    private var browser: GLMQuotaHistoryBrowser
    private let changed: (GLMQuotaHistoryBrowser, Bool) -> Void
    // 悬停/选择每次重建明细都要拼观测时间；formatter 静态缓存（仅主线程使用）
    private static let observationTimeFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateStyle = .medium; f.timeStyle = .medium
        return f
    }()
    init(records: [GLMQuotaCycleRecord], browser: GLMQuotaHistoryBrowser, accent: NSColor,
         pending: Bool, status: String?, flow: Bool = false, changed: @escaping (GLMQuotaHistoryBrowser, Bool) -> Void) {
        self.records = records; self.browser = browser; self.changed = changed
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 3; translatesAutoresizingMaskIntoConstraints = false
        guard let selected = browser.visibleSelection(records) else {
            for text in ["从首次成功读取周额度后开始记录", status ?? "历史按套餐连接保存，更换 Key 不自动合并"] {
                let line = NSTextField(wrappingLabelWithString: text)
                line.font = .systemFont(ofSize: 10)
                line.textColor = .secondaryLabelColor
                addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            }
            return
        }
        let range = browser.visibleRange(records)
        canvas.flow = flow
        canvas.comparisonID = flow ? browser.visibleComparison(records) : nil
        let controls = NSStackView(); controls.orientation = .horizontal; controls.alignment = .centerY; controls.spacing = 5
        let legend = NSTextField(labelWithString: "已用 / 距上限"); legend.font = .systemFont(ofSize: 10); legend.textColor = .secondaryLabelColor
        controls.addArrangedSubview(legend)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal); controls.addArrangedSubview(spacer)
        for (title, selector) in [("‹", #selector(older)), ((browser.pageAnchorID == nil ? "最近" : "历史") + "\(range.count)轮", #selector(latest)), ("›", #selector(newer)), ("更早", #selector(earlier))] {
            let b = NSButton(title: title, target: self, action: selector)
            b.identifier = .init("GLMRole.history." + NSStringFromSelector(selector))
            b.wantsLayer = true
            b.layer?.cornerRadius = 5
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
            b.alignment = .center
            b.font = .systemFont(ofSize: 11)
            b.isBordered = flow
            if flow { b.bezelStyle = .inline; b.showsBorderOnlyWhileMouseInside = true }
            switch selector {
            case #selector(older):
                b.setAccessibilityLabel("更早的周期")
                b.isEnabled = range.lowerBound > max(0, records.count - browser.loadedLimit)
            case #selector(newer):
                b.setAccessibilityLabel("更新的周期")
                b.isEnabled = range.upperBound < records.count
            case #selector(earlier):
                b.setAccessibilityLabel("加载更早记录")
                b.isEnabled = records.count > browser.loadedLimit
            default:
                b.setAccessibilityLabel("返回最新周期")
                b.isEnabled = !records.isEmpty
            }
            controls.addArrangedSubview(b)
        }
        addArrangedSubview(controls); controls.widthAnchor.constraint(equalTo: widthAnchor).isActive = true; controls.heightAnchor.constraint(equalToConstant: 22).isActive = true
        canvas.records = Array(records[range]); canvas.selected = records[selected].id; canvas.accent = accent
        canvas.setAccessibilityElement(true); canvas.setAccessibilityRole(.group)
        canvas.setAccessibilityLabel("额度周期回顾，使用左右方向键选择" + (flow ? "，空格固定或取消基准，Esc 退出比较" : ""))
        if flow {
            reading.identifier = .init("GLMRole.history.reading")
            reading.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            reading.textColor = accent
            reading.maximumNumberOfLines = 1
            reading.lineBreakMode = .byTruncatingTail
            reading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addArrangedSubview(reading)
            reading.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            reading.heightAnchor.constraint(equalToConstant: 18).isActive = true
        }
        canvas.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(canvas); canvas.widthAnchor.constraint(equalTo: widthAnchor).isActive = true; canvas.heightAnchor.constraint(equalToConstant: GLMQuotaHistoryGeometry.canvasHeight).isActive = true
        // Per-cycle percentages live under each date; keep only the period/status footer.
        // Exact credit readings remain available in the tooltip and accessibility value.
        firstLine.font = .systemFont(ofSize: 10)
        firstLine.textColor = .secondaryLabelColor
        firstLine.lineBreakMode = .byTruncatingTail
        firstLine.maximumNumberOfLines = 1
        firstLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addArrangedSubview(firstLine)
        firstLine.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        firstLine.heightAnchor.constraint(equalToConstant: 14).isActive = true
        show(canvas.selected, pending: pending, status: status)
        canvas.onHover = { [weak self] _ in
            guard let self else { return }
            self.show(self.canvas.activeID, pending: pending, status: status)
        }
        canvas.onClick = { [weak self] id in
            guard let self else { return }
            self.browser.select(id)
            self.canvas.selected = id
            self.canvas.hover = nil
            if flow {
                self.browser.comparisonID = self.canvas.comparisonID == id ? nil : id
                self.canvas.comparisonID = self.browser.comparisonID
            }
            self.canvas.updateHighlight()
            self.show(id, pending: pending, status: status)
            self.changed(self.browser, false)
        }
        canvas.onCancelComparison = { [weak self] in
            guard let self else { return }
            self.browser.comparisonID = nil
            self.canvas.comparisonID = nil
            self.canvas.updateHighlight()
            self.show(self.canvas.activeID, pending: pending, status: status)
            self.changed(self.browser, false)
        }
        canvas.onArrow = { [weak self] direction in
            guard let self else { return }
            let oldRange = self.browser.visibleRange(self.records)
            if flow, let active = self.canvas.activeID { self.browser.select(active) }
            self.browser.move(direction, records: self.records)
            let changedPage = oldRange != self.browser.visibleRange(self.records)
            self.canvas.hover = nil
            self.canvas.selected = self.browser.selectedCycleID
            if changedPage { self.browser.comparisonID = nil }
            self.canvas.updateHighlight()
            self.show(self.browser.selectedCycleID, pending: pending, status: status)
            self.changed(self.browser, changedPage)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func show(_ id: UUID?, pending: Bool, status: String?) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        let lines = GLMQuotaCycleDetails.lines(record)
        let suffix = [pending && record.end == nil ? "窗口变化待确认" : nil, status].compactMap { $0 }.joined(separator: " · ")
        // 原文保留在提示和辅助功能里。行内去掉重复的「约」，优先保留日期和原因。
        let compact = lines.0.replacingOccurrences(of: "（约） ·", with: " ·")
            .replacingOccurrences(of: "额度窗口变化（原因未确认）", with: "窗口变化，原因未确认")
        firstLine.stringValue = suffix.isEmpty ? compact : suffix + " · " + compact
        firstLine.toolTip = lines.0 + " · " + lines.1 + " · " + GLMQuotaCycleDetails.startExplanation(record)
            + " · 历史按套餐连接保存，更换 Key 不自动合并" + (suffix.isEmpty ? "" : " · " + suffix)
        let observationTime = "最后成功观测：" + Self.observationTimeFormatter.string(from: record.lastObservation.observedAt)
        firstLine.toolTip = (firstLine.toolTip ?? "") + " · " + observationTime
        if canvas.flow {
            let baseline = canvas.records.first { $0.id == canvas.comparisonID }
            let text = Self.flowReading(record, baseline: baseline)
            if text != reading.stringValue { GLMFlowMotion.enter(reading, y: 1, opacity: 0.65, duration: GLMFlowMotion.quick) }
            reading.stringValue = text
            reading.toolTip = text
            firstLine.toolTip = text + " · " + (firstLine.toolTip ?? "")
        }
        canvas.toolTip = firstLine.toolTip
        canvas.setAccessibilityValue((canvas.flow ? reading.stringValue + "，" : "") + lines.0 + "，" + lines.1 + "，" + GLMQuotaCycleDetails.startExplanation(record)
            + "，" + observationTime + (suffix.isEmpty ? "" : "，" + suffix))
    }
    static func flowReading(_ record: GLMQuotaCycleRecord, baseline: GLMQuotaCycleRecord?) -> String {
        let value = record.lastObservation.usedPercent
        let day = GLMQuotaCycleDetails.dateLabel(record)
        let reading = day + " 已用 " + GLMQuotaHistoryGeometry.usedPercentLabel(value)
        guard let baseline else { return reading + " · 点按固定基准" }
        if baseline.id == record.id { return reading + " · 已固定，再点取消" }
        let base = baseline.lastObservation.usedPercent
        guard (0...100).contains(value), (0...100).contains(base) else { return reading + " · 无法比较" }
        let diff = value - base
        let amount = abs(diff) < 0.01 ? "<0.01" : String(format: "%.2f", abs(diff))
            .replacingOccurrences(of: #"[.]?0+$"#, with: "", options: .regularExpression)
        let other = GLMQuotaCycleDetails.dateLabel(baseline)
        if diff == 0 { return day + " 已用与 " + other + " 持平" }
        let direction = diff > 0 ? " 多 " : " 少 "
        return day + " 已用比 " + other + direction + amount + " 个百分点"
    }

    @objc private func older() { browser.comparisonID = nil; browser.pageOlder(records); changed(browser, true) }
    @objc private func newer() { browser.comparisonID = nil; browser.pageNewer(records); changed(browser, true) }
    @objc private func latest() { browser.comparisonID = nil; browser.pageAnchorID = nil; browser.selectedCycleID = records.last?.id; changed(browser, true) }
    @objc private func earlier() { browser.comparisonID = nil; browser.loadEarlier(); browser.pageOlder(records); changed(browser, true) }
}
