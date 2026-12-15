import AppKit

/// 原生滚动阅读锚点。只保存卡片标识与视图几何，不保存账号、凭据或业务数据。
/// GlmUsage 的 document 上沿固定在 clip 顶部，向下滚动时 bounds.origin.y 增大。
struct GLMPanelReadingPosition: Equatable {
    let cardID: String?
    let distance: CGFloat
    let scrollY: CGFloat

    init(cardID: String?, distance: CGFloat, scrollY: CGFloat) {
        self.cardID = cardID
        self.distance = distance
        self.scrollY = scrollY
    }

    static func top(of view: NSView, in stack: NSStackView) -> CGFloat {
        stack.isFlipped ? view.frame.minY - stack.bounds.minY : stack.bounds.maxY - view.frame.maxY
    }

    init(stack: NSStackView, cards: [String: NSView], clip: NSClipView) {
        let y = clip.bounds.minY
        let first = cards.filter {
            Self.top(of: $0.value, in: stack) + $0.value.frame.height > y + 0.5
        }.min {
            Self.top(of: $0.value, in: stack) < Self.top(of: $1.value, in: stack)
        }
        scrollY = y
        cardID = y <= 0.5 ? nil : first?.key
        distance = first.map { Self.top(of: $0.value, in: stack) - y } ?? 0
    }

    /// 卡片移动后仍恢复原卡内位置；卡片隐藏/删除时回退到原滚动 Y，由调用方 clamp 到有效范围。
    func target(in stack: NSStackView, cards: [String: NSView]) -> CGFloat {
        guard let cardID, let view = cards[cardID] else { return scrollY }
        // 内容变短后，旧的“卡内已滚过距离”可能不再存在；此时把卡头留在顶部附近。
        let relative = -distance >= view.frame.height ? 8 : distance
        return Self.top(of: view, in: stack) - relative
    }
}
