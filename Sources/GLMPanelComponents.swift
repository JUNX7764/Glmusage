import Cocoa

// MARK: - App

final class GLMPanelStack: NSStackView { override var isFlipped: Bool { true } }

// 面板根容器：底栏退出按钮移除后 ⌘Q 失去常驻 responder（NSMenuItem keyEquivalent 仅在
// 菜单跟踪期间有效），在此兜底拦截面板窗口内的 ⌘Q 转交 onQuit；其余按键原样交还
// super（子视图遍历继续，刷新按钮的 ⌘R 不受影响）。
final class GLMPanelRootView: NSView {
    var quitHandler: (() -> Void)?
    var appearanceChangeHandler: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChangeHandler?()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 修饰键精确匹配 ⌘Q（不含 ⇧/⌥/⌃）：⌘⇧Q 是系统注销快捷键，宽匹配会抢走它
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
            quitHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum GLMPanelBackgroundStyle: String, CaseIterable {
    case solid, liquidGlass, classicMaterial
    static let defaultsKey = "panelBackgroundStyle"
    var title: String {
        switch self { case .solid: return "纯色"; case .liquidGlass: return "液态玻璃"; case .classicMaterial: return "经典毛玻璃" }
    }
    static func parse(_ raw: String?) -> Self { Self(rawValue: raw ?? "") ?? .solid }
    func effective(liquidSupported: Bool, reduceTransparency: Bool) -> Self {
        if reduceTransparency { return .solid }
        return self == .liquidGlass && !liquidSupported ? .classicMaterial : self
    }
}

final class GLMPanelBackground: NSView {
    var flow = false { didSet { if oldValue != flow { needsDisplay = true } } }
    var opacity: CGFloat = 1 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = flow ? GLMRemainingColor.dynamic(0x202524, 0xFAFCFA) : GLMPanelMaterial.solid.canvas
            layer?.backgroundColor = fill.withAlphaComponent(opacity).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// Colors describe remaining credit, including a neutral unknown state.
enum GLMRemainingColor {
    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    /// 明暗两态动态色：余量色阶与峰谷卡主题色（GLMPeakTint）共用同一解码与外观解析
    static func dynamic(_ dark: UInt32, _ light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    static func color(_ remaining: Double?) -> NSColor {
        NSColor(name: nil) { appearance in
            color(remaining, appearance: appearance)
        }
    }

    static func color(_ remaining: Double?, appearance: NSAppearance) -> NSColor {
        guard let r = remaining else { return .labelColor }
        let percent = Int((r * 100).rounded())
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if percent >= 80 { return rgb(dark ? 0x96CDA7 : 0x3E8660) }
        if percent >= 40 { return .labelColor }
        if percent >= 20 { return rgb(dark ? 0xE5A37D : 0xB46539) }
        return rgb(dark ? 0xF08B94 : 0xC8404A)
    }
}
final class GLMPanelCard: NSView {
    static let contentInset: CGFloat = 10
    static let verticalInset: CGFloat = 8
    static let cornerRadius: CGFloat = 12

    let material: GLMPanelMaterial
    let content = GLMPanelStack()
    let flow: GLMFlowSurface?
    private(set) var materialFace: GLMPanelMaterialFace?

    init(material: GLMPanelMaterial = GLMPanelUI.material, flow: GLMFlowSurface? = nil) {
        self.material = material
        self.flow = flow
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        if let flow {
            let backing = GLMFlowSurfaceView(flow)
            backing.frame = bounds
            backing.autoresizingMask = [.width, .height]
            addSubview(backing)
        } else {
            layer?.cornerRadius = Self.cornerRadius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 0.5
        }
        if flow == nil, material.usesGlass {
            let face = GLMPanelMaterialFace(material: material)
            face.translatesAutoresizingMaskIntoConstraints = false
            materialFace = face
            addSubview(face)
            NSLayoutConstraint.activate([
                face.topAnchor.constraint(equalTo: topAnchor),
                face.bottomAnchor.constraint(equalTo: bottomAnchor),
                face.leadingAnchor.constraint(equalTo: leadingAnchor),
                face.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        content.wantsLayer = true
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let side = flow == nil ? Self.contentInset : GLMFlowPalette.inset
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: flow?.top ?? Self.verticalInset),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(flow?.bottom ?? Self.verticalInset)),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard flow == nil else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = material.cardFill.cgColor
            layer?.borderColor = material.cardBorder.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

class GLMPanelAction: NSButton, GLMFlowMotionStopping {
    let material = GLMPanelUI.material
    var prominent = false { didSet { needsDisplay = true } }
    var subtleBackground = false { didSet { needsDisplay = true } }
    // pillNeutral：版本胶囊专用新视觉态（常驻 6% / hover 12%），只影响该按钮，
    // 不改动其他按钮的普通 hover 分支（0/8%）
    var pillNeutral = false { didSet { needsDisplay = true } }
    var flowTint: NSColor? { didSet { needsDisplay = true } }
    private var hovered = false {
        didSet { if oldValue != hovered { needsDisplay = true } }
    }
    private(set) var press: CALayer?
    private var pressing = false
    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
        showPressure(flag && isEnabled)
    }

    /// 仅压下按钮内侧的软边。NSButtonCell 自身跟踪鼠标和程序化 highlight 共用同一状态。
    private func showPressure(_ down: Bool) {
        if !isEnabled, press != nil { clearPressure() }
        guard down != pressing else { return }
        guard isEnabled, GLMFlowMotion.allowed(self), let layer, !bounds.isEmpty else { clearPressure(); return }
        pressing = down
        if down { GLMFlowMotion.pulse(self, color: flowTint ?? .labelColor, strength: 0.20) }
        let plate = press ?? CALayer()
        let scale = GLMFlowMotion.displayed(plate, "transform.scale")
        let opacity = press == nil ? 0 : GLMFlowMotion.displayed(plate, "opacity")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if press == nil { press = plate; layer.addSublayer(plate) }
        plate.bounds = bounds.insetBy(dx: 1, dy: 1)
        plate.position = CGPoint(x: bounds.midX, y: bounds.midY)
        plate.cornerRadius = min(layer.cornerRadius, plate.bounds.height / 2)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = flowTint ?? NSColor.labelColor
            plate.borderColor = tint.withAlphaComponent(0.46).cgColor
            plate.borderWidth = 1
            plate.backgroundColor = tint.withAlphaComponent(material.increasedContrast ? 0 : 0.07).cgColor
        }
        let target = down ? 1 - min(0.15, 18 / bounds.width) : 1
        let duration = down ? GLMFlowMotion.quick * 0.45 : GLMFlowMotion.geometry
        plate.transform = CATransform3DMakeScale(target, target, 1)
        plate.opacity = down ? 1 : 0
        GLMFlowMotion.animate(plate, "transform.scale", from: scale, to: target, duration: duration, spring: !down)
        GLMFlowMotion.animate(plate, "opacity", from: opacity, to: plate.opacity, duration: duration,
                              timing: CAMediaTimingFunction(name: down ? .easeOut : .easeIn))
    }

    func stopMotion() { clearPressure() }
    private func clearPressure() {
        pressing = false
        press?.removeFromSuperlayer()
        press = nil
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateBackground() }

    func updateBackground() {
        showPressure(isHighlighted && isEnabled)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let active = isEnabled && (hovered || isHighlighted)
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let color: NSColor
            if let flowTint {
                color = flowTint.withAlphaComponent(active ? 0.24 : (material.increasedContrast ? 0.18 : 0.105))
            } else if prominent {
                color = GLMPeakTint.prominentFill.withAlphaComponent(active ? 0.8 : 1)
            } else if subtleBackground, material.usesGlass {
                color = GLMPeakTint.accent.withAlphaComponent(active ? (dark ? 0.40 : 0.30) : (dark ? 0.28 : 0.20))
            } else if subtleBackground {
                color = GLMPeakTint.accent.withAlphaComponent(active ? 0.28 : 0.18)
            } else if pillNeutral {
                color = NSColor.labelColor.withAlphaComponent(active ? (material.usesGlass ? 0.15 : 0.12) : (material.usesGlass ? 0.09 : 0.06))
            } else {
                color = NSColor.labelColor.withAlphaComponent(active ? (material.increasedContrast ? 0.20 : 0.12) : 0)
            }
            let oldColor = layer?.backgroundColor
            let fill = isEnabled && isHighlighted
                ? (prominent ? NSColor.black.blended(withFraction: 0.7, of: GLMPeakTint.prominentFill) ?? color
                             : (flowTint ?? .labelColor).withAlphaComponent(0.24))
                : color
            layer?.backgroundColor = fill.cgColor
            if let oldColor, oldColor != fill.cgColor, GLMFlowMotion.allowed(self) {
                GLMFlowMotion.animate(layer, "backgroundColor",
                    from: layer?.presentation()?.backgroundColor ?? oldColor, to: fill.cgColor, duration: GLMFlowMotion.quick)
            }
            layer?.borderWidth = material.usesGlass && (prominent || subtleBackground || pillNeutral) ? 0.5 : 0
            layer?.borderColor = material.usesGlass && (subtleBackground || prominent)
                ? GLMPeakTint.accent.withAlphaComponent(dark ? 0.30 : 0.22).cgColor
                : (material.usesGlass && pillNeutral ? NSColor.labelColor.withAlphaComponent(0.12).cgColor : nil)
            if material.isLiquid, subtleBackground {
                layer?.cornerRadius = max(layer?.cornerRadius ?? 6, 12)
            } else if material.isLiquid, prominent {
                layer?.cornerRadius = max(layer?.cornerRadius ?? 6, 10)
            }
            layer?.cornerCurve = .continuous
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    // 行内文本和图标只负责显示；整个按钮区域统一接收鼠标事件。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    // 面板每 10s 重建、行随布局/滚动在光标下位移时，.inVisibleRect 的合成 enter 可能带过期
    // 位置，area 在 updateTrackingAreas 被换新时配对的 exit 也可能被吞掉，高亮就残留在
    // 鼠标并不在的行上。enter 用实时光标位置校验；area 换新时自查一次，补发丢失的 exit。
    private var mouseIsInside: Bool {
        guard let win = window else { return false }
        let point = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let local = convert(point, from: nil)
        return bounds.contains(local) && visibleRect.contains(local)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        if hovered && !mouseIsInside { hovered = false }
    }
    override func mouseEntered(with event: NSEvent) { hovered = mouseIsInside }
    override func mouseExited(with event: NSEvent) { hovered = false }
    // 离线回归只读钩子：断言「悬停高亮 ⇔ 真实光标在视图内」（逐卡替换后无 hover 残留）
    var isHoveredForTesting: Bool { hovered }
}

// 6px 更新提示圆点（版本胶囊右上角钉挂，可越出按钮边界 2pt）：accent 主题色随明暗外观
// 即时刷新。圆点与版本按钮同级，避开圆角裁剪，点击仍交给按钮。
final class GLMAccentDotView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = GLMPeakTint.accent.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// 面板强调色仅用于重要数值、操作和选中状态。
enum GLMPeakTint {
    static var accent: NSColor { GLMRemainingColor.dynamic(0x96CDA7, 0x3E8660) }
    static var warm: NSColor { GLMRemainingColor.dynamic(0xE5A37D, 0xB46539) }
    // prominent 按钮深色底（与 accent 同色系，更深）
    static var prominentFill: NSColor { NSColor(srgbRed: 0.04, green: 0.32, blue: 0.22, alpha: 1) }
}

extension GLMPanelSnapshot.QuotaCard.Window {
    var detailColor: NSColor {
        guard let delta = comparison?.difference, delta != 0 else { return .labelColor }
        return delta > 0 ? GLMPeakTint.accent : GLMPeakTint.warm
    }
}

final class GLMQuotaBar: NSView, GLMFlowMotionStopping {
    enum Style { case classic, flowHeader, flowBody }
    let reveal = GLMPlotReveal()
    func illuminate(delay: TimeInterval = 0, continuing epoch: TimeInterval? = nil) {
        guard let remaining, remaining > 0, !windowSnapshot.muted, !showsDetail else { return }
        reveal.start(in: self, delay: delay, continuing: epoch)
    }

    private let style: Style
    private var isFlow: Bool { style != .classic }
    private var barHeight: CGFloat {
        guard isFlow else { return 8 }
        return kind == .fiveHour ? ExplorerQuotaBarMetrics.primaryHeight : ExplorerQuotaBarMetrics.secondaryHeight
    }
    private let remaining: Double?
    private(set) var displayedRemaining: Double?
    private var fillTween: GLMFlowTween?
    private var gapTween: GLMFlowTween?
    private var gapAmount = 0.0
    private var frameTimer: Timer?
    private var pressed = false
    private(set) var pinned = false
    var onPin: ((Bool) -> Bool)?
    var onPinChanged: ((Bool) -> Void)?
    var animatingFill: Bool { fillTween != nil }

    func continueFill(from old: Double?) {
        guard GLMFlowMotion.allowed(self), let old, let remaining, old != remaining else { return }
        displayedRemaining = old
        fillTween = .init(from: old, to: remaining, start: ProcessInfo.processInfo.systemUptime,
                          duration: GLMFlowMotion.geometry)
        startFrames()
    }

    private func startFrames() {
        guard frameTimer == nil else { return }
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard GLMFlowMotion.allowed(self) else { self.stopMotion(); return }
            let now = ProcessInfo.processInfo.systemUptime
            if let fill = self.fillTween {
                self.displayedRemaining = fill.value(at: now)
                if self.displayedRemaining == fill.to { self.fillTween = nil }
            }
            if let gap = self.gapTween {
                self.gapAmount = gap.value(at: now)
                if self.gapAmount == gap.to { self.gapTween = nil }
            }
            self.needsDisplay = true
            // 余额和差值共用这个时钟。它们自然结束时，独立的额度高光可能还在播放。
            if self.fillTween == nil && self.gapTween == nil {
                timer.invalidate()
                self.frameTimer = nil
            }
        }
        frameTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopMotion() {
        reveal.finish()
        frameTimer?.invalidate()
        frameTimer = nil
        fillTween = nil
        gapTween = nil
        gapAmount = showsDetail ? 1 : 0
        displayedRemaining = remaining
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            pressed = false
            hovered = false
            focused = false
            stopMotion()
        }
    }

    deinit { frameTimer?.invalidate() }
    private let pacePermille: Int?
    private let kind: GLMQuotaWindowKind
    private let windowSnapshot: GLMPanelSnapshot.QuotaCard.Window
    private let detailText: String?
    private var hovered = false { didSet { reportInteraction() } }
    private var focused = false { didSet { reportInteraction() } }
    private(set) var showsDetail = false
    var onInteraction: ((Bool) -> Void)?

    var trackFrame: CGRect {
        CGRect(x: 0, y: bounds.midY - barHeight / 2, width: bounds.width, height: barHeight)
    }
    var markerFrame: CGRect? {
        pacePermille.flatMap {
            GLMQuotaBarGeometry.markerFrame(width: bounds.width, barY: bounds.minY,
                                            height: bounds.height, pacePermille: $0, flow: isFlow)
        }
    }
    private func visibleDots(avoiding marker: CGRect?) -> [CGRect] {
        GLMQuotaBarGeometry.dotFrames(in: trackFrame, divisions: kind.divisions, flow: isFlow).filter {
            !GLMQuotaBarGeometry.dot($0, collidesWith: marker)
        }
    }
    private var comparisonGapFrame: CGRect? {
        guard var gap = GLMQuotaBarGeometry.comparisonGapFrame(width: bounds.width, remaining: displayedRemaining,
            pacePermille: pacePermille, showsDetail: gapAmount > 0, flow: isFlow) else { return nil }
        if let pacePermille, let displayedRemaining, displayedRemaining < Double(pacePermille) / 1000 {
            gap.origin.x += gap.width * (1 - gapAmount)
        }
        gap.size.width *= gapAmount
        return gap
    }

    var dotCountForTesting: Int { kind.divisions - 1 }
    var visibleDotFramesForTesting: [CGRect] { visibleDots(avoiding: markerFrame) }
    var comparisonGapFrameForTesting: CGRect? { comparisonGapFrame }

    init(name: String, window: GLMPanelSnapshot.QuotaCard.Window, style: Style = .classic) {
        self.style = style
        self.windowSnapshot = window
        remaining = window.barFill.map { Double($0) / 200 }
        displayedRemaining = remaining
        pacePermille = window.pacePermille
        kind = window.kind
        detailText = style == .classic ? window.interactionDetail : window.comparison?.detailText
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: isFlow ? ExplorerQuotaBarMetrics.canvasHeight : 14).isActive = true
        focusRingType = .default
        toolTip = style != .classic ? nil : window.barHint + (detailText == nil ? "" : "；悬停或 Tab 聚焦查看匀速折算详情")
        setAccessibilityElement(true)
        if isFlow && detailText != nil {
            setAccessibilityRole(.button)
            setAccessibilityHelp("按空格或点按固定匀速差值，再按取消")
        } else { setAccessibilityRole(.image) }
        setAccessibilityLabel([name, window.barHint, window.comparison?.detailText]
            .compactMap { $0 }.joined(separator: "，"))
        setAccessibilityValue(window.resetText)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { detailText != nil }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 0, dy: 1) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 5, yRadius: 5).fill()
    }
    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder, super.becomeFirstResponder() else { return false }
        focused = true
        return true
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focused = false
        return true
    }
    func setRowHovered(_ value: Bool) { hovered = value }

    func setPinned(_ active: Bool) {
        guard isFlow, detailText != nil, pinned != active else { return }
        pinned = active
        onPinChanged?(active)
        reportInteraction()
        setAccessibilityValue(pinned ? "已固定，" + (detailText ?? "") : (showsDetail ? detailText : windowSnapshot.resetText))
        needsDisplay = true
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPin, window != nil else { return false }
        return onPin(!pinned)
    }

    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode), onPin != nil {
            if !event.isARepeat { _ = accessibilityPerformPress() }
        } else if event.keyCode == 53, pinned { _ = onPin?(false) }
        else { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        if onPin != nil { pressed = true } else { super.mouseDown(with: event) }
    }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, window != nil else { super.mouseUp(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point), visibleRect.contains(point) { _ = accessibilityPerformPress() }
    }

    private func reportInteraction() {
        let next = detailText != nil && (hovered || focused || pinned)
        guard next != showsDetail else { return }
        showsDetail = next
        reveal.finish()
        let target = next ? 1.0 : 0.0
        if isFlow, GLMFlowMotion.allowed(self), gapAmount != target {
            gapTween = .init(from: gapAmount, to: target, start: ProcessInfo.processInfo.systemUptime,
                             duration: GLMFlowMotion.quick)
            startFrames()
        } else {
            gapTween = nil
            gapAmount = target
        }
        needsDisplay = true
        setAccessibilityValue(next ? detailText : windowSnapshot.resetText)
        onInteraction?(next)
    }

    override func draw(_ dirtyRect: NSRect) {
        let onHeader = style == .flowHeader
        let radius = barHeight / 2
        let track = trackFrame
        (onHeader ? NSColor.white.withAlphaComponent(0.23) : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        var fill = track
        fill.size.width = 0
        if let remaining = displayedRemaining, remaining > 0 {
            fill.size.width = track.width * CGFloat(min(1, remaining))
            let path = NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius)
            // 入场沿真实填充轮廓着色，刻度、参考线和余量色档始终按实际余额表示。
            let low = windowSnapshot.persistentPaceWarning != nil || (kind == .sevenDay && (self.remaining ?? remaining) <= 0.10)
            if onHeader && !windowSnapshot.muted {
                let start = GLMFlowPalette.color(low ? 0xFFE3BA : 0xCEFFED)
                let end = GLMFlowPalette.color(low ? 0xFFA47E : (kind == .fiveHour ? 0x83EFBF : 0x8FDDC7))
                NSGradient(starting: start, ending: end)?.draw(in: path, angle: 0)
            } else if style == .flowBody && !windowSnapshot.muted {
                (low ? GLMPeakTint.warm : GLMFlowPalette.accent).setFill()
                path.fill()
            } else {
                let dim = onHeader ? NSColor.white.withAlphaComponent(0.4) : NSColor.secondaryLabelColor
                (windowSnapshot.muted ? dim : GLMRemainingColor.color(self.remaining)).setFill()
                path.fill()
            }
            if reveal.progress < 1 {
                let t = 1 - pow(1 - reveal.progress, 2)
                let head = (fill.width + 52) * t - 26
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                let shade = onHeader ? GLMFlowPalette.base : NSColor.windowBackgroundColor
                shade.withAlphaComponent(GLMFlowMotion.increasedContrast ? 0.26 : 0.65).setFill()
                NSRect(x: head, y: fill.minY, width: max(0, fill.maxX - head), height: fill.height).fill()
                if isFlow && !GLMFlowMotion.increasedContrast && !GLMFlowMotion.solid {
                    NSGradient(colors: [NSColor.white.withAlphaComponent(0), .white, NSColor.white.withAlphaComponent(0)])?
                        .draw(in: CGRect(x: head - 26, y: fill.minY, width: 52, height: fill.height), angle: 0)
                }
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        let marker = markerFrame
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let trackDot = onHeader ? NSColor.white.withAlphaComponent(0.74)
            : (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.35)
        let fillDot = onHeader ? GLMFlowPalette.base.withAlphaComponent(0.75)
            : (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.55)
        for dot in visibleDots(avoiding: marker) {
            trackDot.setFill()
            NSBezierPath(ovalIn: dot).fill()
            guard remaining != nil,
                  GLMQuotaBarGeometry.filledWidth(dot: dot, fillEnd: fill.maxX) > 0 else { continue }
            // 同一圆形在填充侧重新裁切绘制，跨边缘时两侧分别与轨道/填充保持对比。
            NSGraphicsContext.current?.saveGraphicsState()
            NSBezierPath(rect: fill).addClip()
            fillDot.setFill()
            NSBezierPath(ovalIn: dot).fill()
            NSGraphicsContext.current?.restoreGraphicsState()
        }

        if let gap = comparisonGapFrame {
            (onHeader ? windowSnapshot.flowDeltaTint : windowSnapshot.detailColor).setFill()
            let line = backingAlignedRect(gap, options: .alignAllEdgesNearest)
            if isFlow {
                let cap = min(line.width, line.height) / 2
                NSBezierPath(roundedRect: line, xRadius: cap, yRadius: cap).fill()
            } else {
                line.fill()
            }
        }

        // 流光页首和正文均用深色描边，经典继续跟随系统外观。
        guard let marker else { return }
        if isFlow, showsDetail {
            (onHeader ? GLMFlowPalette.mint : GLMFlowPalette.accent).withAlphaComponent(pinned ? 0.6 : 0.30).setFill()
            NSBezierPath(roundedRect: marker.insetBy(dx: -2, dy: -1), xRadius: 3, yRadius: 3).fill()
        }
        let border = isFlow ? ExplorerQuotaBarMetrics.markerBorder : 1
        (isFlow ? GLMFlowPalette.header : NSColor.windowBackgroundColor).setFill()
        NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
        (isFlow ? NSColor.white : NSColor.labelColor).setFill()
        marker.insetBy(dx: border, dy: border).fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// 整行悬停与进度条 Tab 聚焦共用同一详情开关。
final class GLMQuotaInteractionStack: NSStackView {
    private let progress: GLMQuotaBar
    private var tracking: NSTrackingArea?
    var onBarEnter: (() -> Void)? {
        didSet { clipsToBounds = onBarEnter != nil }
    }
    private var insideBar = false
    init(progress: GLMQuotaBar) {
        self.progress = progress
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    private func installBarTracking() {
        guard tracking == nil, progress.acceptsFirstResponder || onBarEnter != nil,
              let window, !bounds.isEmpty else { return }
        // 后台刷新可能在指针下重建额度卡，原地停留不算再次移入。
        insideBar = bounds.intersection(visibleRect).contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func layout() {
        super.layout()
        installBarTracking()
    }
    override func mouseEntered(with event: NSEvent) {
        progress.setRowHovered(true)
        guard !insideBar else { return }
        insideBar = true
        onBarEnter?()
    }
    override func mouseExited(with event: NSEvent) {
        insideBar = false
        progress.setRowHovered(false)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { installBarTracking() }
        else if let tracking {
            removeTrackingArea(tracking)
            self.tracking = nil
            insideBar = false
        }
    }
}

// 浅底圆角小底座：头部套餐 badge 与两项比较条共用（跟随明暗外观重画）
final class GLMPillBackground: NSView {
    var radius: CGFloat = 4
    var backgroundAlpha: CGFloat = 0.12
    var planTier: GLMPlanTier?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // wantsLayer 必须自建：updateLayer 只在 layer-backed 时被调用，
        // cornerRadius 不设会退化成直角矩形（badge 参考图为圆角 pill）
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = radius
            layer?.masksToBounds = true
            let base: NSColor = planTier?.theme ?? .secondaryLabelColor
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = base.withAlphaComponent(planTier == nil ? backgroundAlpha : (dark ? 0.19 : 0.10)).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// 选中底色和按钮立即就位。只有底部细线滑动，连续切换时从屏幕上的实际位置接续。
final class GLMPeriodLens: NSView {
    private let indicator = CALayer()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(false)
        indicator.cornerRadius = 1
        layer?.addSublayer(indicator)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let width = min(20, bounds.width * 0.50)
        indicator.frame = CGRect(x: bounds.midX - width / 2, y: 0, width: width, height: 2)
        effectiveAppearance.performAsCurrentDrawingAppearance { indicator.backgroundColor = GLMFlowPalette.accent.cgColor }
        CATransaction.commit()
    }

    var displayedX: CGFloat {
        frame.midX + GLMFlowMotion.displayed(indicator, "position.x") - indicator.position.x
    }
    func select(from x: CGFloat) {
        guard GLMFlowMotion.allowed(self) else { return }
        GLMFlowMotion.animate(indicator, "position.x", from: indicator.position.x + x - frame.midX,
                              to: indicator.position.x, duration: GLMFlowMotion.geometry, spring: true)
    }
}
