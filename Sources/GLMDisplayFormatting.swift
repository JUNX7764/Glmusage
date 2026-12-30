import Cocoa

// MARK: - 菜单栏堆叠两行文字渲染与匀速进度差配色

/// 菜单栏百分比数值的六档配色：按「剩余比例 − 匀速参考」的百分点差分档。
/// 只在正常态生效；数据过期/失败/异常（Line.muted）仍是灰字，算不出参考时返回 nil 回退 GLMRemainingColor。
enum MenuBarPaceTier: Equatable {
    case cyan, green, normal, yellow, orange, red

    /// difference 为空视为正常档；exhausted（本轮额度已用完）无论差值都强制红。
    static func tier(difference: Int?, exhausted: Bool) -> MenuBarPaceTier {
        if exhausted { return .red }
        guard let difference else { return .normal }
        if difference > 15 { return .cyan }
        if difference > 5 { return .green }
        if difference >= 0 { return .normal }
        if difference >= -5 { return .yellow }
        if difference >= -15 { return .orange }
        return .red
    }

    /// 与 GLMRemainingColor.dynamic 同款：不钉死外观，由每条菜单栏各自解析动态色。
    func color() -> NSColor {
        NSColor(name: nil) { appearance in self.color(for: appearance) }
    }

    func color(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .cyan: return Self.rgb(dark ? 0x4FD2E8 : 0x0F7D95)
        case .green: return Self.rgb(dark ? 0x96CDA7 : 0x3E8660)
        case .normal: return .labelColor
        case .yellow: return Self.rgb(dark ? 0xF5D833 : 0x7D6C00)
        case .orange: return Self.rgb(dark ? 0xF59B45 : 0xB85A14)
        case .red: return Self.rgb(dark ? 0xFF6B6B : 0xBC1E2D)
        }
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    /// 菜单栏档位工厂。剩余比例是该窗口上次成功时刻的读数，匀速参考也对齐 lastOK（缺省 now），
    /// 等待下一次刷新期间不随时间前移。muted、无读数、无窗口或 pace 算不出参考时返回 nil。
    static func make(remainingRatio: Double?, entry: LimitEntry?, kind: GLMQuotaWindowKind,
                     lastOK: Date?, now: Date, muted: Bool) -> MenuBarPaceTier? {
        guard !muted, let remainingRatio, let entry else { return nil }
        let observedNow = lastOK ?? now
        guard let pacePermille = GLMPanelSnapshot.QuotaCard.Window.pace(
            for: entry, now: observedNow, fresh: true, kind: kind) else { return nil }
        let referenceInt = (pacePermille + 5) / 10
        let remainingInt = Int((remainingRatio * 100).rounded())
        return tier(difference: remainingInt - referenceInt, exhausted: remainingRatio <= 0)
    }
}

enum StackImage {
    struct Line: Equatable {
        let badge: String
        let label: String
        let value: String
        let remaining: Double?
        var muted = false
        var paceTier: MenuBarPaceTier? = nil
    }

    // 纯几何：badge（峰谷/过期 emoji）挂在文本列左侧向左突出，两行正文从同一 x 起左对齐（5H/7D 对齐）
    static func geometry(badge1Width: CGFloat, badge2Width: CGFloat,
                         text1Width: CGFloat, text2Width: CGFloat)
            -> (textX: CGFloat, badge1X: CGFloat?, badge2X: CGFloat?, width: CGFloat) {
        let margin: CGFloat = 1
        let gap: CGFloat = 2
        let hasBadge = badge1Width > 0 || badge2Width > 0
        let textX = margin + (hasBadge ? ceil(max(badge1Width, badge2Width)) + gap : 0)
        let badge1X = badge1Width > 0 ? textX - gap - ceil(badge1Width) : nil
        let badge2X = badge2Width > 0 ? textX - gap - ceil(badge2Width) : nil
        let width = textX + ceil(max(text1Width, text2Width)) + margin
        return (textX, badge1X, badge2X, width)
    }

    private static func attributed(_ line: Line, font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString(string: line.label + " ", attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor
        ])
        result.append(NSAttributedString(string: line.value, attributes: [
            .font: font,
            .foregroundColor: line.muted ? NSColor.secondaryLabelColor
                : (line.paceTier?.color() ?? GLMRemainingColor.color(line.remaining))
        ]))
        return result
    }

    static func make(line1: Line, line2: Line, appearance: NSAppearance? = nil, expiringCard: Bool = false) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        let s1 = attributed(line1, font: font)
        let s2 = attributed(line2, font: font)
        let badgeAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let b1 = line1.badge.isEmpty ? nil : NSAttributedString(string: line1.badge, attributes: badgeAttrs)
        let b2 = line2.badge.isEmpty ? nil : NSAttributedString(string: line2.badge, attributes: badgeAttrs)
        let g = geometry(badge1Width: b1?.size().width ?? 0, badge2Width: b2?.size().width ?? 0,
                         text1Width: s1.size().width, text2Width: s2.size().width)
        // 票券只在有已核实的临期卡时占宽，独占一列，不叠在高峰或过期警示上。
        let extra: CGFloat = expiringCard ? 16 : 0
        let draw = {
            if expiringCard {
                let symbol = NSImage(systemSymbolName: "ticket.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
                symbol?.draw(in: NSRect(x: 1, y: 5, width: 14, height: 11))
            }
            // badge1（峰谷 🔥/过期 ⚠️）挂在两行之间而非钉在 5H 行：emoji 墨迹高 12pt（文字仅 7pt），
            // 原先 y=10.5 会顶着画布上缘（墨迹 11..21）。y=5.5 墨迹带 ≈6..18，中心 12 与两行墨迹块
            // 中心（3.5..20.5 的中点）重合，底缘略高于 7D 行；⚠️ 单独出现时同样居中，语义由 toolTip/status.json 承载
            if let x = g.badge1X { b1?.draw(at: NSPoint(x: x + extra, y: 5.5)) }
            if let x = g.badge2X { b2?.draw(at: NSPoint(x: x + extra, y: 0.5)) }
            s1.draw(at: NSPoint(x: g.textX + extra, y: 10.5))
            s2.draw(at: NSPoint(x: g.textX + extra, y: 0.5))
        }
        let img = NSImage(size: NSSize(width: ceil(g.width) + extra, height: 21), flipped: false) { _ in
            // 正常时不钉死绘制外观，由系统按每条菜单栏各自解析动态颜色，兼容双屏不同底色。
            // 显式外观仅供离线像素测试使用，生产渲染始终跟随菜单栏自身外观。
            if let appearance = appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return true
        }
        img.isTemplate = false   // 保留百分比余量颜色
        img.cacheMode = .never   // 小图直接重绘，避免菜单栏外观变化后复用旧颜色位图
        return img
    }
}

// MARK: - 格式化

enum Fmt {
    static func pct(_ v: Double?) -> String {
        guard let v = v else { return "--" }
        let p = v * 100
        if p > 0 && p < 1 { return "<1%" }
        return String(format: "%.0f%%", p)
    }
    static func pctLong(_ v: Double?) -> String {
        guard let v = v else { return "暂无数据" }
        return String(format: "%.2f%%", v * 100)
    }
    // 展示用 formatter 静态缓存：菜单每轮重建要调十几次，新建 DateFormatter 开销大
    private static func zhFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = format
        return f
    }
    private static let timeFmt = zhFormatter("HH:mm")
    private static let dayTimeFmt = zhFormatter("MM-dd HH:mm")
    private static let weekDayTimeFmt = zhFormatter("MM-dd E HH:mm")
    private static let expiresTodayFmt = zhFormatter("'今天' HH:mm")
    private static let expiresTomorrowFmt = zhFormatter("'明天' HH:mm")
    private static let expiresFullFmt = zhFormatter("yyyy-MM-dd HH:mm")
    private static let monthDayFmt = zhFormatter("M月d日")   // 每日用量选中日期
    private static let dayTickFmt = zhFormatter("M/d")       // 每日用量横轴刻度

    static func time(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return timeFmt.string(from: d)
    }
    // 最后成功时间的占位口径：无记录用 "--"（time() 对 nil 返回空串，不适合过期提示行）
    static func lastOK(_ d: Date?) -> String {
        guard let d = d else { return "--" }
        return Calendar.current.isDateInToday(d) ? time(d) : dayTime(d)
    }
    // 自诊断 JSON 用；仅主线程调用，static 单次构造避免每次刷新重复分配
    static let iso8601 = ISO8601DateFormatter()
    static func dayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return dayTimeFmt.string(from: d)
    }
    // 额度窗口重置时间（5 小时/7 天统一格式）：带周几，如 "12-06 周六 13:46"
    static func weekDayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return weekDayTimeFmt.string(from: d)
    }
    // 每日用量选中日期，如 "11月5日"
    static func monthDay(_ d: Date) -> String { monthDayFmt.string(from: d) }
    // 每日用量横轴刻度，如 "10/7"
    static func dayTick(_ d: Date) -> String { dayTickFmt.string(from: d) }
    // 重置卡/套餐到期提示：今天内 → "今天 HH:mm"；明天 → "明天 HH:mm"；否则完整日期（本地时区）
    static func expires(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return expiresTodayFmt.string(from: d) }
        if cal.isDateInTomorrow(d) { return expiresTomorrowFmt.string(from: d) }
        return expiresFullFmt.string(from: d)
    }
    // 自诊断 / --once 输出用完整日期时间（本地时区）
    static let fullTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
    // 套餐到期输出用秒级完整时间（本地时区）
    static let fullSec: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    // token 数量缩写：999 / 12.3K / 1.23M / 1.23B
    static func tokens(_ v: Double) -> String {
        if v >= 1_000_000_000 { return String(format: "%.2fB", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "%.2fM", v / 1_000_000) }
        if v >= 10_000 { return String(format: "%.1fK", v / 1_000) }
        if v >= 1_000 { return String(format: "%.2fK", v / 1_000) }
        return String(format: "%.0f", v)
    }
    static func credits(_ v: Double) -> String {
        guard v.isFinite, v >= 0, let n = Int(exactly: v.rounded()) else { return "超出范围" }
        return n.formatted(.number.grouping(.automatic))
    }
    // 输入量缩写（缓存命中卡，计划 UI 规格 "输入328M"/"输入2.5M"/"输入864K"）：
    // 3 位有效数字自适应 K/M/B 并去尾零；与 tokens() 的固定位数缩写并存，各有用途
    static func compactTokens(_ v: Double) -> String {
        guard v.isFinite, v >= 0 else { return "超出范围" }
        func scaled(_ unit: Double, suffix: String) -> String {
            let s = v / unit
            let decimals = s >= 100 ? 0 : (s >= 10 ? 1 : 2)
            var text = String(format: "%.\(decimals)f", s)
            if text.contains(".") {
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
            }
            return text + suffix
        }
        if v >= 1_000_000_000 { return scaled(1_000_000_000, suffix: "B") }
        if v >= 1_000_000 { return scaled(1_000_000, suffix: "M") }
        if v >= 1_000 { return scaled(1_000, suffix: "K") }
        return String(format: "%.0f", v)
    }
    static func count(_ v: Double) -> String {
        guard let n = GLMNumber.integer(v), n >= 0 else { return "超出范围" }
        return String(n)
    }
}
