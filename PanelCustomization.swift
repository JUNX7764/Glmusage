import Foundation

enum GLMPanelCardID: String, CaseIterable, Codable {
    case quota, peak, resetCards, usage, daily, history, mcp, speed, cache

    var title: String {
        switch self {
        case .quota: return "剩余额度"
        case .peak: return "峰谷状态"
        case .resetCards: return "重置卡"
        case .usage: return "用量情况"
        case .daily: return "每日用量"
        case .history: return "额度周期回顾"
        case .mcp: return "MCP 工具"
        case .speed: return "模型速度"
        case .cache: return "缓存命中"
        }
    }
}

enum GLMPanelMoveDirection {
    case up, down
    var offset: Int { self == .up ? -1 : 1 }
}

struct GLMPanelLayout: Equatable {
    private struct Stored: Codable {
        let order: [String]
        let hidden: [String]
        let expandedDetails: [String]?
        let expandedSections: [String]?
    }

    static let defaultsKey = "panelCardLayout.v1"
    static let `default` = GLMPanelLayout(order: GLMPanelCardID.allCases, hidden: [])

    private(set) var order: [GLMPanelCardID]
    private(set) var hidden: Set<GLMPanelCardID>

    private static let detailCards: Set<GLMPanelCardID> = [.mcp, .speed, .cache]
    private(set) var expandedDetails: Set<GLMPanelCardID> = []
    private static let sectionCards: Set<GLMPanelCardID> = [.usage, .daily, .history]
    private(set) var expandedSections: Set<GLMPanelCardID> = [.usage, .daily, .history]

    mutating func toggleDetail(_ id: GLMPanelCardID) {
        guard Self.detailCards.contains(id) else { return }
        if !expandedDetails.insert(id).inserted { expandedDetails.remove(id) }
    }

    mutating func toggleSection(_ id: GLMPanelCardID) {
        guard Self.sectionCards.contains(id) else { return }
        if !expandedSections.insert(id).inserted { expandedSections.remove(id) }
    }

    var visibleOrder: [GLMPanelCardID] { order.filter { !hidden.contains($0) } }

    func isVisible(_ id: GLMPanelCardID) -> Bool { !hidden.contains(id) }

    mutating func setVisible(_ visible: Bool, for id: GLMPanelCardID) {
        if visible { hidden.remove(id) } else { hidden.insert(id) }
    }

    mutating func move(_ id: GLMPanelCardID, direction: GLMPanelMoveDirection) {
        guard let index = order.firstIndex(of: id) else { return }
        move(id, to: index + direction.offset)
    }

    mutating func move(_ id: GLMPanelCardID, to destination: Int) {
        guard let source = order.firstIndex(of: id), !order.isEmpty else { return }
        let target = max(0, min(destination, order.count - 1))
        guard source != target else { return }
        let item = order.remove(at: source)
        order.insert(item, at: target)
    }

    static func normalized(order savedOrder: [GLMPanelCardID], hidden savedHidden: Set<GLMPanelCardID>) -> Self {
        var result: [GLMPanelCardID] = []
        for id in savedOrder where !result.contains(id) { result.append(id) }

        // 旧配置没有的新卡片按当前默认顺序的相对位置插入，而不是静默丢弃或一律追加末尾。
        for id in GLMPanelCardID.allCases where !result.contains(id) {
            guard let defaultIndex = GLMPanelCardID.allCases.firstIndex(of: id) else { continue }
            let successors = GLMPanelCardID.allCases[GLMPanelCardID.allCases.index(after: defaultIndex)...]
            if let next = successors.first(where: { result.contains($0) }), let index = result.firstIndex(of: next) {
                result.insert(id, at: index)
            } else {
                result.append(id)
            }
        }
        let known = Set(GLMPanelCardID.allCases)
        return Self(order: result, hidden: savedHidden.intersection(known))
    }

    static func decode(_ data: Data?, fallback: Self = .default) -> Self {
        guard let data, let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return fallback }
        var layout = normalized(order: stored.order.compactMap(GLMPanelCardID.init),
                                hidden: Set(stored.hidden.compactMap(GLMPanelCardID.init)))
        // 旧版已保存的布局保持原有展开状态。新用户和恢复默认从折叠状态开始。
        layout.expandedDetails = stored.expandedDetails.map {
            Self.detailCards.intersection($0.compactMap(GLMPanelCardID.init))
        } ?? Self.detailCards
        // 用量情况、每日图与周期历史在旧版始终展开；显式保存的空集合代表全部收起。
        layout.expandedSections = stored.expandedSections.map {
            Self.sectionCards.intersection($0.compactMap(GLMPanelCardID.init))
        } ?? Self.sectionCards
        return layout
    }

    func encoded() throws -> Data {
        let stored = Stored(order: order.map(\.rawValue),
                            hidden: GLMPanelCardID.allCases.filter { hidden.contains($0) }.map(\.rawValue),
                            expandedDetails: GLMPanelCardID.allCases.filter { expandedDetails.contains($0) }.map(\.rawValue),
                            expandedSections: GLMPanelCardID.allCases.filter { expandedSections.contains($0) }.map(\.rawValue))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(stored)
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        decode(defaults.data(forKey: defaultsKey))
    }

    func save(to defaults: UserDefaults = .standard, key: String = Self.defaultsKey) {
        guard let data = try? encoded() else { return }
        defaults.set(data, forKey: key)
    }
}

import AppKit

private final class GLMDragHandleView: NSImageView {
    var onMouseDown: ((NSEvent) -> Void)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return nil }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    override func mouseDown(with event: NSEvent) { onMouseDown?(event) }
    override func mouseDragged(with event: NSEvent) { onMouseDragged?(event) }
    override func mouseUp(with event: NSEvent) { onMouseUp?(event) }
}

final class GLMCardSettingsTableView: NSTableView {
    var onCancelDrag: (() -> Bool)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, onCancelDrag?() == true { return }
        super.keyDown(with: event)
    }
    override func cancelOperation(_ sender: Any?) {
        if onCancelDrag?() == true { return }
        super.cancelOperation(sender)
    }
}

final class GLMCardSettingRowView: NSTableCellView {
    let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let upButton = GLMPanelAction(image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "上移") ?? NSImage(), target: nil, action: nil)
    let downButton = GLMPanelAction(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "下移") ?? NSImage(), target: nil, action: nil)
    var onToggle: ((Bool) -> Void)?
    var onMove: ((GLMPanelMoveDirection) -> Void)?
    var onDragDown: ((NSPoint) -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragUp: ((NSPoint) -> Void)?
    private(set) var configuredState = NSControl.StateValue.off
    var isDragSource = false { didSet { needsDisplay = true } }
    var dropBefore: Bool? { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        checkbox.target = self; checkbox.action = #selector(toggle)
        checkbox.font = .systemFont(ofSize: 12)
        for button in [upButton, downButton] {
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.alignment = .center
            button.contentTintColor = .secondaryLabelColor
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        upButton.target = self; upButton.action = #selector(moveUpAction)
        downButton.target = self; downButton.action = #selector(moveDownAction)
        let handle = GLMDragHandleView(image: NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "拖动排序") ?? NSImage())
        handle.contentTintColor = .tertiaryLabelColor
        handle.identifier = NSUserInterfaceItemIdentifier("CardDragHandle")
        handle.onMouseDown = { [weak self] event in self?.onDragDown?(event.locationInWindow) }
        handle.onMouseDragged = { [weak self] event in self?.onDragMoved?(event.locationInWindow) }
        handle.onMouseUp = { [weak self] event in self?.onDragUp?(event.locationInWindow) }
        let spring = NSView()
        spring.setContentHuggingPriority(.init(1), for: .horizontal)
        spring.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [checkbox, spring, upButton, downButton, handle])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            handle.widthAnchor.constraint(equalToConstant: 20),
            handle.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(id: GLMPanelCardID, visible: Bool, first: Bool, last: Bool) {
        checkbox.title = id.title
        checkbox.state = visible ? .on : .off
        configuredState = checkbox.state
        checkbox.setAccessibilityLabel("显示\(id.title)")
        checkbox.identifier = NSUserInterfaceItemIdentifier("CardToggle.\(id.rawValue)")
        upButton.isEnabled = !first
        downButton.isEnabled = !last
        upButton.setAccessibilityLabel("上移\(id.title)")
        downButton.setAccessibilityLabel("下移\(id.title)")
        upButton.identifier = NSUserInterfaceItemIdentifier("CardMoveUp.\(id.rawValue)")
        downButton.identifier = NSUserInterfaceItemIdentifier("CardMoveDown.\(id.rawValue)")
        toolTip = "拖动调整\(id.title)顺序"
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isDragSource {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        if let dropBefore {
            let y = (dropBefore == isFlipped) ? bounds.minY : bounds.maxY - 2
            NSColor.controlAccentColor.setFill()
            NSRect(x: bounds.minX + 2, y: y, width: max(0, bounds.width - 4), height: 2).fill()
        }
    }

    @objc private func toggle(_ sender: NSButton) { onToggle?(sender.state == .on) }
    @objc private func moveUpAction() { onMove?(.up) }
    @objc private func moveDownAction() { onMove?(.down) }
}

final class GLMCardSettingsView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private struct Drag {
        let id: GLMPanelCardID
        let start: NSPoint
        var active = false
    }
    private(set) var layout: GLMPanelLayout
    private let defaultLayout: GLMPanelLayout
    private let flow: Bool
    private let onChange: (GLMCardSettingsView) -> Void
    private let onDone: (GLMCardSettingsView) -> Void
    let table = GLMCardSettingsTableView()
    private var resetButton: NSButton!
    private var doneButton: NSButton!
    private var layoutBeforeReset: GLMPanelLayout?
    private var drag: Drag?
    private(set) var dragSessionActive = false

    /// 打开设置页时的初始焦点视图：Space 等按键应作用于设置控件，而不是残留的上一次点击目标。
    var initialKeyView: NSView { table }

    init(layout: GLMPanelLayout, design: GLMPanelDesign, onChange: @escaping (GLMCardSettingsView) -> Void,
         onDone: @escaping (GLMCardSettingsView) -> Void) {
        self.layout = layout
        self.defaultLayout = design.defaultLayout
        self.flow = design == .flow
        self.onChange = onChange
        self.onDone = onDone
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("card"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 34
        table.selectionHighlightStyle = .none
        table.allowsEmptySelection = true
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.onCancelDrag = { [weak self] in self?.cancelDrag() ?? false }

        let title = NSTextField(labelWithString: "卡片显示与排序")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let instructions = "拖动或用箭头排序，Esc 取消拖动。改动自动保存。"
        let hint = NSTextField(wrappingLabelWithString: design == .flow
            ? "概览始终显示剩余额度和每日用量。\n" + instructions : instructions)
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .secondaryLabelColor
        let reset = NSButton(title: "恢复默认卡片布局", target: self, action: #selector(resetLayout))
        reset.identifier = NSUserInterfaceItemIdentifier("CardResetOrUndo")
        reset.isEnabled = layout != defaultLayout
        let done = NSButton(title: "完成", target: self, action: #selector(done))
        done.keyEquivalent = "\r"
        done.bezelStyle = .rounded
        done.controlSize = .regular
        self.resetButton = reset
        self.doneButton = done
        let actions = NSStackView(views: [reset, NSView(), done])
        actions.orientation = .horizontal
        actions.alignment = .centerY

        let stack = GLMPanelStack()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [title, hint, table, actions] { stack.addArrangedSubview(view) }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            table.widthAnchor.constraint(equalTo: stack.widthAnchor),
            table.heightAnchor.constraint(equalToConstant: CGFloat(GLMPanelCardID.allCases.count) * 36),
            actions.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelDrag() }
        wireKeyLoop()
    }

    /// 设置页 key view loop：表格 → 每行复选框 → 上移/下移 → 恢复默认 → 完成 → 回到表格。
    /// 不接线时 Space 会落到进入设置页前的残留焦点（如「···」按钮），把菜单再弹出来并关掉 transient Popover。
    private func wireKeyLoop() {
        var chain: [NSView] = [table]
        for row in 0..<numberOfRows(in: table) {
            guard let rowView = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? GLMCardSettingRowView else { continue }
            chain.append(rowView.checkbox)
            chain.append(rowView.upButton)
            chain.append(rowView.downButton)
        }
        chain.append(resetButton)
        chain.append(doneButton)
        for (current, next) in zip(chain, chain.dropFirst()) {
            current.nextKeyView = next
        }
        doneButton.nextKeyView = table
    }

    func setVisible(_ visible: Bool, for id: GLMPanelCardID) {
        layout.setVisible(visible, for: id)
        layoutBeforeReset = nil
        commit()
    }

    func move(_ id: GLMPanelCardID, direction: GLMPanelMoveDirection) {
        layout.move(id, direction: direction)
        layoutBeforeReset = nil
        commit()
    }

    func revealRows() {
        for i in layout.order.indices {
            guard let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) else { continue }
            GLMFlowMotion.enter(cell, opacity: 0.40, delay: Double(min(i, 5)) * GLMFlowMotion.stagger)
        }
    }

    private func commit() {
        cancelDrag()
        resetButton.title = layoutBeforeReset == nil ? "恢复默认卡片布局" : "撤销恢复"
        resetButton.setAccessibilityLabel(resetButton.title)
        resetButton.isEnabled = layoutBeforeReset != nil || layout != defaultLayout
        let previous = rowPositions()
        let focused = (window?.firstResponder as? NSButton)?.identifier
        table.reloadData()
        wireKeyLoop()
        table.layoutSubtreeIfNeeded()
        for i in layout.order.indices {
            guard let row = table.rowView(atRow: i, makeIfNecessary: false),
                  let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? GLMCardSettingRowView,
                  let key = cell.checkbox.identifier, let prior = previous[key] else { continue }
            // NSTableView 在 reloadData 后立即按新行命中。原位反馈，不让上下移按钮滑过邻行。
            if prior.y != row.frame.minY || prior.state != cell.checkbox.state {
                cell.wantsLayer = true
                cell.layer?.cornerRadius = 7
                GLMFlowMotion.pulse(cell, color: flow ? GLMFlowPalette.accent : GLMPeakTint.accent)
                GLMFlowMotion.enter(cell.checkbox, opacity: 0.55)
            }
            if let focused, let button = [cell.checkbox, cell.upButton, cell.downButton].first(where: { $0.identifier == focused }) {
                window?.makeFirstResponder(button.isEnabled ? button : cell.checkbox)
            }
        }
        onChange(self)
    }

    private func rowPositions() -> [NSUserInterfaceItemIdentifier: (y: CGFloat, state: NSControl.StateValue)] {
        var positions: [NSUserInterfaceItemIdentifier: (CGFloat, NSControl.StateValue)] = [:]
        for i in layout.order.indices {
            guard let row = table.rowView(atRow: i, makeIfNecessary: false),
                  let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? GLMCardSettingRowView,
                  let key = cell.checkbox.identifier else { continue }
            positions[key] = (row.frame.minY, cell.configuredState)
        }
        return positions
    }

    @objc private func resetLayout() {
        if let previous = layoutBeforeReset {
            layout = previous
            layoutBeforeReset = nil
        } else {
            guard layout != defaultLayout else { return }
            layoutBeforeReset = layout
            layout = defaultLayout
        }
        commit()
    }
    @objc private func done() { onDone(self) }

    func numberOfRows(in tableView: NSTableView) -> Int { layout.order.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = layout.order[row]
        let view = GLMCardSettingRowView()
        view.configure(id: id, visible: layout.isVisible(id), first: row == 0, last: row == layout.order.count - 1)
        if flow { view.checkbox.contentTintColor = layout.isVisible(id) ? GLMFlowPalette.ink : .secondaryLabelColor }
        // reloadData 之后，旧行即使仍被按键事件持有也不能再改动当前排序。
        let activeEditor = { [weak self, weak view] () -> GLMCardSettingsView? in
            guard let view, let self, self.table.view(atColumn: 0, row: row, makeIfNecessary: false) === view else { return nil }
            return self
        }
        view.onToggle = { visible in activeEditor()?.setVisible(visible, for: id) }
        view.onMove = { direction in activeEditor()?.move(id, direction: direction) }
        view.onDragDown = { point in activeEditor()?.beginDrag(id, at: point) }
        view.onDragMoved = { point in activeEditor()?.updateDrag(at: point) }
        view.onDragUp = { point in activeEditor()?.finishDrag(at: point) }
        return view
    }

    private func beginDrag(_ id: GLMPanelCardID, at point: NSPoint) {
        cancelDrag()
        drag = Drag(id: id, start: point)
        window?.makeFirstResponder(table)
    }

    private func updateDrag(at point: NSPoint) {
        guard var current = drag else { return }
        if !current.active {
            guard hypot(point.x - current.start.x, point.y - current.start.y) >= 4 else { return }
            current.active = true
            drag = current
            dragSessionActive = true
        }
        let insertion = insertionIndex(at: point)
        updateDragIndicators(insertion: insertion)
        (insertion == nil ? NSCursor.operationNotAllowed : NSCursor.closedHand).set()
    }

    private func finishDrag(at point: NSPoint) {
        guard let current = drag else { return }
        let insertion = current.active ? insertionIndex(at: point) : nil
        cancelDrag()
        guard let insertion, let source = layout.order.firstIndex(of: current.id) else { return }
        let destination = source < insertion ? insertion - 1 : insertion
        guard source != destination else { return }
        layout.move(current.id, to: destination)
        layoutBeforeReset = nil
        commit()
    }

    @discardableResult
    func cancelDrag() -> Bool {
        guard drag != nil else { return false }
        drag = nil
        dragSessionActive = false
        updateDragIndicators(insertion: nil)
        NSCursor.arrow.set()
        return true
    }

    private func insertionIndex(at point: NSPoint) -> Int? {
        guard window?.isVisible == true else { return nil }
        let location = table.convert(point, from: nil)
        guard table.visibleRect.contains(location) else { return nil }
        for row in layout.order.indices {
            let frame = table.rect(ofRow: row)
            if table.isFlipped ? location.y < frame.midY : location.y > frame.midY { return row }
        }
        return layout.order.count
    }

    private func updateDragIndicators(insertion: Int?) {
        let source = drag.flatMap { layout.order.firstIndex(of: $0.id) }
        for row in layout.order.indices {
            guard let view = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? GLMCardSettingRowView else { continue }
            view.isDragSource = dragSessionActive && row == source
            if dragSessionActive, let insertion, insertion != source, insertion != (source ?? -1) + 1 {
                view.dropBefore = insertion == layout.order.count ? (row == layout.order.count - 1 ? false : nil)
                    : (row == insertion ? true : nil)
            } else {
                view.dropBefore = nil
            }
        }
    }
}
