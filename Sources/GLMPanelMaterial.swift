import Cocoa

/// 同步构建面板视图时使用的材质快照。每个卡片和按钮保存自己的值，避免后续切换污染已装配视图。
enum GLMPanelUI {
    @TaskLocal static var material = GLMPanelMaterial.solid
}

struct GLMPanelMaterial: Equatable {
    let style: GLMPanelBackgroundStyle
    let dark: Bool
    let increasedContrast: Bool

    static let solid = GLMPanelMaterial(style: .solid, dark: false, increasedContrast: false)

    var usesGlass: Bool { style != .solid }
    var isLiquid: Bool { style == .liquidGlass }

    static func resolve(requested: GLMPanelBackgroundStyle, liquidSupported: Bool,
                        reduceTransparency: Bool, increasedContrast: Bool,
                        appearance: NSAppearance) -> GLMPanelMaterial {
        GLMPanelMaterial(
            style: requested.effective(liquidSupported: liquidSupported, reduceTransparency: reduceTransparency),
            dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
            increasedContrast: increasedContrast)
    }

    fileprivate static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: alpha)
    }

    private static func tone(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    private static let primary = tone(0x20251F, 0xF2F6F1)
    private static let secondary = tone(0x4E5850, 0xC5CEC6)
    private static let solidCanvas = tone(0xF4F5F3, 0x1D201E)
    private static let solidCard = tone(0xFFFFFF, 0x2A2E2B)

    var canvas: NSColor { Self.solidCanvas }
    var cardFill: NSColor { usesGlass ? .clear : Self.solidCard }

    var cardBorder: NSColor {
        if increasedContrast { return NSColor.labelColor.withAlphaComponent(0.38) }
        switch style {
        case .solid: return NSColor.labelColor.withAlphaComponent(0.085)
        case .classicMaterial: return NSColor.labelColor.withAlphaComponent(0.14)
        case .liquidGlass: return NSColor.labelColor.withAlphaComponent(0.18)
        }
    }

    /// 玻璃上的正文与辅助文字使用明确的中性对比色；余量绿、警告和错误色保持既有语义。
    func foreground(_ original: NSColor) -> NSColor {
        if increasedContrast, original == .secondaryLabelColor { return .labelColor }
        guard usesGlass else { return original }
        if original == .secondaryLabelColor { return Self.secondary }
        if original == .labelColor { return increasedContrast ? .labelColor : Self.primary }
        return original
    }
}

/// 页头与页脚的中性 veil：玻璃下仍保留可读性，卡片区域不铺整片渐变。
final class GLMPanelMaterialVeil: NSView {
    private(set) var material = GLMPanelMaterial.solid
    private let tint = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        wantsLayer = true
        setAccessibilityElement(false)
        tint.startPoint = CGPoint(x: 0.5, y: 1)
        tint.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(tint)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 返回实际材质判别值是否变化；调用方据此决定是否需要逐卡刷新。
    @discardableResult
    func apply(_ material: GLMPanelMaterial) -> Bool {
        guard self.material != material else { return false }
        self.material = material
        isHidden = !material.usesGlass
        updateColors()
        updateGeometry()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    private func updateColors() {
        guard material.usesGlass else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let middle: CGFloat
        let edge: CGFloat
        let neutral: UInt32
        if material.isLiquid {
            neutral = dark ? 0x121A17 : 0xDDE7E0
            middle = dark ? 0.42 : 0.34
            edge = dark ? 0.62 : 0.56
        } else {
            neutral = dark ? 0x151917 : 0xEDEFEC
            middle = dark ? 0.58 : 0.60
            edge = 0.82
        }
        let inner = GLMPanelMaterial.rgb(neutral, alpha: material.increasedContrast ? 0.94 : middle).cgColor
        let outer = GLMPanelMaterial.rgb(dark ? 0x171D1A : 0xF6F8F5,
            alpha: material.increasedContrast ? 0.97 : edge).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.colors = [outer, outer, inner, inner, outer, outer]
        CATransaction.commit()
    }

    private func updateGeometry() {
        guard material.usesGlass else { return }
        let height = max(320, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.frame = bounds
        tint.locations = [0, 37 / height, 113 / height, 1 - 108 / height, 1 - 25 / height, 1]
            .map { NSNumber(value: Double($0)) }
        CATransaction.commit()
    }
}

/// 玻璃卡片底层。液态玻璃只在 macOS 26+ 创建真实 NSGlassEffectView；其余绘制全部兼容 macOS 13。
final class GLMPanelMaterialFace: NSView {
    let material: GLMPanelMaterial
    private let body = CAGradientLayer()
    private let rim: (gradient: CAGradientLayer, outline: CAShapeLayer)?
    private var glass: AnyObject?
    private var glassContent: NSView?

    private let continuous: Bool

    init(material: GLMPanelMaterial, continuous: Bool = false) {
        self.material = material
        self.continuous = continuous
        rim = !continuous && material.isLiquid && !material.increasedContrast ? (CAGradientLayer(), CAShapeLayer()) : nil
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)

        if #available(macOS 26.0, *), material.isLiquid {
            let glass = NSGlassEffectView(frame: bounds)
            glass.cornerRadius = continuous ? 0 : GLMPanelCard.cornerRadius
            glass.style = .regular
            let content = NSView(frame: bounds)
            content.wantsLayer = true
            glass.contentView = content
            glass.autoresizingMask = [.width, .height]
            glass.setAccessibilityElement(false)
            self.glass = glass
            glassContent = content
            addSubview(glass)
        }
        body.cornerCurve = .continuous
        body.cornerRadius = continuous ? 0 : GLMPanelCard.cornerRadius
        body.startPoint = CGPoint(x: 0.28, y: 1)
        body.endPoint = CGPoint(x: 0.64, y: 0)
        let contentLayer = glassContent?.layer ?? layer
        contentLayer?.addSublayer(body)
        if let rim {
            rim.gradient.startPoint = CGPoint(x: 0.36, y: 1)
            rim.gradient.endPoint = CGPoint(x: 0.64, y: 0)
            rim.gradient.locations = [0, 0.32, 0.72, 1]
            rim.outline.fillColor = nil
            rim.outline.strokeColor = NSColor.white.cgColor
            rim.outline.lineWidth = 0.75
            rim.gradient.mask = rim.outline
            contentLayer?.addSublayer(rim.gradient)
        }
        layer?.shadowOffset = CGSize(width: 0, height: material.isLiquid ? -1.5 : -0.5)
        layer?.shadowRadius = material.isLiquid ? 3.5 : 1
        updateColors()
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colors: [NSColor]
        if material.increasedContrast {
            let fill = GLMPanelMaterial.rgb(dark ? 0x202521 : 0xFFFFFF)
            colors = [fill, fill]
        } else if material.isLiquid {
            colors = dark
                ? [GLMPanelMaterial.rgb(0x29332F, alpha: 0.58), GLMPanelMaterial.rgb(0x151C19, alpha: 0.68)]
                : [GLMPanelMaterial.rgb(0xFFFFFF, alpha: 0.50), GLMPanelMaterial.rgb(0xF1F8F3, alpha: 0.42)]
        } else {
            colors = dark
                ? [GLMPanelMaterial.rgb(0x353A36, alpha: 0.80), GLMPanelMaterial.rgb(0x2E332F, alpha: 0.82)]
                : [GLMPanelMaterial.rgb(0xFFFFFF, alpha: 0.82), GLMPanelMaterial.rgb(0xF5F7F4, alpha: 0.79)]
        }
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            glass.tintColor = GLMPanelMaterial.rgb(dark ? 0x151C19 : 0xF7FAF7,
                alpha: material.increasedContrast ? 1 : (dark ? 0.76 : 0.90))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.colors = colors.map(\.cgColor)
        if let rim {
            let shine: [CGFloat] = dark ? [0.30, 0.08, 0.025, 0.12] : [0.88, 0.48, 0.16, 0.58]
            rim.gradient.colors = shine.map { NSColor.white.withAlphaComponent($0).cgColor }
        }
        layer?.shadowOpacity = continuous ? 0 : material.isLiquid ? (dark ? 0.15 : 0.09) : (dark ? 0.10 : 0.045)
        layer?.shadowColor = (dark ? NSColor.black : GLMPanelMaterial.rgb(0x23362B)).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let contentBounds = glassContent?.bounds ?? bounds
        body.frame = contentBounds
        if let rim {
            let inset = rim.outline.lineWidth / 2
            rim.gradient.frame = contentBounds
            rim.outline.frame = contentBounds
            rim.outline.path = CGPath(roundedRect: contentBounds.insetBy(dx: inset, dy: inset),
                cornerWidth: GLMPanelCard.cornerRadius - inset,
                cornerHeight: GLMPanelCard.cornerRadius - inset, transform: nil)
        }
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: GLMPanelCard.cornerRadius,
                                   cornerHeight: GLMPanelCard.cornerRadius, transform: nil)
        CATransaction.commit()
    }

    var bodyColorsForTesting: [CGColor] { body.colors as? [CGColor] ?? [] }
    var bodyIsInsideGlassContentForTesting: Bool {
        glassContent?.layer?.sublayers?.contains(where: { $0 === body }) == true
    }
    var hasGlassTintForTesting: Bool {
        if #available(macOS 26.0, *) { return (glass as? NSGlassEffectView)?.tintColor != nil }
        return false
    }
    var hasRimForTesting: Bool { rim != nil }
    var hasGlassEffectForTesting: Bool {
        if #available(macOS 26.0, *) { return subviews.contains { $0 is NSGlassEffectView } }
        return false
    }
}


extension AppDelegate {
    /// 唯一的面板材质解析入口：系统回退、增强对比度和实际面板外观都进入同一快照。
    func currentPanelMaterial() -> GLMPanelMaterial {
        let capabilities = preview ? previewMaterialCapabilities : nil
        return GLMPanelMaterial.resolve(requested: backgroundStyle,
            liquidSupported: capabilities?.liquidSupported ?? Self.supportsLiquidGlass,
            reduceTransparency: capabilities?.reduceTransparency
                ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increasedContrast: capabilities?.increasedContrast
                ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            appearance: panelController.view.effectiveAppearance)
    }
}
