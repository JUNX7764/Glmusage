import AppKit

/// 固定热区里的符号与文字按可见轮廓成组居中。保留 NSButton 的标题、按键、辅助功能和跟踪。
final class GLMIconAction: GLMPanelAction, GLMFlowMotionStopping {
    private let symbol = NSImageView()
    private var indicator: NSProgressIndicator?
    private var trailingSymbol = false

    func centerIcon(trailing: Bool = false, indicator: NSProgressIndicator? = nil) {
        alignment = .center
        trailingSymbol = trailing
        self.indicator = indicator
        if let indicator {
            addSubview(indicator)
        } else if let image {
            symbol.image = image
            symbol.contentTintColor = contentTintColor
            symbol.setAccessibilityElement(false)
            symbol.wantsLayer = true
            symbol.identifier = .init("GLMActionSymbol")
            addSubview(symbol)
        }
        needsLayout = true
    }

    // NSButtonCell 的 imageHugsTitle 仍会把 SF Symbols 的边距和字形留白计入组宽。
    // Core Text 使用向上的坐标系，基线由字形边界反推，避免依赖空格和固定像素补偿。
    private var line: CTLine { CTLineCreateWithAttributedString(attributedTitle) }
    private var layoutMetrics: (icon: NSRect, baseline: NSPoint) {
        let text = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let size = symbol.image?.size ?? .zero
        let ink = indicator != nil ? NSRect(x: 0, y: 0, width: 12, height: 12)
                                   : symbol.image?.alignmentRect ?? .zero
        let gap: CGFloat = text.width > 0 && ink.width > 0 ? 5 : 0
        let start = bounds.midX - (text.width + ink.width + gap) / 2
        let x = start + (trailingSymbol ? text.width + gap : 0)
        let scale = window?.backingScaleFactor ?? 2
        func align(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let icon: NSRect
        if indicator != nil {
            icon = NSRect(x: align(x), y: align(bounds.midY - ink.height / 2), width: ink.width, height: ink.height)
        } else {
            icon = NSRect(x: align(x - ink.minX),
                          y: align(bounds.midY + (isFlipped ? ink.midY - size.height : -ink.midY)),
                          width: size.width, height: size.height)
        }
        let origin = NSPoint(x: align(start + (trailingSymbol ? 0 : ink.width + gap) - text.minX),
                             y: align(bounds.midY - text.midY))
        return (icon, origin)
    }

    func syncBusyIndicator() {
        guard let indicator else { return }
        if GLMFlowMotion.allowed(self) { indicator.startAnimation(nil) }
        else { indicator.stopAnimation(nil) }
    }

    func stopMotion() { indicator?.stopAnimation(nil) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBusyIndicator()
    }

    override func layout() {
        super.layout()
        (indicator as NSView? ?? symbol).frame = layoutMetrics.icon
    }

    override var wantsUpdateLayer: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        updateBackground()
        guard !title.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if isFlipped {
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.textMatrix = .identity
        context.textPosition = layoutMetrics.baseline
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
