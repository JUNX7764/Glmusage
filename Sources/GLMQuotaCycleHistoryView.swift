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

final class GLMQuotaHistoryCanvas: NSView {
    var records: [GLMQuotaCycleRecord] = []
    var selected: UUID?
    var hover: UUID?
    var accent = NSColor.systemGreen
    var onHover: ((UUID?) -> Void)?
    var onClick: ((UUID) -> Void)?
    var onArrow: ((Int) -> Void)?
    private var tracking: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.acceptsMouseMovedEvents = true }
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
        let id = record(at: event.locationInWindow)
        guard id != hover else { return }
        hover = id
        needsDisplay = true
        onHover?(id)
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        guard hover != nil else { return }
        hover = nil
        needsDisplay = true
        onHover?(nil)
    }
    override func mouseDown(with event: NSEvent) {
        guard let id = record(at: event.locationInWindow) else { return }
        window?.makeFirstResponder(self); selected = id; needsDisplay = true; onClick?(id)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 123 { onArrow?(-1) }
        else if event.keyCode == 124 { onArrow?(1) }
        else { super.keyDown(with: event) }
    }
    override func draw(_ dirtyRect: NSRect) {
        let frames = GLMQuotaHistoryGeometry.columns(width: bounds.width, height: bounds.height, count: records.count)
        let labelAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor]
        let percentageAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.labelColor]
        ("100%" as NSString).draw(at: NSPoint(x: 0, y: bounds.height - 13), withAttributes: labelAttributes)
        for (i, rect) in frames.enumerated() {
            let record = records[i], highlighted = (hover ?? selected) == record.id
            let baseline = GLMQuotaHistoryGeometry.plotBaseline
            if record.end == nil || record.id == selected || highlighted {
                accent.withAlphaComponent(highlighted ? 0.11 : record.id == selected ? 0.08 : 0.05).setFill()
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
            if let fill = geometry.fill {
                NSGraphicsContext.saveGraphicsState()
                trackPath.addClip()
                accent.withAlphaComponent(highlighted ? 1 : 0.72).setFill()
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
    private var records: [GLMQuotaCycleRecord]
    private var browser: GLMQuotaHistoryBrowser
    private let changed: (GLMQuotaHistoryBrowser, Bool) -> Void
    // 悬停/选择每次重建明细都要拼观测时间；formatter 静态缓存（仅主线程使用）
    private static let observationTimeFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateStyle = .medium; f.timeStyle = .medium
        return f
    }()
    init(records: [GLMQuotaCycleRecord], browser: GLMQuotaHistoryBrowser, accent: NSColor,
         pending: Bool, status: String?, changed: @escaping (GLMQuotaHistoryBrowser, Bool) -> Void) {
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
        let controls = NSStackView(); controls.orientation = .horizontal; controls.alignment = .centerY; controls.spacing = 5
        let legend = NSTextField(labelWithString: "已用 / 距上限"); legend.font = .systemFont(ofSize: 10); legend.textColor = .secondaryLabelColor
        controls.addArrangedSubview(legend)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal); controls.addArrangedSubview(spacer)
        for (title, selector) in [("‹", #selector(older)), ((browser.pageAnchorID == nil ? "最近" : "历史") + "\(range.count)轮", #selector(latest)), ("›", #selector(newer)), ("更早", #selector(earlier))] {
            let b = NSButton(title: title, target: self, action: selector)
            b.isBordered = false; b.font = .systemFont(ofSize: 11)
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
        canvas.setAccessibilityLabel("额度周期回顾，使用左右方向键选择")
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
        canvas.onHover = { [weak self] id in
            guard let self else { return }
            self.show(id ?? self.canvas.selected, pending: pending, status: status)
        }
        canvas.onClick = { [weak self] id in guard let self else { return }; self.browser.select(id); self.show(id, pending: pending, status: status); self.changed(self.browser, false) }
        canvas.onArrow = { [weak self] direction in
            guard let self else { return }
            let oldRange = self.browser.visibleRange(self.records)
            self.browser.move(direction, records: self.records)
            let changedPage = oldRange != self.browser.visibleRange(self.records)
            self.canvas.hover = nil
            self.canvas.selected = self.browser.selectedCycleID
            self.canvas.needsDisplay = true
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
        canvas.toolTip = firstLine.toolTip
        canvas.setAccessibilityValue(lines.0 + "，" + lines.1 + "，" + GLMQuotaCycleDetails.startExplanation(record)
            + "，" + observationTime + (suffix.isEmpty ? "" : "，" + suffix))
    }
    @objc private func older() { browser.pageOlder(records); changed(browser, true) }
    @objc private func newer() { browser.pageNewer(records); changed(browser, true) }
    @objc private func latest() { browser.pageAnchorID = nil; browser.selectedCycleID = records.last?.id; changed(browser, true) }
    @objc private func earlier() { browser.loadEarlier(); browser.pageOlder(records); changed(browser, true) }
}
