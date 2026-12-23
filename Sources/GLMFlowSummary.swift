import AppKit

/// 明细收起时只预览可信数据。缩略图优先让位给精确读数，不参与键盘或读屏顺序。
enum GLMFlowPreview {
    case cycles([Double])
    case cache(Double)
    case search(Double)
    case meter(Double)

    static func history(_ history: GLMPanelSnapshot.HistoryCard) -> Self? {
        guard !history.pending, history.status == nil, !history.records.isEmpty else { return nil }
        let percentages = history.records.suffix(6).map { $0.lastObservation.usedPercent }
        guard percentages.allSatisfy({ (0...100).contains($0) }) else { return nil }
        return .cycles(percentages)
    }
}

final class GLMFlowSummaryView: NSView {
    let preview: GLMFlowPreview
    let contrast: Bool

    init(_ preview: GLMFlowPreview) {
        self.preview = preview
        self.contrast = GLMPanelUI.material.increasedContrast
        super.init(frame: .zero)
        setAccessibilityElement(false)
        setContentCompressionResistancePriority(.init(220), for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 45, height: 14) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width >= 20 else { return }
        let ink = GLMFlowPalette.accent
        let dim = ink.withAlphaComponent(contrast ? 0.54 : 0.32)
        func rect(_ frame: CGRect, active: Bool, radius: CGFloat = 1) {
            guard frame.width > 0, frame.height > 0 else { return }
            (active ? ink : dim).setFill()
            NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius).fill()
        }
        switch preview {
        case .cycles(let values):
            let step = bounds.width / 6
            for (i, value) in values.enumerated() {
                let x = bounds.width - step * CGFloat(values.count - i)
                let h = max(1, bounds.height * CGFloat(value) / 100)
                rect(CGRect(x: x, y: 0, width: step * 0.74, height: h), active: i == values.count - 1)
            }
        case .meter(let ratio):
            guard (0...1).contains(ratio) else { return }
            let track = CGRect(x: 0, y: 4.5, width: bounds.width, height: 5)
            rect(track, active: false, radius: 2.5)
            rect(CGRect(x: 0, y: 4.5, width: bounds.width * CGFloat(ratio), height: 5), active: true, radius: 2.5)
        case .search(let share):
            guard (0...1).contains(share) else { return }
            let first = CGFloat(share) * bounds.width
            rect(CGRect(x: 0, y: 4.5, width: first, height: 5), active: true, radius: 2)
            let start = first == 0 ? 0 : first + 1.5
            rect(CGRect(x: start, y: 4.5, width: bounds.width - start, height: 5), active: false, radius: 2)
        case .cache(let hit):
            guard (0...1).contains(hit) else { return }
            let step = bounds.width / 18
            for i in 0..<18 {
                let frame = CGRect(x: CGFloat(i) * step, y: 3, width: step * 0.62, height: 8)
                rect(frame, active: false)
                let ratio = min(1, max(0, CGFloat(hit) * 18 - CGFloat(i)))
                rect(CGRect(x: frame.minX, y: frame.minY, width: frame.width * ratio, height: 8), active: true)
            }
        }
    }
}
