import AppKit

/// 按用户提供的 GLMUsage-Quota 参考图绘制玻璃质感的智谱标志。
/// 轮廓、距离场、高光都只算一次。面板关闭时无定时器；仅对当前 5 小时余量着色。
final class GLMFlowMark: NSView, GLMFlowMotionStopping {
    private let level: Int?
    private let power: CGFloat
    private let highContrast: Bool
    private static let renderer = MarkRenderer()

    init(window: GLMPanelSnapshot.QuotaCard.Window, highContrast: Bool) {
        level = window.flowPower > 0 ? window.barFill : nil
        power = window.flowPower
        self.highContrast = highContrast
        super.init(frame: .zero)
        wantsLayer = true
        alphaValue = level == nil ? 0.44 : 1
        setAccessibilityElement(false)  // 相邻的额度控件已提供精确读数。
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // 复用图表的一次性时钟，只重绘这块小画布，用量着色和距离场仍然只计算一次。
    let reveal = GLMPlotReveal()
    var isIlluminated: Bool { reveal.progress < 1 }
    func illuminate(continuing epoch: TimeInterval? = nil) {
        guard !highContrast, let level, level > 0 else { return }
        reveal.start(in: self, continuing: epoch)
    }
    func stopMotion() { reveal.finish() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopMotion() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let side = min(bounds.height, bounds.width)
        guard side > 0 else { return }
        let box = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        if let level, level > 0, !highContrast {
            let fraction = CGFloat(level) / 200
            let warmth = max(0, min(1, (0.72 - fraction) / 0.5))
            let glow = GLMFlowPalette.color(0x45FFC1).blended(withFraction: warmth,
                                                            of: GLMFlowPalette.color(0xFF9742)) ?? .clear
            func halo(y: CGFloat, width: CGFloat, height: CGFloat, alpha: CGFloat) {
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: box.midX, yBy: y)
                transform.scaleX(by: width / 2, yBy: height / 2)
                transform.concat()
                NSGradient(starting: glow.withAlphaComponent(alpha), ending: glow.withAlphaComponent(0))?
                    .draw(fromCenter: .zero, radius: 0, toCenter: .zero, radius: 1, options: [])
                NSGraphicsContext.restoreGraphicsState()
            }
            halo(y: box.midY, width: side, height: side, alpha: (0.32 + 0.34 * warmth) * power)
            halo(y: box.minY + side * 0.028, width: side * 0.87, height: side * 0.12, alpha: 0.68 * power)
            halo(y: box.minY + side * 0.028, width: side * 0.61, height: 2.1, alpha: 0.95 * power)
            halo(y: box.minY + side * 0.029, width: side * 0.21, height: 1.2, alpha: power)
            halo(y: box.midY + side * 0.12, width: side * 1.23, height: side * 0.78, alpha: 0.12 * power)
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform()
            t.translateX(by: box.midX, yBy: box.midY)
            t.rotate(byDegrees: 27)
            t.concat()
            for offset in [CGFloat(0), 0.04] {
                let orbit = NSBezierPath(ovalIn: NSRect(x: -0.72 * side, y: -(0.21 + offset) * side,
                                                         width: side * 1.44, height: (0.42 + offset * 2) * side))
                NSColor.white.withAlphaComponent(power * (offset == 0 ? 0.065 : 0.032)).setStroke()
                orbit.lineWidth = 0.6
                orbit.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let image = Self.renderer.image(level: level) else { return }
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 4
        shadow.set()
        if reveal.progress < 0.65, let context = NSGraphicsContext.current?.cgContext {
            // 合成后只投一次阴影，避免核心图的阴影被珠点原位的剪切孔切成方块。
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            MarkRenderer.gather(image, in: box, progress: reveal.progress)
            context.endTransparencyLayer()
        } else {
            image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        }
        NSGraphicsContext.restoreGraphicsState()
        if isIlluminated, !GLMFlowMotion.solid, reveal.progress > 0.20,
           let glass = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            MarkRenderer.refract(glass, in: box, progress: reveal.progress, power: power)
        }
    }
}

private final class MarkRenderer {
    private typealias RGB = SIMD3<Float>
    private struct Sample {
        let index: Int
        let alpha: Float
        let base: RGB
        let cool: RGB
        let warm: RGB
        let shift: Float
    }
    private static let size = 324
    private static let scale = CGFloat(size) / 432
    private let samples: [Sample]
    private var cached: (level: Int?, image: NSImage)?

    /// 以 432 单位为设计网格，统一计算相连水珠的外缘，避免连接处出现叠加边框。
    private static let beads: [(CGFloat, CGFloat, CGFloat)] = [
        (216,216,37.4),
        (260,138,26.3),(172,138,26.3),(127,216,26.3),(304,216,26.3),(172,294,26.3),(260,294,26.3),
        (105,151,16.2),(327,151,16.2),(327,281,16.2),(105,281,16.2),(216,347,16.2),(216,85,16.2),
        (135,74,9.9),(297,74,9.9),(55,216,9.9),(377,216,9.9),(135,357,9.9),(297,357,9.9),
        (216,34,3.9),(61,125,3.9),(371,125,3.9),(61,307,3.9),(371,307,3.9),(216,398,3.9)
    ]

    private static func silhouette() -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: size * size)
        mask.withUnsafeMutableBytes { bytes in
            guard let c = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                    bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            // 设计坐标和着色数组都由上往下；位图绘图坐标由下往上。横向连接应在下半部。
            c.translateBy(x: 0, y: CGFloat(size))
            c.scaleBy(x: scale, y: -scale)
            c.setFillColor(gray: 1, alpha: 1)
            for (x, y, r) in beads {
                c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }
            for sign in [CGFloat(-1), 1] {
                func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: 216 + sign * y) }
                c.move(to: point(156, 58))
                c.addCurve(to: point(183, 19), control1: point(181, 51), control2: point(196, 41))
                c.addLine(to: point(218, 36))
                c.addCurve(to: point(198, 77), control1: point(198, 35), control2: point(193, 55))
                c.closePath()
                c.fillPath()
            }
            c.move(to: CGPoint(x: 190, y: 276))
            c.addCurve(to: CGPoint(x: 242, y: 276), control1: CGPoint(x: 209, y: 298), control2: CGPoint(x: 223, y: 298))
            c.addLine(to: CGPoint(x: 242, y: 312))
            c.addCurve(to: CGPoint(x: 190, y: 312), control1: CGPoint(x: 226, y: 291), control2: CGPoint(x: 206, y: 291))
            c.closePath()
            c.fillPath()
        }
        return mask
    }

    private static func clamp(_ x: Float) -> Float { min(1, max(0, x)) }
    private static func smooth(_ x: Float) -> Float {
        let t = clamp(x)
        return t * t * (3 - 2 * t)
    }

    init() {
        let n = Self.size
        let mask = Self.silhouette()
        var distance = mask.map { $0 == 255 ? Float(128) : Float($0) / 255 }
        for step in [1, -1] {
            for i in stride(from: step > 0 ? n + 1 : n * (n - 1) - 2, through: step > 0 ? n * (n - 1) - 2 : n + 1, by: step)
                where mask[i] > 0 {
                let prev = i - step * n
                distance[i] = min(distance[i], 1 + min(distance[prev], distance[i - step]),
                                  1.4142 + min(distance[prev - 1], distance[prev + 1]))
            }
        }
        func gauss(_ x: Float, _ w: Float) -> Float { exp(-(x * x) / (w * w)) }
        var field: [Sample] = []
        let scale = Float(Self.scale)
        let nodes = Self.beads.map { (Float($0.0), Float($0.1), Float($0.2)) }
        for i in mask.indices where mask[i] > 0 {
            let px = (Float(i % n) + 0.5) / scale, py = (Float(i / n) + 0.5) / scale
            var closest: Float = .infinity
            var center = nodes[0]
            for node in nodes {
                let dx = px - node.0, dy = py - node.1
                let d = (dx * dx + dy * dy) / (node.2 * node.2)
                if d < closest { closest = d; center = node }
            }
            let (cx, cy, r) = center
            let x = (px - cx) / r, y = (py - cy) / r
            let swell = Self.clamp((distance[i] / scale - 0.28) / r)
            let roundness = 1 - Self.smooth((sqrt(closest) - 0.9) / 0.19)
            let rim = gauss(swell - 0.061, 0.051) * 60 + gauss(swell - 0.025, 0.029) * 37
            let u = (x + 0.35) * 0.862 + (y + 0.48) * 0.507
            let v = (y + 0.48) * 0.862 - (x + 0.35) * 0.507
            let light = gauss(u, 0.34) * gauss(v, 0.135) * 146
            let crescent = gauss((x + 0.1) * 0.33 + (y + 0.6) * 0.944, 0.22) * gauss(x + 0.15, 0.61) * 45
            let edge = gauss(swell - 0.18, 0.13) * Self.clamp(0.62 + 0.69 * y - 0.35 * x)
            let lower = gauss(y - 0.54 - 0.17 * x, 0.18) * gauss(x - 0.22, 0.56)
            let tiny = Self.clamp((18 - r) / 16)
            // 沿液滴背光侧留出窄暗边，使玻璃边缘与内部的二次反光分开。
            let depthEdge = gauss(swell - 0.12, 0.042) * Self.clamp(0.6 + 0.34 * x + 0.7 * y)
            let spec = rim * 1.18 + edge * 71 - depthEdge * 43 + tiny * 13 + roundness * (light + crescent + lower * 31)
            let depth = Self.clamp(sqrt(Self.clamp(1 - closest)) + 0.2 * (1 - roundness))
            let ice = Self.clamp(0.35 - 0.34 * x - 0.45 * y + 0.24 * depth)
            let focus = gauss(y - 0.58 + x * 0.14, 0.23) * gauss(x - 0.12, 0.72)
            let base = RGB(4, 41, 41) + RGB(0.83, 1.15, 1.10) * spec + RGB(8, 15, 16) * depth
            var cool = RGB(14, 162, 119) + RGB(1, 0.72, 0.8) * spec + RGB(111, 86, 95) * ice
            cool += RGB(102, 62, 81) * focus + RGB(32, 19, 24) * depth + RGB(31, 0, 0) * tiny
            let warm = RGB(196, 107, 31) + RGB(74, 103, 123) * ice + RGB(0.69, 0.81, 0.98) * spec + RGB(54, 90, 118) * focus
            let shift = (cy - 216) / 421 + 0.24 * (cx - 216) / 371 + 0.085 * x + 0.13 * y
            field.append(.init(index: i * 4, alpha: Float(mask[i]) / 255, base: base, cool: cool, warm: warm, shift: shift))
        }
        samples = field
    }

    func image(level: Int?) -> NSImage? {
        if let cached, cached.level == level { return cached.image }
        let n = Self.size
        let p = Float(level ?? 0) / 200
        let strength = 0.095 + 0.905 * Self.smooth(p / 0.075)
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        for point in samples {
            let tint: RGB
            if level == nil {
                tint = RGB(repeating: 55 + point.base.y * 0.58)
            } else {
                let blend = Self.smooth((p - 0.17 - 0.44 * point.shift) / 0.68)
                let low = 1 - Self.smooth((p + 0.065 - 0.18 * point.shift) / 0.38)
                let warm = point.warm - RGB(0, 82, 19) * low
                tint = point.base + (warm * (1 - blend) + point.cool * blend - point.base) * strength
            }
            let i = point.index
            for channel in 0..<3 {
                pixels[i + channel] = UInt8(max(0, min(255, tint[channel])) * point.alpha)
            }
            pixels[i + 3] = UInt8(255 * point.alpha)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                               space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: n, height: n))
        cached = (level, image)
        return image
    }
}

private extension MarkRenderer {
    /// 中心的七珠和连接处保持完整。其余三圈直接取原图透明边缘内的独立珠点，
    /// 沿切向偏移后向心聚合；分圈、分方位错峰，末段越过平衡点再落回原处。
    static func gather(_ image: NSImage, in box: CGRect, progress: CGFloat) {
        let unit = box.width / 432
        let core = NSBezierPath(rect: box.insetBy(dx: -6, dy: -6))
        core.windingRule = .evenOdd
        for (i, bead) in beads.dropFirst(7).enumerated() {
            let (x, y, r) = bead
            let crop = CGRect(x: x - r - 3, y: 432 - y - r - 3, width: r * 2 + 6, height: r * 2 + 6)
            let dest = crop.applying(CGAffineTransform(scaleX: unit, y: unit))
                .offsetBy(dx: box.minX, dy: box.minY)
            core.appendRect(dest)
            let ring = CGFloat(i / 6)
            let phase = ring * 0.069 + (x + y - 180) / 3800
            let t = min(1, max(0, (progress - phase) / 0.39))
            let wave = (1 - t) * (1 - t) * cos(t * .pi * 1.36)
            let radial = (0.24 - 0.095 * ring) * wave
            let swirl = (0.14 + 0.02 * ring) * wave
            let offset = dest.offsetBy(dx: ((x - 216) * radial + (y - 216) * swirl) * unit,
                                       dy: ((216 - y) * radial + (x - 216) * swirl) * unit)
            image.draw(in: offset, from: crop.applying(CGAffineTransform(scaleX: scale, y: scale)),
                       operation: .sourceOver, fraction: min(1, 0.14 + 2 * t))
        }
        NSGraphicsContext.saveGraphicsState()
        core.addClip()
        image.draw(in: box)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 冲击波从中心扩到外环，反光沿玻璃连接处走到右下珠点，亮点和尾迹依次消失。
    static func refract(_ glass: CGImage, in box: CGRect, progress: CGFloat, power: CGFloat) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let grid = CGAffineTransform(translationX: box.minX, y: box.maxY).scaledBy(x: box.width / 432, y: -box.height / 432)
        let wave = (progress - 0.29) / 0.58
        if (0...1).contains(wave) {
            context.saveGState()
            context.concatenate(grid)
            let radius = 18 + 178 * wave
            let ring = CGRect(x: 216 - radius, y: 216 - radius, width: 2 * radius, height: 2 * radius)
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.48 * power * sin(.pi * wave)).cgColor)
            context.setLineWidth(3.6 - 2 * wave)
            context.strokeEllipse(in: ring)
            context.setLineWidth(1.2)
            context.strokeEllipse(in: ring.insetBy(dx: 13, dy: 13))
            context.restoreGState()
        }

        context.clip(to: box, mask: glass)
        context.concatenate(grid)
        let t = (progress - 0.20) / 0.80
        func path(_ u: CGFloat) -> CGPoint {
            let part = min(2, Int(3 * u))
            let v = 3 * u - CGFloat(part)
            switch part {
            case 0: return CGPoint(x: 167 + 46 * v * v, y: 127 + 83 * v)
            case 1: return CGPoint(x: 213 - 41 * v * v, y: 210 + 82 * v)
            default: return CGPoint(x: 172 + 91 * v, y: 292 + 18 * v * (1 - v))
            }
        }
        let intensity = min(1, min(t, 1 - t) * 5) * power
        for step in (0...12).reversed() {
            let fraction = CGFloat(step) / 12
            let u = t - fraction * 0.14
            guard u >= 0 else { continue }
            let point = path(u)
            let energy = intensity * (1 - fraction)
            let radius = 2 + 7 * energy
            let dot = CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius)
            context.setFillColor(NSColor.white.withAlphaComponent(energy * 0.54).cgColor)
            context.fillEllipse(in: dot)
        }
    }
}
