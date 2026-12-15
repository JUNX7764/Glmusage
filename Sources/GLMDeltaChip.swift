import AppKit

/// 比较值纯文本布局容器。保留既有类型名以缩小改动面；视觉不再是带方向色的 soft chip。
final class GLMDeltaChip: NSView {
    let valueLabel = NSTextField(labelWithString: "")

    static func size(for text: String, font: NSFont) -> NSSize {
        NSSize(width: ceil((text as NSString).size(withAttributes: [.font: font]).width), height: 20)
    }

    static func requiresTwoRows(halfWidth: CGFloat, captionWidth: CGFloat,
                                chipWidth: CGFloat) -> Bool {
        captionWidth + 4 + chipWidth > halfWidth
    }

    init(text: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        valueLabel.stringValue = text
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        valueLabel.textColor = .labelColor
        valueLabel.maximumNumberOfLines = 1
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(valueLabel)
        NSLayoutConstraint.activate([
            valueLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    override var intrinsicContentSize: NSSize {
        Self.size(for: valueLabel.stringValue, font: valueLabel.font!)
    }
}
