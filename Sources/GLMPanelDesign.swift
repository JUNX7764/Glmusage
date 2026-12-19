import AppKit

/// 布局和背景是两个选择。未选择过样式的安装（含升级）进入流光，显式选择长期保留。
enum GLMPanelDesign: String, CaseIterable {
    case classic, flow

    static let defaultsKey = "panel.design.v1"
    static let flowLayoutKey = "panelCardLayout.flow.v1"
    var title: String { self == .flow ? "流光 · 探索版" : "经典" }
    var defaultLayout: GLMPanelLayout { self == .flow ? .flowDefault : .default }
    var layoutKey: String { self == .flow ? Self.flowLayoutKey : GLMPanelLayout.defaultsKey }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .flow
    }

    static func preview(_ arguments: [String]) -> Self {
        if arguments.contains("--preview-classic") { return .classic }
        if arguments.contains(where: { $0.hasPrefix("--preview-flow") }) { return .flow }
        // 原有 GUI 回归验证的是经典卡片几何。普通预览与用户的首次打开保持一致。
        return arguments.contains(where: { $0.hasSuffix("-test") }) ? .classic : .flow
    }
}

extension GLMPanelLayout {
    static var flowDefault: Self { Self.default.flowSeed }

    /// 新样式第一次使用时继承用户的显隐、排序和开合。只调整未定制的顺序与默认历史状态。
    var flowSeed: Self {
        var copy = self
        if order == Self.default.order { copy.move(.daily, to: 2) }
        if expandedSections == Self.default.expandedSections { copy.toggleSection(.history) }
        return copy
    }
}

extension GLMPanelSnapshot {
    var flowTodayCalls: String? {
        guard !daily.pendingNote, usage.pendingLine == nil, !usage.today.isOutdated,
              usage.today.totalCallsText != "--" else { return nil }
        return usage.today.totalCallsText + " 次调用"
    }

    var isFlow: Bool { design == .flow }

    /// 概览只是视图过滤。隐藏额度时直接进入可排序的完整列表，防止出现无法退出或空白的概览。
    private var hasFlowOverview: Bool {
        isFlow && !isSecondaryPage && layout.isVisible(.quota)
            && layout.visibleOrder.contains { ![.quota, .peak, .resetCards].contains($0) }
    }

    var offersFlowDetails: Bool { hasFlowOverview && updateConfirmation == nil }
    var flowSummary: Bool { hasFlowOverview && !flowDetails }
    var displayedCards: [GLMPanelCardID] {
        guard flowSummary else { return layout.visibleOrder }
        return [.quota, .peak, .daily, .resetCards].filter {
            layout.isVisible($0) && ($0 != .daily || structure.dailyExpanded)
        }
    }

    var continuousBody: Bool { isFlow && !isSecondaryPage && !displayedCards.isEmpty }

    private func previousCard(before id: GLMPanelCardID) -> GLMPanelCardID? {
        let cards = displayedCards
        guard let i = cards.firstIndex(of: id), i > 0 else { return nil }
        return cards[i - 1]
    }

    /// 深色背景只从页眉向下延续。排序、显隐或前置横幅使额度离开页眉时，按正文分区渲染。
    var hasFlowQuotaHeader: Bool {
        isFlow && !isSecondaryPage && displayedCards.first == .quota
            && !updateProgressActive && updateConfirmation == nil && !updateButtonVisible && recoveryAction == .none
    }

    var peakFollowsQuota: Bool { hasFlowQuotaHeader && previousCard(before: .peak) == .quota }

    func drawsSectionRule(before id: GLMPanelCardID) -> Bool {
        guard let previous = previousCard(before: id) else { return false }
        return !hasFlowQuotaHeader || (previous != .quota && !(previous == .peak && peakFollowsQuota))
    }
}

extension AppDelegate {
    /// 两行共用右对齐制表位，按最长选项留宽。箭头、高亮和键盘导航仍由 NSMenu 绘制和处理。
    func styleMenuItem(_ title: String, value: String) -> NSMenuItem {
        let labelFont = NSFont.menuFont(ofSize: 0)
        let valueFont = NSFont.menuFont(ofSize: labelFont.pointSize - 1)
        let options = GLMPanelDesign.allCases.map(\.title) + GLMPanelBackgroundStyle.allCases.map(\.title)
        func widest(_ strings: [String], font: NSFont) -> CGFloat {
            strings.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        }
        let end = ceil(widest(["面板样式", "背景样式"], font: labelFont) + 32 + widest(options, font: valueFont))
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: end, options: [:])]
        let text = NSMutableAttributedString(string: title + "\t", attributes: [.font: labelFont])
        text.append(NSAttributedString(string: value, attributes: [
            .font: valueFont, .foregroundColor: NSColor.secondaryLabelColor]))
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = text
        return item
    }

    func designMenuItem() -> NSMenuItem {
        let root = styleMenuItem("面板样式", value: panelDesign.title)
        root.isEnabled = !showingCardSettings && !showingFailureDetails && updateConfirmation == nil
        let menu = NSMenu()
        for design in GLMPanelDesign.allCases {
            let item = menu.addItem(withTitle: design.title, action: #selector(selectDesign(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = design.rawValue
            item.state = design == panelDesign ? .on : .off
        }
        root.submenu = menu
        return root
    }

    @objc func selectDesign(_ item: NSMenuItem) {
        guard !showingCardSettings, !showingFailureDetails, updateConfirmation == nil,
              let raw = item.representedObject as? String, let next = GLMPanelDesign(rawValue: raw),
              next != panelDesign else { return }
        if panelDesign == .classic { classicReadingPosition = capturePanelReadingPosition() }
        panelDesign = next
        if !preview { UserDefaults.standard.set(next.rawValue, forKey: GLMPanelDesign.defaultsKey) }
        flowDetails = false
        flowPeakExpanded = false
        savedPanelReadingPosition = next == .classic ? classicReadingPosition : nil
        rebuildPanel(force: true)
    }

    @objc func toggleFlowDetails() {
        guard lastPanelSnapshot?.offersFlowDetails == true else { return }
        flowDetails.toggle()
        rebuildPanel(force: true)
    }

    @objc func toggleFlowPeak() {
        flowPeakExpanded.toggle()
        rebuildPanel()
    }
}
