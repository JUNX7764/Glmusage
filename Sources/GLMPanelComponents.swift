import Cocoa

// MARK: - App

final class GLMPanelStack: NSStackView { override var isFlipped: Bool { true } }

// 面板根容器：底栏退出按钮移除后 ⌘Q 失去常驻 responder（NSMenuItem keyEquivalent 仅在
// 菜单跟踪期间有效），在此兜底拦截面板窗口内的 ⌘Q 转交 onQuit；其余按键原样交还
// super（子视图遍历继续，刷新按钮的 ⌘R 不受影响）。
final class GLMPanelRootView: NSView {
    var quitHandler: (() -> Void)?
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
            layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(opacity).cgColor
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

    let content = GLMPanelStack()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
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
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class GLMPanelAction: NSButton {
    var prominent = false { didSet { needsDisplay = true } }
    var subtleBackground = false { didSet { needsDisplay = true } }
    // pillNeutral：版本胶囊专用新视觉态（常驻 6% / hover 12%），只影响该按钮，
    // 不改动其他按钮的普通 hover 分支（0/8%）
    var pillNeutral = false { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if prominent {
                color = GLMPeakTint.prominentFill.withAlphaComponent(hovered ? 0.8 : 1)
            } else if subtleBackground {
                color = GLMPeakTint.accent.withAlphaComponent(hovered ? 0.28 : 0.18)
            } else if pillNeutral {
                color = NSColor.labelColor.withAlphaComponent(hovered ? 0.12 : 0.06)
            } else {
                color = NSColor.labelColor.withAlphaComponent(hovered ? 0.08 : 0)
            }
            layer?.backgroundColor = color.cgColor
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
    private let pace: CGFloat?

    init(window: GLMPanelSnapshot.QuotaCard.Window) {
        remaining = window.barFill.map { Double($0) / 200 }
        pace = window.pacePermille.map { CGFloat($0) / 1000 }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 14).isActive = true
        let hint = window.barHint
        toolTip = hint
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(hint)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Self.barHeight / 2
        let track = NSRect(x: 0, y: bounds.midY - radius, width: bounds.width, height: Self.barHeight)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        if let remaining, remaining > 0 {
            GLMRemainingColor.color(remaining).setFill()
            var fill = track
            fill.size.width *= CGFloat(min(1, remaining))
            NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
        }
        // 窗口背景色描边把竖线与同色填充分开。两端将整根竖线收在轨道宽度内。
        guard let pace, bounds.width >= 4 else { return }
        let x = min(max(0, (bounds.width * pace - 2).rounded()), bounds.width - 4)
        let marker = NSRect(x: x, y: bounds.minY, width: 4, height: bounds.height)
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
        NSColor.labelColor.setFill()
        marker.insetBy(dx: 1, dy: 1).fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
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
