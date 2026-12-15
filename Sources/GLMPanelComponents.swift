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
    var opacity: CGFloat = 1 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = GLMPanelMaterial.solid.canvas.withAlphaComponent(opacity).cgColor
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
    static let contentInset: CGFloat = 14
    static let verticalInset: CGFloat = 12
    static let cornerRadius: CGFloat = 12

    let material: GLMPanelMaterial
    let content = GLMPanelStack()
    private(set) var materialFace: GLMPanelMaterialFace?

    init(material: GLMPanelMaterial = GLMPanelUI.material) {
        self.material = material
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        if material.usesGlass {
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
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalInset),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalInset),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.contentInset),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.contentInset)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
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

final class GLMPanelAction: NSButton {
    let material = GLMPanelUI.material
    var prominent = false { didSet { needsDisplay = true } }
    var subtleBackground = false { didSet { needsDisplay = true } }
    // pillNeutral：版本胶囊专用新视觉态（常驻 6% / hover 12%），只影响该按钮，
    // 不改动其他按钮的普通 hover 分支（0/8%）
    var pillNeutral = false { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let active = hovered || isHighlighted
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let color: NSColor
            if prominent {
                color = GLMPeakTint.prominentFill.withAlphaComponent(active ? 0.8 : 1)
            } else if subtleBackground, material.usesGlass {
                color = GLMPeakTint.accent.withAlphaComponent(active ? (dark ? 0.40 : 0.30) : (dark ? 0.28 : 0.20))
            } else if subtleBackground {
                color = GLMPeakTint.accent.withAlphaComponent(active ? 0.28 : 0.18)
            } else if pillNeutral {
                color = NSColor.labelColor.withAlphaComponent(active ? (material.usesGlass ? 0.15 : 0.12) : (material.usesGlass ? 0.09 : 0.06))
            } else {
                color = NSColor.labelColor.withAlphaComponent(active ? (material.usesGlass ? 0.10 : 0.08) : 0)
            }
            layer?.backgroundColor = color.cgColor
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
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    // 面板每 10s 重建、行随布局/滚动在光标下位移时，.inVisibleRect 的合成 enter 可能带过期
    // 位置，area 在 updateTrackingAreas 被换新时配对的 exit 也可能被吞掉，高亮就残留在
    // 鼠标并不在的行上。enter 用实时光标位置校验；area 换新时自查一次，补发丢失的 exit。
    private var mouseIsInside: Bool {
        guard let win = window else { return false }
        let point = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        return bounds.contains(convert(point, from: nil))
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

// 峰谷卡状态胶囊：非高峰绿 / 高峰低饱和暖色，浅底深字（色值与 GLMRemainingColor 同源，共用其动态色解码）
// 主题绿 accent 统一在此定义，全面板所有绿色元素（图标/count badge/token 列/subtle 按钮/prominent 按钮）均引用此值
enum GLMPeakTint {
    static var accent: NSColor { GLMRemainingColor.dynamic(0x96CDA7, 0x3E8660) }   // 主题绿：折扣数字、非高峰胶囊、图标 tint、按钮底色
    static var warm: NSColor { GLMRemainingColor.dynamic(0xE5A37D, 0xB46539) }     // 低饱和暖色：高峰胶囊
    // prominent 按钮深色底（与 accent 同色系，更深）
    static var prominentFill: NSColor { NSColor(srgbRed: 0.04, green: 0.32, blue: 0.22, alpha: 1) }
}

// 只读胶囊，不接收鼠标事件；底色与文字色在 updateLayer 内按当前外观解析，明暗切换即时生效
final class GLMPeakBadge: NSView {
    private let textField: NSTextField
    private let dotView = NSView()
    let isPeak: Bool

    init(isPeak: Bool, text: String) {
        self.isPeak = isPeak
        textField = NSTextField(labelWithString: text)
        textField.font = .systemFont(ofSize: 10, weight: .semibold)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8.5
        layer?.masksToBounds = true
        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 2.5
        addSubview(dotView)
        textField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textField)
        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dotView.centerYAnchor.constraint(equalTo: textField.centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 5),
            dotView.heightAnchor.constraint(equalToConstant: 5),
            textField.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            textField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),
            textField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 4),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
        setAccessibilityLabel(isPeak ? "当前高峰，积分全价" : "当前非高峰，积分 5 折")
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let tint = isPeak ? GLMPeakTint.warm : GLMPeakTint.accent
            layer?.backgroundColor = tint.withAlphaComponent(dark ? 0.16 : 0.13).cgColor
            dotView.layer?.backgroundColor = tint.cgColor
            textField.textColor = tint
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class GLMQuotaBar: NSView {
    private static let barHeight: CGFloat = 8
    private let remaining: Double?
    private let pacePermille: Int?
    private let kind: GLMQuotaWindowKind
    private let windowSnapshot: GLMPanelSnapshot.QuotaCard.Window
    private let detailText: String?
    private var hovered = false { didSet { reportInteraction() } }
    private var focused = false { didSet { reportInteraction() } }
    private(set) var showsDetail = false
    var onInteraction: ((Bool) -> Void)?

    var dotCountForTesting: Int { kind.divisions - 1 }
    var visibleDotFramesForTesting: [CGRect] {
        let track = NSRect(x: 0, y: bounds.midY - Self.barHeight / 2,
                           width: bounds.width, height: Self.barHeight)
        let marker = pacePermille.flatMap {
            GLMQuotaBarGeometry.markerFrame(width: bounds.width, barY: bounds.minY,
                                            height: bounds.height, pacePermille: $0)
        }
        return GLMQuotaBarGeometry.dotFrames(in: track, divisions: kind.divisions).filter {
            !GLMQuotaBarGeometry.dot($0, collidesWith: marker)
        }
    }

    var comparisonGapFrameForTesting: CGRect? {
        GLMQuotaBarGeometry.comparisonGapFrame(width: bounds.width, remaining: remaining,
                                               pacePermille: pacePermille, showsDetail: showsDetail)
    }

    init(name: String, window: GLMPanelSnapshot.QuotaCard.Window) {
        self.windowSnapshot = window
        remaining = window.barFill.map { Double($0) / 200 }
        pacePermille = window.pacePermille
        kind = window.kind
        detailText = window.interactionDetail
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 14).isActive = true
        focusRingType = .default
        toolTip = window.barHint + (detailText == nil ? "" : "；悬停或 Tab 聚焦查看匀速折算详情")
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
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

    private func reportInteraction() {
        let next = detailText != nil && (hovered || focused)
        guard next != showsDetail else { return }
        showsDetail = next
        needsDisplay = true
        setAccessibilityValue(next ? detailText : windowSnapshot.resetText)
        onInteraction?(next)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Self.barHeight / 2
        let track = NSRect(x: 0, y: bounds.midY - radius, width: bounds.width, height: Self.barHeight)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        var fill = track
        fill.size.width = 0
        if let remaining, remaining > 0 {
            GLMRemainingColor.color(remaining).setFill()
            fill.size.width = track.width * CGFloat(min(1, remaining))
            NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
        }

        let marker = pacePermille.flatMap {
            GLMQuotaBarGeometry.markerFrame(width: bounds.width, barY: bounds.minY,
                                            height: bounds.height, pacePermille: $0)
        }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let trackDot = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.35)
        let fillDot = (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.55)
        for dot in GLMQuotaBarGeometry.dotFrames(in: track, divisions: kind.divisions)
        where !GLMQuotaBarGeometry.dot(dot, collidesWith: marker) {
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

        if let gap = GLMQuotaBarGeometry.comparisonGapFrame(
            width: bounds.width, remaining: remaining, pacePermille: pacePermille, showsDetail: showsDetail) {
            GLMPeakTint.accent.setFill()
            backingAlignedRect(gap, options: .alignAllEdgesNearest).fill()
        }

        // 窗口背景色描边把竖线与同色填充分开。两端将整根竖线收在轨道宽度内。
        guard let marker else { return }
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
        NSColor.labelColor.setFill()
        marker.insetBy(dx: 1, dy: 1).fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// 整行悬停与进度条 Tab 聚焦共用同一详情开关。
final class GLMQuotaInteractionStack: NSStackView {
    private let progress: GLMQuotaBar
    private var tracking: NSTrackingArea?
    init(progress: GLMQuotaBar) {
        self.progress = progress
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking); self.tracking = nil }
        guard progress.acceptsFirstResponder else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { progress.setRowHovered(true) }
    override func mouseExited(with event: NSEvent) { progress.setRowHovered(false) }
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
