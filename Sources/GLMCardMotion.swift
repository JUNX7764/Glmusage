import AppKit

/// 背景先从纵深浮起，文字和控件留在真实位置。重排只沿共同卡片的下沿传递光线。
enum GLMCardMotion {
    static let depth = GLMFlowMotion.temporary + "depth"
    private static let fold = GLMFlowMotion.temporary + "fold."

    struct Edge {
        let y: CGFloat
        let opacity: CGFloat
    }

    static func lines(in app: AppDelegate) -> [CALayer] {
        app.panelRoot.layer?.sublayers?.filter { $0.name?.hasPrefix(fold) == true } ?? []
    }

    static func line(for card: GLMPanelCard, in app: AppDelegate) -> CALayer? {
        guard let id = card.identifier else { return nil }
        return app.panelRoot.layer?.sublayers?.first { $0.name == fold + id.rawValue }
    }

    static func reveal(_ card: GLMPanelCard, delay: TimeInterval) {
        guard GLMFlowMotion.allowed(card), !card.material.increasedContrast, !GLMFlowMotion.solid,
              let host = card.layer, let content = card.content.layer, !card.bounds.isEmpty else { return }
        let face = CAGradientLayer()
        face.name = depth
        face.frame = card.bounds.insetBy(dx: card.flow == nil ? 1 : GLMFlowPalette.inset / 2, dy: 1)
        face.cornerRadius = GLMPanelCard.cornerRadius
        face.cornerCurve = .continuous
        face.startPoint = CGPoint(x: 0.05, y: 1)
        face.endPoint = CGPoint(x: 0.95, y: 0)
        let primary = card.flow?.kind == .quota || (card.flow == nil && delay == 0)
        card.effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = card.flow?.kind == .quota || card.flow?.kind == .attachedPeak ? GLMFlowPalette.mint : GLMFlowPalette.accent
            face.colors = [tint.withAlphaComponent(primary ? 0.27 : 0.18).cgColor, tint.withAlphaComponent(0.025).cgColor]
            face.borderColor = tint.withAlphaComponent(0.29).cgColor
        }
        face.borderWidth = 0.8
        host.sublayers?.first { $0.name == depth }?.removeFromSuperlayer()
        host.insertSublayer(face, below: content)
        let duration = GLMFlowMotion.geometry
        GLMFlowMotion.animate(face, "transform.scale", from: primary ? 0.84 : 0.91, to: 1,
                              duration: duration, delay: delay, spring: true)
        GLMFlowMotion.animate(face, "position.y", from: face.position.y - min(12, face.bounds.height * 0.18),
                              to: face.position.y, duration: duration, delay: delay, spring: true)
        fade(face, delay: delay)
    }

    /// 只保存视口坐标。即使在同一轮事件内连点，换树后仍能从上一次落笔处接上。
    static func bottom(_ card: GLMPanelCard, in app: AppDelegate) -> Edge {
        let scroll = app.panelScroll.contentView.bounds.minY
        guard let line = line(for: card, in: app) else {
            return Edge(y: card.frame.maxY - scroll, opacity: 0)
        }
        return Edge(y: GLMFlowMotion.displayed(line, "position.y") - scroll,
                    opacity: GLMFlowMotion.displayed(line, "opacity"))
    }

    static func join(_ card: GLMPanelCard, from old: Edge, in app: AppDelegate) {
        guard GLMFlowMotion.allowed(card), !card.material.increasedContrast, !GLMFlowMotion.solid,
              let host = app.panelRoot.layer, let id = card.identifier else { return }
        let clip = app.panelScroll.contentView.bounds
        let start = min(clip.height, max(0, old.y)) + clip.minY
        let end = min(card.frame.maxY, clip.maxY)
        guard abs(start - end) > 0.5 else { return }
        let line = CAGradientLayer()
        line.name = fold + id.rawValue
        line.zPosition = 1
        line.bounds = CGRect(x: 0, y: 0, width: card.content.bounds.width, height: 18)
        line.position = CGPoint(x: card.frame.midX, y: end)
        line.startPoint = CGPoint(x: 0.5, y: 0)
        line.endPoint = CGPoint(x: 0.5, y: 1)
        line.locations = [0, 0.46, 0.5, 0.54, 1]
        card.effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = card.flow?.kind == .attachedPeak ? GLMFlowPalette.mint : GLMFlowPalette.accent
            line.colors = [0, 0.14, 0.56, 0.14, 0].map { tint.withAlphaComponent($0).cgColor }
        }
        host.addSublayer(line)
        GLMFlowMotion.animate(line, "position.y", from: start, to: end, duration: GLMFlowMotion.geometry, spring: true)
        fade(line, delay: 0, from: old.opacity)
    }

    private static func fade(_ layer: CALayer, delay: TimeInterval, from: CGFloat = 0) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak layer] in layer?.removeFromSuperlayer() }
        layer.opacity = 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [from, 1, 0.72, 0]
        fade.keyTimes = [0, 0.16, 0.47, 1]
        fade.duration = GLMFlowMotion.geometry + GLMFlowMotion.quick / 2
        fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        fade.fillMode = .backwards
        layer.add(fade, forKey: GLMFlowMotion.prefix + "opacity")
        CATransaction.commit()
    }
}
