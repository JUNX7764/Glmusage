import CoreGraphics
import Foundation

/// 官方额度窗口类型。generic30Day 只定义通用几何/标准时长，当前面板没有此类官方额度窗口。
enum GLMQuotaWindowKind: Equatable {
    case fiveHour
    case sevenDay
    case generic30Day

    var divisions: Int {
        switch self {
        case .fiveHour: return 5
        case .sevenDay: return 7
        case .generic30Day: return 4
        }
    }

    var duration: TimeInterval {
        switch self {
        case .fiveHour: return 18_000
        case .sevenDay: return 604_800
        case .generic30Day: return 2_592_000
        }
    }
}

/// 流光探索版的尺寸（pt）。参考线在画布中垂直居中，距底部差值线 1pt。
enum ExplorerQuotaBarMetrics {
    static let canvasHeight: CGFloat = 22
    static let primaryHeight: CGFloat = 7
    static let secondaryHeight: CGFloat = 6
    static let dotDiameter: CGFloat = 3.2
    static let markerWidth: CGFloat = 4
    static let markerHeight: CGFloat = 16
    static let markerBorder: CGFloat = 1
    static let gapHeight: CGFloat = 2
    static let horizontalInset: CGFloat = 21
}

/// 额度条纯几何：内部圆点、跨填充边缘的覆盖宽度、匀速参考线碰撞与差距下划线。
enum GLMQuotaBarGeometry {
    static let dotDiameter: CGFloat = 3.2

    static func internalDotFractions(divisions: Int) -> [Double] {
        guard divisions > 1 else { return [] }
        return (1..<divisions).map { Double($0) / Double(divisions) }
    }

    static func dotFrames(in track: CGRect, divisions: Int, flow: Bool = false) -> [CGRect] {
        guard track.width > 0, track.height > 0 else { return [] }
        let diameter = flow ? ExplorerQuotaBarMetrics.dotDiameter : dotDiameter
        return internalDotFractions(divisions: divisions).map { fraction in
            CGRect(x: track.minX + track.width * CGFloat(fraction) - diameter / 2,
                   y: track.midY - diameter / 2,
                   width: diameter, height: diameter)
        }
    }

    static func markerFrame(width: CGFloat, barY: CGFloat, height: CGFloat,
                            pacePermille: Int, flow: Bool = false) -> CGRect? {
        guard width > 0, height > 0, (0...1_000).contains(pacePermille) else { return nil }
        let markerWidth = min(flow ? ExplorerQuotaBarMetrics.markerWidth : 4, width)
        let markerHeight = flow ? min(ExplorerQuotaBarMetrics.markerHeight, height) : height
        let reference = width * CGFloat(pacePermille) / 1_000
        let x = min(max(0, (reference - markerWidth / 2).rounded()), width - markerWidth)
        return CGRect(x: x, y: barY + (height - markerHeight) / 2, width: markerWidth, height: markerHeight)
    }

    static func comparisonGapFrame(width: CGFloat, remaining: Double?, pacePermille: Int?,
                                   showsDetail: Bool, flow: Bool = false) -> CGRect? {
        guard showsDetail, width > 0, let remaining, remaining.isFinite, (0...1).contains(remaining),
              let pacePermille, (0...1_000).contains(pacePermille) else { return nil }
        let actual = width * CGFloat(remaining)
        let reference = width * CGFloat(pacePermille) / 1_000
        let gapWidth = abs(actual - reference)
        guard gapWidth > 0 else { return nil }
        return CGRect(x: min(actual, reference), y: 0, width: gapWidth,
                      height: flow ? ExplorerQuotaBarMetrics.gapHeight : 2)
    }

    /// 圆点被剩余额度填充覆盖的宽度；边缘两侧的圆点颜色分别裁切。
    static func filledWidth(dot: CGRect, fillEnd: CGFloat) -> CGFloat {
        max(0, min(dot.width, fillEnd - dot.minX))
    }

    /// 匀速竖线（含 1pt padding）遮住圆点时，不再绘制该圆点。
    static func dot(_ dot: CGRect, collidesWith marker: CGRect?, padding: CGFloat = 1) -> Bool {
        guard let marker else { return false }
        let padded = CGRect(x: dot.minX - padding, y: dot.minY,
                            width: dot.width + padding * 2, height: dot.height)
        return marker.intersects(padded)
    }
}
