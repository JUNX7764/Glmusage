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
    static let header = color(0x082121)
    static let base = color(0x0C322D)
    static let divider = NSColor.white.withAlphaComponent(0.16)

    static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

final class GLMFlowHeaderBackdrop: NSView {
    override func draw(_ dirtyRect: NSRect) {
        GLMFlowPalette.header.setFill()
        bounds.fill()
    }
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

    init(_ id: GLMPanelCardID, snapshot s: GLMPanelSnapshot) {
        increasedContrast = s.material.increasedContrast
        strength = s.quota.fiveHour.flowPower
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
            let strength = surface.strength * (surface.increasedContrast ? 0.12 : 0.32)
            let center = NSPoint(x: bounds.width * 0.76, y: 73)
            let tint = Palette.color(0x2B9D77)
            NSGradient(colors: [tint.withAlphaComponent(strength), tint.withAlphaComponent(0)])?
                .draw(fromCenter: center, radius: 0, toCenter: center,
                      radius: max(1, min(bounds.width * 0.47, bounds.height - center.y)), options: [])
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
