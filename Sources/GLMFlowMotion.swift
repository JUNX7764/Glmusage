import AppKit

protocol GLMFlowMotionStopping: AnyObject { func stopMotion() }

/// 动画只改变展示层。每次提交先落定约束、读数、命中范围和辅助功能，不靠完成回调写状态。
enum GLMFlowMotion {
    static let quick: TimeInterval = 0.125
    static let content: TimeInterval = 0.185
    static let geometry: TimeInterval = 0.245
    static let glint: TimeInterval = 0.485
    static let prefix = "glm.flow."
    @TaskLocal static var suppressMotion = false
    static var reduced: Bool { suppressMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func allowed(_ view: NSView) -> Bool {
        view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor && !reduced
    }

    static func animate(_ layer: CALayer?, _ path: String, from: Any, to: Any,
                        duration: TimeInterval, additive: Bool = false) {
        guard let layer, !reduced else { return }
        let move = CABasicAnimation(keyPath: path)
        move.fromValue = from
        move.toValue = to
        move.duration = duration
        move.isAdditive = additive
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.78, 0.26, 1)
        layer.add(move, forKey: prefix + path)
    }

    static func offset(_ view: NSView, x: CGFloat = 0, y: CGFloat = 0, duration: TimeInterval = geometry) {
        guard allowed(view), abs(x) + abs(y) > 0.5 else { return }
        let dy = view.superview?.isFlipped == true ? y : -y
        animate(view.layer, "position", from: CGPoint(x: x, y: dy), to: CGPoint.zero,
                duration: duration, additive: true)
    }

    static func enter(_ view: NSView?, x: CGFloat = 0, y: CGFloat = 0,
                      opacity: CGFloat = 0.45, duration: TimeInterval = content) {
        guard let view, allowed(view) else { return }
        offset(view, x: x, y: y, duration: duration)
        animate(view.layer, "opacity", from: opacity, to: view.layer?.opacity ?? 1, duration: duration)
    }

    static func cancel(in view: NSView) {
        (view as? GLMFlowMotionStopping)?.stopMotion()
        func cancelLayer(_ layer: CALayer) {
            for key in layer.animationKeys() ?? [] where key.hasPrefix(prefix) {
                layer.removeAnimation(forKey: key)
            }
            for child in layer.sublayers ?? [] where !(child.delegate is NSView) { cancelLayer(child) }
        }
        if let layer = view.layer { cancelLayer(layer) }
        for child in view.subviews { cancel(in: child) }
    }
}

/// 只在匀速条过渡期间请求局部重绘。中断后可直接从上一帧的实际位置继续。
struct GLMFlowTween {
    let from: Double
    let to: Double
    let start: TimeInterval
    let duration: TimeInterval

    func value(at time: TimeInterval) -> Double {
        let t = min(1, max(0, (time - start) / duration))
        if t >= 1 { return to }
        return from + (to - from) * (1 - pow(1 - t, 3))
    }
}

/// 仅在图表选择切换时移动一条引导线。柱子和读数始终对应实际选择，包括缺失值。
final class GLMFlowGuide {
    private let line = CALayer()
    func move(in view: NSView, to frame: CGRect?, color: NSColor, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let frame, !frame.isEmpty, let parent = view.layer else {
            line.removeFromSuperlayer()
            return
        }
        let oldX = (line.presentation() ?? line).position.x
        let attached = line.superlayer === parent
        if !attached { parent.addSublayer(line) }
        line.frame = frame
        line.cornerRadius = min(5, frame.width / 2)
        view.effectiveAppearance.performAsCurrentDrawingAppearance { line.backgroundColor = color.cgColor }
        if attached, animated, GLMFlowMotion.allowed(view), abs(oldX - frame.midX) > 0.5 {
            GLMFlowMotion.animate(line, "position.x", from: oldX, to: frame.midX, duration: GLMFlowMotion.quick)
        }
    }
}
