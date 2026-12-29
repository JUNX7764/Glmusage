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

    /// 只改变概览的呈现，保留升级前和明细中保存的显隐、排序与折叠偏好。
    var flowSummary: Bool { isFlow && !isSecondaryPage && !flowDetails }
    var showsExpandedDaily: Bool { flowSummary || structure.dailyExpanded }

    var offersFlowDetails: Bool {
        guard isFlow, !isSecondaryPage, updateConfirmation == nil else { return false }
        // 在明细里隐藏最后一张卡片后，仍能收起明细回到概览。
        return flowDetails || layout.visibleOrder.contains { ![.quota, .peak, .resetCards].contains($0) }
    }

    var displayedCards: [GLMPanelCardID] {
        guard flowSummary else { return layout.visibleOrder }
        return [.quota, .peak, .daily, .resetCards].filter {
            $0 == .quota || $0 == .daily || layout.isVisible($0)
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
    private var canSwitchPanelDesign: Bool {
        !showingCardSettings && !showingFailureDetails && updateConfirmation == nil
    }

    func addStyleMenuItems(to menu: NSMenu, labelFont: NSFont) {
        let designTitle = "面板样式"
        let backgroundTitle = "背景样式"
        let valueFont = NSFont.menuFont(ofSize: labelFont.pointSize - 1)
        let options = GLMPanelDesign.allCases.map(\.title) + GLMPanelBackgroundStyle.allCases.map(\.title)
        func widest(_ strings: [String], font: NSFont) -> CGFloat {
            strings.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        }
        // 两行共用按最长选项计算的制表位，切换样式时保持当前值右边缘不动。
        let end = ceil(widest([designTitle, backgroundTitle], font: labelFont) + 32 + widest(options, font: valueFont))
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: end, options: [:])]

        func addSubmenu(_ title: String, value: String, enabled: Bool = true) -> NSMenu {
            let text = NSMutableAttributedString(string: title + "\t", attributes: [.font: labelFont])
            text.append(NSAttributedString(string: value, attributes: [
                .font: valueFont, .foregroundColor: NSColor.secondaryLabelColor]))
            text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.attributedTitle = text
            item.isEnabled = enabled
            let submenu = NSMenu()
            item.submenu = submenu
            return submenu
        }

        let designs = addSubmenu(designTitle, value: panelDesign.title, enabled: canSwitchPanelDesign)
        for design in GLMPanelDesign.allCases {
            let item = designs.addItem(withTitle: design.title, action: #selector(selectDesign(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = design.rawValue
            item.state = design == panelDesign ? .on : .off
        }

        let backgrounds = addSubmenu(backgroundTitle, value: backgroundStyle.title)
        backgrounds.autoenablesItems = false
        for style in GLMPanelBackgroundStyle.allCases {
            let unavailable = style == .liquidGlass && !Self.supportsLiquidGlass
            let title = unavailable ? "液态玻璃（需 macOS 26+）" : style.title
            let item = backgrounds.addItem(withTitle: title, action: #selector(selectBackgroundStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = style == backgroundStyle ? .on : .off
            item.isEnabled = !unavailable
        }
    }

    @objc func selectDesign(_ item: NSMenuItem) {
        guard canSwitchPanelDesign,
              let raw = item.representedObject as? String, let next = GLMPanelDesign(rawValue: raw),
              next != panelDesign else { return }
        if panelDesign == .classic { classicReadingPosition = capturePanelReadingPosition() }
        panelDesign = next
        if !preview { UserDefaults.standard.set(next.rawValue, forKey: GLMPanelDesign.defaultsKey) }
        flowDetails = false
        flowPeakExpanded = false
        pinnedFlowReading = nil
        historyBrowser.comparisonID = nil
        flowDailyDays = 30
        savedPanelReadingPosition = next == .classic ? classicReadingPosition : nil
        rebuildPanel(force: true)
    }

    @objc func toggleFlowDetails() {
        guard lastPanelSnapshot?.offersFlowDetails == true else { return }
        flowDetails.toggle()
        if !flowDetails { historyBrowser.comparisonID = nil }
        rebuildPanel(force: true)
    }

    @objc func toggleFlowPeak() {
        flowPeakExpanded.toggle()
        rebuildPanel()
    }
}
