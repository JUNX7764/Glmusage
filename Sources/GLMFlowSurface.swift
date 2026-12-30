import AppKit

/// 上方的墨色固定不随系统反色，下方主体使用当前面板材质和系统外观。
enum GLMFlowPalette {
    static let inset = ExplorerQuotaBarMetrics.horizontalInset
    static let ink = GLMRemainingColor.dynamic(0x9FE5CB, 0x104E40)
    static let accent = GLMRemainingColor.dynamic(0x92E1BD, 0x177956)
    static let mint = color(0xA1F1CD)
    static let amber = color(0xFFD39F)
    static let warning = color(0xFFB496)
    static let secondary = color(0xC1DED7)
    static let header = color(0x0C2023)
    static let base = color(0x0F2E2B)
    static let divider = NSColor.white.withAlphaComponent(0.16)

    static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

final class GLMFlowHeaderBackdrop: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(starting: GLMFlowPalette.header, ending: GLMFlowPalette.color(0x101D22))?
            .draw(in: bounds, angle: 90)
        NSColor.white.withAlphaComponent(0.16).setStroke()
        let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.35, dy: 0.35), xRadius: 16, yRadius: 16)
        NSBezierPath(rect: NSRect(x: 0, y: bounds.midY, width: bounds.width, height: bounds.height / 2)).addClip()
        rim.lineWidth = 0.7
        rim.stroke()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 只补齐下拉时露出的页眉底色，不占文档高度，也不参与鼠标和辅助功能命中。
final class GLMFlowPullBackground: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = GLMFlowPalette.header.cgColor
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct GLMFlowSurface {
    enum Kind { case quota, attachedPeak, section }
    let kind: Kind
    let top: CGFloat
    let bottom: CGFloat
    let rule: Bool
    let increasedContrast: Bool
    let strength: CGFloat
    let glow: NSColor

    init(_ id: GLMPanelCardID, snapshot s: GLMPanelSnapshot) {
        increasedContrast = s.material.increasedContrast
        strength = s.quota.fiveHour.flowPower
        let warmth = max(0, min(1, (144 - CGFloat(s.quota.fiveHour.barFill ?? 0)) / 100))
        glow = GLMFlowPalette.color(0x31BB93).blended(withFraction: warmth, of: GLMFlowPalette.color(0xDA8146)) ?? .clear
        switch id {
        case .quota where s.hasFlowQuotaHeader:
            kind = .quota; top = 7; bottom = 12; rule = false
        case .peak:
            kind = s.peakFollowsQuota ? .attachedPeak : .section
            top = 5; bottom = s.flowPeakExpanded ? 13 : 5
            rule = kind == .attachedPeak || s.drawsSectionRule(before: id)
        default:
            kind = .section
            let dailyChart = id == .daily && s.showsExpandedDaily
            top = dailyChart ? 13 : 8
            bottom = dailyChart ? 12 : 8
            rule = s.drawsSectionRule(before: id)
        }
    }
}

extension GLMPanelSnapshot.QuotaCard.Window {
    var flowDeltaTint: NSColor {
        if persistentPaceWarning != nil { return GLMFlowPalette.warning }
        return (comparison?.difference ?? 0) < 0 ? GLMFlowPalette.amber : GLMFlowPalette.mint
    }

    /// 未知、过期和已到重置时刻都不应被画成已用尽。
    var flowPower: CGFloat {
        guard let fill = barFill, !muted, bandPercent >= 0 else { return 0 }
        return 0.2 + 0.8 * sqrt(CGFloat(fill) / 200)
    }
}

/// 每个分区仍保有自己的稳定身份，以便共享焦点、增量更新和滚动恢复。
final class GLMFlowSurfaceView: NSView {
    let surface: GLMFlowSurface

    init(_ surface: GLMFlowSurface) {
        self.surface = surface
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        typealias Palette = GLMFlowPalette
        guard !bounds.isEmpty else { return }
        NSBezierPath(rect: bounds).addClip()
        switch surface.kind {
        case .quota:
            NSGradient(starting: Palette.header, ending: Palette.base)?
                .draw(from: .zero, to: NSPoint(x: 0, y: bounds.height), options: .drawsAfterEndingLocation)
            let strength = surface.strength * (surface.increasedContrast ? 0 : 0.41)
            let center = NSPoint(x: bounds.width * 0.76, y: 73)
            let tint = surface.glow
            NSGradient(colors: [tint.withAlphaComponent(strength), tint.withAlphaComponent(0)])?
                .draw(fromCenter: center, radius: 0, toCenter: center,
                      radius: max(1, min(bounds.width * 0.55, bounds.height - center.y)), options: [])
            // 让大面积光晕无缝过渡到固定页眉。
            NSGradient(starting: Palette.header, ending: Palette.header.withAlphaComponent(0))?
                .draw(from: .zero, to: NSPoint(x: 0, y: 45), options: [])
        case .attachedPeak:
            Palette.base.setFill()
            bounds.fill()
        case .section: break
        }
        if surface.rule {
            let color = surface.kind == .attachedPeak ? Palette.divider : NSColor.labelColor.withAlphaComponent(0.13)
            (surface.increasedContrast ? color.withAlphaComponent(0.40) : color).setFill()
            NSRect(x: Palette.inset, y: 0, width: max(0, bounds.width - 2 * Palette.inset), height: 1).fill()
        }
    }
}

extension GLMPanelSnapshot {
    func sectionCard(_ id: GLMPanelCardID) -> GLMPanelCard {
        GLMPanelCard(flow: isFlow ? GLMFlowSurface(id, snapshot: self) : nil)
    }
}
