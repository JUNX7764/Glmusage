import AppKit

protocol GLMFlowMotionStopping: AnyObject { func stopMotion() }

/// 动画只改变展示层。每次提交先落定约束、读数、命中范围和辅助功能，不靠完成回调写状态。
enum GLMFlowMotion {
    // 仅用于视觉时长。悬停意图、点击、刷新忙碌阈值、业务回执和定时任务使用各自的时钟。
    static let speed = 0.75
    static let quick = 0.125 / speed
    static let content = 0.185 / speed
    static let geometry = 0.245 / speed
    static let glint = 0.485 / speed
    static let stagger = 0.032 / speed
    static var increasedContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static var solid: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    static let prefix = "glm.flow."
    static let temporary = prefix + "temporary."
    @TaskLocal static var suppressMotion = false
    static var reduced: Bool { suppressMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func allowed(_ view: NSView) -> Bool {
        view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor && !reduced
    }

    static func animate(_ layer: CALayer?, _ path: String, from: Any, to: Any,
                        duration: TimeInterval, additive: Bool = false, delay: TimeInterval = 0,
                        timing: CAMediaTimingFunction? = nil, spring: Bool = false) {
        guard let layer, !reduced else { return }
        let move: CABasicAnimation
        if spring {
            // 用已经按 0.75 倍换算的时长确定固有频率。峰值回弹约 8%，次峰小于 1%。
            let bounce = CASpringAnimation(keyPath: path)
            let frequency = 11 / duration
            bounce.mass = 1
            bounce.stiffness = frequency * frequency
            bounce.damping = 1.26 * frequency
            move = bounce
        } else {
            move = CABasicAnimation(keyPath: path)
            move.timingFunction = timing ?? CAMediaTimingFunction(controlPoints: 0.22, 0.78, 0.26, 1)
        }
        move.fromValue = from
        move.toValue = to
        move.duration = duration
        move.isAdditive = additive
        if delay > 0 {
            move.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
            move.fillMode = .backwards
        }
        layer.add(move, forKey: prefix + path)
    }

    /// 新树尚未提交时没有呈现帧，连续两次操作从最近一次的动画起点接续。
    static func displayed(_ layer: CALayer, _ path: String) -> CGFloat {
        let animation = layer.animation(forKey: prefix + path)
        let start = (animation as? CABasicAnimation)?.fromValue ?? (animation as? CAKeyframeAnimation)?.values?.first
        let value = layer.presentation()?.value(forKeyPath: path) ?? start ?? layer.value(forKeyPath: path)
        return (value as? NSNumber)?.doubleValue ?? 0
    }

    static func offset(_ view: NSView, x: CGFloat = 0, y: CGFloat = 0, duration: TimeInterval = geometry) {
        guard allowed(view), !(view is NSButton), abs(x) + abs(y) > 0.5 else { return }
        let dy = view.superview?.isFlipped == true ? y : -y
        animate(view.layer, "position", from: CGPoint(x: x, y: dy), to: CGPoint.zero,
                duration: duration, additive: true)
    }

    static func enter(_ view: NSView?, x: CGFloat = 0, y: CGFloat = 0,
                      opacity: CGFloat = 0.45, duration: TimeInterval = content, delay: TimeInterval = 0) {
        guard let view, allowed(view) else { return }
        if view.layer == nil { view.wantsLayer = true }
        offset(view, x: x, y: y, duration: duration)
        guard !increasedContrast, !solid, let layer = view.layer else { return }
        let start = layer.animation(forKey: prefix + "opacity") == nil
            ? Float(opacity) : layer.presentation()?.opacity ?? Float(opacity)
        animate(layer, "opacity", from: start, to: layer.opacity, duration: duration, delay: delay)
    }

    /// 在原位收拢描边，适用于连续点按和排序。只改变展示层，不改圆角、边框的最终值或命中。
    static func pulse(_ view: NSView?, color: NSColor, strength: CGFloat = 0.56) {
        guard let view, allowed(view), let layer = view.layer else { return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = color.withAlphaComponent(increasedContrast ? 0.95 : strength)
            animate(layer, "borderColor", from: tint.cgColor,
                    to: layer.borderColor ?? tint.withAlphaComponent(0).cgColor, duration: geometry)
            animate(layer, "borderWidth", from: max(layer.borderWidth + 1, 1.5),
                    to: layer.borderWidth, duration: geometry)
        }
    }

    static func cancel(in view: NSView) {
        (view as? GLMFlowMotionStopping)?.stopMotion()
        func cancelLayer(_ layer: CALayer) {
            for key in layer.animationKeys() ?? [] where key.hasPrefix(prefix) {
                layer.removeAnimation(forKey: key)
            }
            for child in layer.sublayers ?? [] where !(child.delegate is NSView) { cancelLayer(child) }
            if layer.name?.hasPrefix(temporary) == true { layer.removeFromSuperlayer() }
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
        guard attached, animated else { return }
        line.removeAnimation(forKey: GLMFlowMotion.prefix + "position.x")
        if GLMFlowMotion.allowed(view), abs(oldX - frame.midX) > 0.5 {
            GLMFlowMotion.animate(line, "position.x", from: oldX, to: frame.midX, duration: GLMFlowMotion.quick)
        }
    }
}

extension GLMFlowMotion {
    /// AppKit 图层锚点可能位于左下角。只绕装饰本身的中心转动，避免在原点旋转时扫过标题。
    static func turn(_ decoration: NSView?, radians: CGFloat, scale: CGFloat = 1,
                     duration: TimeInterval = content) {
        guard let decoration, allowed(decoration), !(decoration is NSButton) else { return }
        if decoration.layer == nil { decoration.wantsLayer = true }
        guard let layer = decoration.layer else { return }
        let dx = layer.bounds.width * (0.5 - layer.anchorPoint.x)
        let dy = layer.bounds.height * (0.5 - layer.anchorPoint.y)
        var start = CATransform3DMakeTranslation(dx, dy, 0)
        start = CATransform3DRotate(start, radians, 0, 0, 1)
        start = CATransform3DScale(start, scale, scale, 1)
        start = CATransform3DTranslate(start, -dx, -dy, 0)
        animate(layer, "transform", from: NSValue(caTransform3D: start),
                to: NSValue(caTransform3D: CATransform3DIdentity), duration: duration, additive: true, spring: true)
    }
}
