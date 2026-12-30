import Cocoa

extension AppDelegate {
    // MARK: - 面板组装（2026-11-21 Stage 2：快照驱动的全量/逐卡双路径）
    //
    // 全量装配 buildPanel(with:) 与逐卡增量 applyPanelSnapshot 共用同一组 make*Card
    // 组装函数、且一律从 GLMPanelSnapshot 渲染：杜绝「全量读原始状态、增量读快照」
    // 的两套口径漂移。原始 Date 已在快照构造时转为展示文案，组装函数不再触碰时间。

    var panelContentWidth: CGFloat { preview && CommandLine.arguments.contains("--preview-narrow") ? 280 : 330 }

    /// 参与焦点恢复/键盘链定位的稳定标识前缀（GLMRole.* 为统一命名，其余为既有回归依赖的标识）
    private static let panelFocusStablePrefixes = ["GLMRole.", "SpeedPeriod.", "CachePeriod.", "SpeedCollapse", "CacheCollapse", "GLMConnectionTitle"]

    func buildPanel() {
        buildPanel(with: currentPanelSnapshot())
    }

    /// 全量装配：拆掉 root 内容树整体重装（Stage 1 语义），结构变化与首次配置走这里。
    func buildPanel(with s: GLMPanelSnapshot) {
        GLMPanelUI.$material.withValue(s.material) {
        let reflow = GLMFlowReflow(self, to: s)
        let restoreHistoryFocus = historyCanvasForFocus.map { canvas in
            canvas.window?.firstResponder === canvas
        } ?? false
        historyCanvasForFocus = nil
        let savedFocus = capturePanelFocus()
        let savedPosition = positionForLayout(next: s)
        if !s.showingFailureDetails { showingFailureDetails = false }
        let root = panelRoot
        // 确认内容未变时让 NSTextView 留在原窗口中，保留滚动、文本选择和焦点。
        let keepConfirmation = s.updateConfirmation != nil && s.updateConfirmation == lastPanelSnapshot?.updateConfirmation
            && !s.isSecondaryPage && !s.updateProgressActive
        let banner = keepConfirmation ? root.arrangedSubviews.first {
            $0.identifier?.rawValue == "GLMUpdateConfirmation"
        } : nil
        // 设置编辑器只依赖布局和样式。连接、错误和更新状态变化时保留表格、焦点及撤销记录。
        let keptEditor = s.showingCardSettings && s.design == lastPanelSnapshot?.design
            && cardSettingsEditor?.layout == s.layout ? cardSettingsEditor : nil
        for view in root.arrangedSubviews where view !== banner && view !== keptEditor {
            root.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        root.orientation = .vertical; root.alignment = .centerX
        root.spacing = s.continuousBody ? 0 : 8
        root.edgeInsets = s.continuousBody ? NSEdgeInsets() : NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        if s.showingFailureDetails, let summary = s.failureSummary {
            cardSettingsEditor = nil
            addToRoot(panelLabel("刷新详情", size: 13, bold: true), in: root)
            for item in summary.items {
                let card = GLMPanelCard()
                let row = panelRow()
                row.addArrangedSubview(panelLabel(item.category, size: 12, bold: true))
                row.addArrangedSubview(panelSpacer())
                row.addArrangedSubview(panelLabel("最后成功 " + (item.lastSuccess ?? "从未"), color: .secondaryLabelColor))
                addCardContent(row, to: card)
                addCardContent(panelLabel(GLMRefreshFailureSummary.sanitized(item.error), color: .secondaryLabelColor), to: card)
                addToRoot(card, in: root)
            }
        } else if s.showingCardSettings {
            if keptEditor == nil {
                let editor = makeCardSettingsEditor(s)
                cardSettingsEditor = editor
                addToRoot(editor, in: root)
            }
        } else {
            cardSettingsEditor = nil
            // 发现新版本时显示更新入口。说明和安装进度在原位置替换它。
            if s.updateProgressActive { addToRoot(UpdateProgressRowView(), in: root) }
            else if let confirmation = s.updateConfirmation {
                if banner == nil {
                    addToRoot(makeUpdateConfirmation(tag: confirmation.tag, notes: confirmation.notes, width: panelContentWidth - 32), in: root)
                }
            } else if s.updateButtonVisible {
                let update = panelButton("⬆ 新版本可用，点击更新", #selector(onUpdateApp), prominent: true)
                update.identifier = .init("GLMRole.update.available")
                update.setAccessibilityLabel("新版本可用，点击查看更新说明")
                addToRoot(update, in: root)
            }

            // 连接恢复（自动连接恢复特性）：统一判定授权/不可用并给出单一「修复连接」入口
            if s.recoveryAction != .none {
                let instruction = s.recoveryAction == .unlock
                    ? "钥匙串暂不可用，正在自动重试。可点「修复连接」授权。"
                    : "连接暂不可用，将自动重试。也可手动修复。"
                addToRoot(panelLabel(instruction, color: .systemOrange), in: root)
                let repair = panelButton("修复连接", #selector(onRepairConnection), prominent: true)
                repair.identifier = NSUserInterfaceItemIdentifier("GLMRole.repair")
                addToRoot(repair, in: root)
            }
            // 按当前页面的实际顺序安装卡片，明细和经典版允许全部隐藏。
            if s.continuousBody, !root.arrangedSubviews.isEmpty {
                root.edgeInsets.top = 10
                for banner in root.arrangedSubviews { root.setCustomSpacing(9, after: banner) }
            }
            let builtCards = s.displayedCards.map { makeCard($0, s) }
            if builtCards.isEmpty {
                let emptyCard = GLMPanelCard()
                emptyCard.identifier = NSUserInterfaceItemIdentifier("GLMPanelEmptyState")
                addToRoot(emptyCard, in: root)
                addCardContent(panelLabel("卡片已全部隐藏，可通过右上角 ⚙ 设置菜单恢复。", color: .secondaryLabelColor), to: emptyCard)
                addCardContent(panelButton("恢复默认卡片布局", #selector(restoreDefaultPanelLayout)), to: emptyCard)
            } else {
                for card in builtCards { addToRoot(card, in: root) }
            }
        }
        let header = makePanelHeader(s)
        let scroll = panelScroll
        activeScroll = scroll
        let footer = makePanelFooter(s)
        if !panelConfigured {
            let container = GLMPanelRootView(); container.translatesAutoresizingMaskIntoConstraints = false
            // preferredContentSize 是期望值。让内部文案在同一个视口里排版，防止弹层反向跟着文字变宽。
            container.widthAnchor.constraint(equalToConstant: panelContentWidth).isActive = true
            // ⌘Q 兜底接线（底栏退出按钮已移除）：preview/自检共用该容器，行为一致
            container.quitHandler = { [weak self] in self?.onQuit() }
            container.appearanceChangeHandler = { [weak self] in
                DispatchQueue.main.async { self?.applyBackgroundStyle() }
            }
            container.wantsLayer = true
            container.layer?.cornerRadius = 16
            container.layer?.masksToBounds = true
            panelEffect.frame = container.bounds
            panelEffect.autoresizingMask = [.width, .height]
            panelEffect.material = .popover
            panelEffect.blendingMode = .behindWindow
            panelEffect.state = .active
            container.addSubview(panelEffect)
            panelBackground.frame = container.bounds
            panelBackground.autoresizingMask = [.width, .height]
            panelBackground.wantsLayer = true
            container.addSubview(panelBackground)
            panelMaterialVeil.frame = container.bounds
            panelMaterialVeil.autoresizingMask = [.width, .height]
            container.addSubview(panelMaterialVeil)
            applyBackgroundStyle()
            let headerLine = panelSeparator(); let footerLine = panelSeparator()
            headerRule = headerLine
            flowHeaderBackdrop.translatesAutoresizingMaskIntoConstraints = false
            flowHeaderBackdrop.setAccessibilityElement(false)
            container.addSubview(flowHeaderBackdrop)
            for v in [panelHeaderSlot, headerLine, scroll, footerLine, panelFooterSlot] { v.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(v) }
            scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            // 固定 overlay 滚动条：legacy 滚动条样式下出现/消失会让文档宽度抖动（370↔362），
            // 引发 Popover 重新定位 ±1pt 漂移（面板高度随每日用量增加后更常越过滚动阈值）
            scroll.scrollerStyle = .overlay
            scroll.documentView = root
            let clip = scroll.contentView
            // 与文档共用裁剪坐标，随原生弹性回弹。向首卡背后多铺 1pt，覆盖像素取整误差。
            clip.addSubview(flowPullBackground, positioned: .below, relativeTo: root)
            NSLayoutConstraint.activate([
                flowHeaderBackdrop.topAnchor.constraint(equalTo: container.topAnchor),
                flowHeaderBackdrop.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                flowHeaderBackdrop.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                flowHeaderBackdrop.bottomAnchor.constraint(equalTo: scroll.topAnchor),
                root.topAnchor.constraint(equalTo: clip.topAnchor),
                root.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
                root.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
                flowPullBackground.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                flowPullBackground.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                flowPullBackground.bottomAnchor.constraint(equalTo: root.topAnchor, constant: 1),
                flowPullBackground.heightAnchor.constraint(equalTo: clip.heightAnchor, constant: 1),
                panelHeaderSlot.topAnchor.constraint(equalTo: container.topAnchor, constant: 12), panelHeaderSlot.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), panelHeaderSlot.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                headerLine.topAnchor.constraint(equalTo: panelHeaderSlot.bottomAnchor, constant: 12), headerLine.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), headerLine.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                scroll.topAnchor.constraint(equalTo: headerLine.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                footerLine.topAnchor.constraint(equalTo: scroll.bottomAnchor), footerLine.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), footerLine.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                panelFooterSlot.topAnchor.constraint(equalTo: footerLine.bottomAnchor, constant: 8), panelFooterSlot.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16), panelFooterSlot.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16), panelFooterSlot.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)])
            panelController.view = container
            if !preview || previewPopover { popover.contentViewController = panelController }
            panelConfigured = true
        }
        flowPullBackground.isHidden = (root.arrangedSubviews.first as? GLMPanelCard)?.flow?.kind != .quota
        updateFlowSurface(s)
        panelInstall(header, in: panelHeaderSlot)
        panelInstall(footer, in: panelFooterSlot)
        if !s.isSecondaryPage { wirePanelFocusChain(s) }
        root.layoutSubtreeIfNeeded(); footer.layoutSubtreeIfNeeded()
        finishPanelLayout(position: savedPosition, reason: "rebuild")
        if restoreHistoryFocus, let canvas = historyCanvasForFocus {
            canvas.window?.makeFirstResponder(canvas)
        }
        restorePanelFocus(savedFocus)
        // 快照基准与计数器：树与快照在此对齐（面板关闭期间的变化由 rebuildPanel/togglePanel 补建）
        lastPanelSnapshot = s
        panelDirty = false
        panelRebuildCount += 1
        for view in panelRoot.arrangedSubviews {
            guard let raw = view.identifier?.rawValue, raw.hasPrefix("GLMPanelCard."),
                  let id = GLMPanelCardID(rawValue: String(raw.dropFirst("GLMPanelCard.".count))) else { continue }
            panelCardRefreshCounts[id, default: 0] += 1
        }
        reflow?.apply(self, s)
        tracePopover("rebuild")
        }
    }

    private func makeCardSettingsEditor(_ s: GLMPanelSnapshot) -> GLMCardSettingsView {
        GLMCardSettingsView(layout: s.layout, design: s.design, onChange: { [weak self] editor in
            guard let self, self.showingCardSettings, self.cardSettingsEditor === editor else { return }
            let updated = editor.layout
            self.panelLayout = updated
            self.lastPanelSnapshot?.layout = updated
            self.lastPanelSnapshot?.structure.tokenExpanded = updated.expandedSections.contains(.usage)
            self.lastPanelSnapshot?.structure.dailyExpanded = updated.expandedSections.contains(.daily)
            self.lastPanelSnapshot?.structure.historyExpanded = updated.expandedSections.contains(.history)
            self.persistPanelLayout()
        }, onDone: { [weak self] editor in
            guard let self, self.showingCardSettings, self.cardSettingsEditor === editor else { return }
            self.finishCardSettings()
        })
    }

    /// L2 逐卡增量：无结构变化时只替换内容子快照变化的卡（保留卡片容器与未变卡）、
    /// 头/底按需原位重建；随后统一重算高度并恢复滚动位置与焦点。结构变化仍整棵重算。
    func applyPanelSnapshot(_ new: GLMPanelSnapshot, opening: Bool = false) {
        GLMPanelUI.$material.withValue(new.material) {
        guard let old = lastPanelSnapshot, !old.containsStructuralChange(to: new) else {
            buildPanel(with: new)
            return
        }
        // 挂窗时由 openPanel 统一恢复阅读位置，材质校正不触发过渡或二次滚动。
        let reflow = opening ? nil : GLMFlowReflow(self, to: new)
        let savedPosition = opening ? nil : positionForLayout(next: new)
        let savedFocus = capturePanelFocus()
        var changed = false
        if old.material != new.material { updateFlowSurface(new) }
        for id in GLMPanelCardID.allCases where old.cardDiffers(from: new, id: id) {
            if replacePanelCard(id, with: new) { changed = true }
        }
        if old.material != new.material || old.planTier != new.planTier || old.planPillTooltip != new.planPillTooltip ||
            old.accountEmail != new.accountEmail || old.accountEmailIsZCode != new.accountEmailIsZCode
            || (new.isFlow && (old.quota.subscriptionLine != new.quota.subscriptionLine
                    || old.updateAvailable != new.updateAvailable)) {
            panelInstall(makePanelHeader(new), in: panelHeaderSlot)
            changed = true
        }
        // 底栏：消息行/更新时间/在飞位/主额度失败行任一变化即原位重建。
        if old.material != new.material || old.updateMessage != new.updateMessage
            || old.quotaLastOKText != new.quotaLastOKText || old.refreshInFlight != new.refreshInFlight
            || old.refreshBusy != new.refreshBusy || old.refreshReceipt != new.refreshReceipt
            || old.staticBusyIndicator != new.staticBusyIndicator
            || old.flowFailure != new.flowFailure
            || old.failureSummary != new.failureSummary || old.quotaFailure != new.quotaFailure
            || (!new.isFlow && old.updateAvailable != new.updateAvailable) {
            panelInstall(makePanelFooter(new), in: panelFooterSlot)
            changed = true
        }
        lastPanelSnapshot = new
        panelDirty = false
        guard changed else { return }
        if !new.isSecondaryPage { wirePanelFocusChain(new) }
        restorePanelFocus(savedFocus)
        finishPanelLayout(position: savedPosition, reason: "update")
        reflow?.apply(self, new)
        }
    }

    /// 原位替换单张卡：同位置插入新卡、解除旧卡对 root 的宽度约束；返回是否发生替换。
    @discardableResult
    private func replacePanelCard(_ id: GLMPanelCardID, with s: GLMPanelSnapshot) -> Bool {
        guard let index = panelRoot.arrangedSubviews.firstIndex(where: { $0.identifier?.rawValue == "GLMPanelCard.\(id.rawValue)" }),
              let oldCard = panelRoot.arrangedSubviews[index] as? GLMPanelCard else { return false }
        let newCard = makeCard(id, s)
        for constraint in panelRoot.constraints
        where (constraint.firstItem as? NSView) === oldCard || (constraint.secondItem as? NSView) === oldCard {
            constraint.isActive = false
        }
        panelRoot.removeArrangedSubview(oldCard)
        oldCard.removeFromSuperview()
        panelRoot.insertArrangedSubview(newCard, at: index)
        newCard.widthAnchor.constraint(equalTo: panelRoot.widthAnchor, constant: newCard.flow == nil ? -32 : 0).isActive = true
        panelCardRefreshCounts[id, default: 0] += 1
        return true
    }

    private func makeCard(_ id: GLMPanelCardID, _ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card: GLMPanelCard
        switch id {
        case .quota: card = s.isFlow ? makeFlowQuota(s) : makeQuotaCard(s)
        case .peak: card = s.isFlow ? makeFlowPeak(s) : makePeakCard(s)
        case .resetCards: card = makeResetCardsCard(s)
        case .usage: card = makeUsageCard(s)
        case .daily: card = s.isFlow ? makeFlowDaily(s) : makeDailyCard(s)
        case .history: card = makeHistoryCard(s)
        case .mcp: card = makeMCPCard(s)
        case .speed, .cache: card = makeStatsCard(id, s)
        }
        card.identifier = NSUserInterfaceItemIdentifier("GLMPanelCard.\(id.rawValue)")
        return card
    }

    /// 逐卡替换/重开面板后的焦点恢复：按稳定标识在新树中找回等价视图。
    /// 替换后旧视图 window == nil，必须在新树里找，而不是保存视图引用。
    private struct PanelFocus {
        let role: String
        let dailyKeyboardFocus: Bool
    }

    private func capturePanelFocus() -> PanelFocus? {
        guard let window = panelController.view.window else { return nil }
        var view = window.firstResponder as? NSView
        while let current = view {
            if let raw = current.identifier?.rawValue,
               Self.panelFocusStablePrefixes.contains(where: { raw.hasPrefix($0) }) {
                return PanelFocus(role: raw, dailyKeyboardFocus: (current as? GLMDailyChartCanvas)?.showsKeyboardFocus == true)
            }
            view = current.superview
        }
        return nil
    }

    private func restorePanelFocus(_ focus: PanelFocus?) {
        guard let focus, let window = panelController.view.window,
              let target = findPanelView(panelController.view, identifier: focus.role) else { return }
        if window.firstResponder !== target { window.makeFirstResponder(target) }
        if window.firstResponder === target, let canvas = target as? GLMDailyChartCanvas {
            canvas.showsKeyboardFocus = focus.dailyKeyboardFocus
        }
    }

    func findPanelView(_ root: NSView, identifier raw: String) -> NSView? {
        if root.identifier?.rawValue == raw { return root }
        for child in root.subviews { if let found = findPanelView(child, identifier: raw) { return found } }
        return nil
    }

    func panelCardView(_ id: GLMPanelCardID) -> GLMPanelCard? {
        panelRoot.arrangedSubviews.first { $0.identifier?.rawValue == "GLMPanelCard.\(id.rawValue)" } as? GLMPanelCard
    }

    /// 动态 key view 链：按当前页面显示顺序在视图树中定位「板块标题 → 柱图」
    /// 并按可见顺序显式连接（逐卡替换后同样调用，链里不留旧视图）。
    private func wirePanelFocusChain(_ s: GLMPanelSnapshot) {
        // 先让 AppKit 把新装入的标题等控件接回 Tab 顺序，再按卡片布局连接自定义控件。
        panelController.view.window?.recalculateKeyViewLoop()
        var chain: [NSView] = []
        for id in s.displayedCards {
            guard let card = panelCardView(id) else { continue }
            switch id {
            case .quota:
                for role in ["fiveHour", "sevenDay"] {
                    if let bar = findPanelView(card, identifier: "GLMRole.quota.\(role)"), bar.acceptsFirstResponder {
                        chain.append(bar)
                    }
                }
            case .usage:
                if let toggle = findPanelView(card, identifier: "GLMRole.usage.section") { chain.append(toggle) }
                if s.isFlow {
                    for i in 0..<3 {
                        if let button = findPanelView(card, identifier: "GLMRole.usage.window.\(i)") as? NSButton,
                           button.isEnabled { chain.append(button) }
                    }
                }
            case .daily:
                if let toggle = findPanelView(card, identifier: "GLMRole.daily.toggle") { chain.append(toggle) }
                if let canvas = findPanelView(card, identifier: "GLMRole.daily.canvas") {
                    chain.append(canvas)
                    if let range = findPanelView(card, identifier: "GLMRole.daily.range") { chain.append(range) }
                    if let exit = findPanelView(card, identifier: "GLMRole.daily.exitComparison") { chain.append(exit) }
                }
            case .history:
                if let toggle = findPanelView(card, identifier: "GLMRole.history.section") { chain.append(toggle) }
                if s.isFlow && s.structure.historyExpanded {
                    for role in ["older", "latest", "newer", "earlier"] {
                        if let control = findPanelView(card, identifier: "GLMRole.history." + role) as? NSButton,
                           control.isEnabled { chain.append(control) }
                    }
                }
                if s.structure.historyExpanded, let canvas = findPanelView(card, identifier: "GLMRole.history.canvas") { chain.append(canvas) }
            case .mcp:
                if let toggle = findPanelView(card, identifier: "GLMRole.mcp.section") { chain.append(toggle) }
            case .speed, .cache:
                let prefix = id == .speed ? "Speed" : "Cache"
                if let toggle = findPanelView(card, identifier: prefix + "Collapse") { chain.append(toggle) }
                for period in GLMLocalModelStats.Period.allCases {
                    if let button = findPanelView(card, identifier: "\(prefix)Period.\(period.rawValue)") {
                        chain.append(button)
                    }
                }
            case .resetCards:
                for role in ["GLMRole.reset.toggle", "GLMRole.reset.use"] {
                    if let control = findPanelView(card, identifier: role) as? NSButton, control.isEnabled {
                        chain.append(control)
                    }
                }
            case .peak:
                if let toggle = findPanelView(card, identifier: "GLMRole.peak.toggle") { chain.append(toggle) }
            }
        }
        for (current, next) in zip(chain, chain.dropFirst()) {
            current.nextKeyView = next
        }
    }

    /// 进入设置/失败详情时单独记住主页，返回时按卡片身份定位，避免短页面把偏移压到顶部。
    private func positionForLayout(next: GLMPanelSnapshot) -> GLMPanelReadingPosition? {
        guard panelDisplayed, let previous = lastPanelSnapshot else { return nil }
        if previous.design != next.design {
            return savedPanelReadingPosition ?? GLMPanelReadingPosition(cardID: nil, distance: 0, scrollY: 0)
        }
        let readingOtherPage = previous.isSecondaryPage || previous.updateConfirmation != nil
        let enteringOtherPage = next.isSecondaryPage || next.updateConfirmation != nil
        if readingOtherPage && !enteringOtherPage {
            defer { returnReadingPosition = nil }
            return returnReadingPosition
        }
        if previous.updateConfirmation != nil, next.updateConfirmation != nil,
           let banner = panelRoot.arrangedSubviews.first,
           panelScroll.contentView.bounds.minY < GLMPanelReadingPosition.top(of: banner, in: panelRoot) + banner.frame.height {
            return GLMPanelReadingPosition(cardID: nil, distance: 0, scrollY: panelScroll.contentView.bounds.minY)
        }
        if !previous.isSecondaryPage, !next.isSecondaryPage, previous.flowSummary != next.flowSummary {
            return GLMPanelReadingPosition(cardID: nil, distance: 0, scrollY: 0)
        }
        let position = capturePanelReadingPosition()
        if !readingOtherPage && enteringOtherPage {
            returnReadingPosition = position
            return GLMPanelReadingPosition(cardID: nil, distance: 0, scrollY: 0)
        }
        return position
    }

    // 多屏时菜单栏图标的宿主窗口可以变化。弹层出现后以它实际所在的屏幕为准。
    private var panelScreenHeight: CGFloat {
        let shownScreen = popover.isShown ? panelController.view.window?.screen : nil
        return (shownScreen ?? statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
    }

    // 关闭期间可能换了屏幕，即使数据快照相同也需在恢复阅读位置前重新应用高度上限。
    func syncShownPanelHeight() {
        guard panelLayoutScreenHeight != panelScreenHeight else { return }
        finishPanelLayout(position: nil, reason: "screen")
    }

    /// 面板高度/Popover 尺寸/滚动位置/预览窗口的统一收尾（全量与逐卡路径共用）。
    /// 量化为偶数点：Popover 顶部锚定状态栏，高度奇偶变化会让 AppKit 重新取整 ±1pt。
    private func finishPanelLayout(position: GLMPanelReadingPosition?, reason: String) {
        let root = panelScroll.documentView ?? panelRoot
        root.layoutSubtreeIfNeeded()
        panelFooterSlot.subviews.first?.layoutSubtreeIfNeeded()
        let maxHeight = panelScreenHeight
        panelLayoutScreenHeight = maxHeight
        // --preview-screenshot（预览窗口）不受屏幕高度截断：离线预览矩阵需完整渲染
        // scroll 以下的底部卡片（额度周期回顾/MCP）；窗口可超屏，离屏缓存渲染不受影响。
        let screenshotFull = preview && CommandLine.arguments.contains("--preview-screenshot") && !previewPopover
        let footerHeight = panelFooterSlot.subviews.first?.fittingSize.height ?? 0
        let flow = panelDesign == .flow
        // 流光页眉高度随账号行而变。加上页眉 12+12、页脚 8+12 和两条 1pt 分隔线。
        let chrome = flow ? panelHeaderSlot.fittingSize.height + 46 : 78
        let contentHeight = root.fittingSize.height + footerHeight + chrome
        let fullHeight = flow ? contentHeight : max(250, contentHeight)
        let rawHeight = screenshotFull ? fullHeight : min(maxHeight * 0.85, fullHeight)
        let height = (rawHeight / 2).rounded(flow && rawHeight == fullHeight ? .up : .down) * 2
        let desiredSize = NSSize(width: panelContentWidth, height: height)
        // 展开/收起明细时也更新已打开的 Popover；超过最大高度后仍由 scroll view 承接。
        panelController.preferredContentSize = desiredSize
        if !preview || previewPopover {
            popover.contentSize = desiredSize
            panelController.view.layoutSubtreeIfNeeded()
        }
        if preview && !previewPopover {
            if previewWindow == nil {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: panelContentWidth, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.title = "GLM 用量 · 假数据预览"; window.isReleasedWhenClosed = false; previewWindow = window
                window.contentViewController = panelController
            }
            let top = previewWindow?.frame.maxY
            previewWindow?.setContentSize(desiredSize)
            if showcase, let top, let window = previewWindow, window.isVisible {
                window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
            }
        }
        layoutGeneration &+= 1
        if let position {
            let generation = layoutGeneration
            panelController.view.layoutSubtreeIfNeeded()
            restorePanelReadingPosition(position)
            // Popover 下一轮才可能完成尺寸调整。较新的布局或用户主动滚动优先。
            let restoredY = panelScroll.contentView.bounds.minY
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation, self.panelDisplayed,
                      abs(self.panelScroll.contentView.bounds.minY - restoredY) < 1 else { return }
                self.restorePanelReadingPosition(position)
            }
        }
        tracePopover(reason)
    }

    // MARK: 组装公共件

    /// root（文档栈）安装：加入排列并约束与内容等宽。
    private func addToRoot(_ view: NSView, in root: NSStackView) {
        root.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: root.widthAnchor, constant: (view as? GLMPanelCard)?.flow == nil ? -32 : 0).isActive = true
    }

    /// 头/底槽位安装：整体替换槽内视图并四边钉住。
    private func panelInstall(_ view: NSView, in slot: NSView) {
        for old in slot.subviews { old.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false; slot.addSubview(view)
        NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: slot.topAnchor), view.bottomAnchor.constraint(equalTo: slot.bottomAnchor), view.leadingAnchor.constraint(equalTo: slot.leadingAnchor), view.trailingAnchor.constraint(equalTo: slot.trailingAnchor)])
    }

    func addCardContent(_ v: NSView, to card: GLMPanelCard) {
        card.content.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: card.content.widthAnchor).isActive = true
    }

    func panelLabel(_ text: String, size: CGFloat = 11, bold: Bool = false, color: NSColor = .labelColor) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text); f.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular); f.textColor = GLMPanelUI.material.foreground(color)
        f.lineBreakMode = .byWordWrapping; f.maximumNumberOfLines = 0; return f
    }

    func panelRow() -> NSStackView { let r = NSStackView(); r.orientation = .horizontal; r.alignment = .centerY; r.spacing = 4; return r }

    func panelSpacer() -> NSView {
        let v = NSView(); v.setContentHuggingPriority(.init(1), for: .horizontal); v.setContentCompressionResistancePriority(.init(1), for: .horizontal); return v
    }

    func panelSymbol(_ name: String, color: NSColor = .secondaryLabelColor) -> NSImageView {
        let v = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()); v.contentTintColor = GLMPanelUI.material.foreground(color)
        v.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular); v.setContentHuggingPriority(.required, for: .horizontal); return v
    }

    func panelDisclosure(expanded: Bool, color: NSColor = .secondaryLabelColor) -> NSImageView {
        let arrow = NSImageView(image: NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil) ?? NSImage())
        arrow.identifier = .init("GLMFlowDisclosure")
        arrow.contentTintColor = GLMPanelUI.material.foreground(color)
        arrow.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        arrow.widthAnchor.constraint(equalToConstant: 14).isActive = true
        arrow.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return arrow
    }

    private func panelSeparator() -> NSBox { let line = NSBox(); line.boxType = .separator; line.heightAnchor.constraint(equalToConstant: 1).isActive = true; return line }

    func panelButton(_ title: String, _ action: Selector, prominent: Bool = false) -> GLMPanelAction {
        let b = GLMPanelAction(title: title, target: self, action: action); b.isBordered = false; b.focusRingType = .default; b.wantsLayer = true; b.layer?.cornerRadius = 6; b.prominent = prominent
        b.alignment = .center
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            // 主按钮两种外观均为深绿色底，文字也应保持同一高对比色。
            .foregroundColor: prominent ? NSColor.white : GLMPanelUI.material.foreground(.labelColor),
            .font: NSFont.systemFont(ofSize: 12, weight: prominent ? .semibold : .regular)
        ])
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: prominent ? 30 : 26).isActive = true
        return b
    }

    /// 整行共用一个按钮，摘要随标题一起响应点击。独立的筛选或用卡操作放在按钮之外。
    private func panelSection(_ title: String, icon: String, expanded: Bool, action: Selector,
                              identifier: String, summary: GLMPanelSnapshot.SectionSummary? = nil,
                              flow: Bool = false, graphic: GLMFlowPreview? = nil) -> NSView {
        let header = panelRow()
        header.spacing = 6
        if !flow || icon == "ticket" { header.addArrangedSubview(panelSymbol(icon)) }
        let name = panelLabel(title, size: flow ? 12.5 : 12, bold: true,
                              color: flow && expanded ? GLMFlowPalette.ink : .labelColor)
        name.maximumNumberOfLines = 1
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        header.addArrangedSubview(name)
        header.addArrangedSubview(panelSpacer())
        let visibleSummary = expanded ? nil : summary
        if let visibleSummary {
            if flow, let graphic { header.addArrangedSubview(GLMFlowSummaryView(graphic)) }
            func field(_ text: String, flexible: Bool = false) -> NSTextField {
                let label = panelLabel(text, size: flow ? 11.5 : 11, color: .secondaryLabelColor)
                label.maximumNumberOfLines = 1
                label.lineBreakMode = flexible ? .byTruncatingMiddle : .byTruncatingTail
                label.alignment = .right
                label.setContentCompressionResistancePriority(flexible ? .defaultLow : .defaultHigh, for: .horizontal)
                if flow, icon == "ticket" {
                    label.font = .systemFont(ofSize: panelContentWidth < 320 ? 10.5 : 11.5)
                    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                }
                return label
            }
            switch visibleSummary {
            case .text(let text):
                header.addArrangedSubview(field(text))
            case let .speed(period, model, value):
                let reading = panelRow()
                reading.addArrangedSubview(field(period + " ·"))
                reading.addArrangedSubview(field(model, flexible: true))
                reading.addArrangedSubview(field(value))
                header.addArrangedSubview(reading)
            }
        }
        header.addArrangedSubview(panelDisclosure(expanded: expanded))
        let item = GLMPanelAction(title: "", target: self, action: action)
        item.isBordered = false; item.wantsLayer = true; item.layer?.cornerRadius = 6
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        let actionTitle = (expanded ? "收起" : "展开") + title
        item.setAccessibilityLabel(actionTitle)
        item.setAccessibilityExpanded(expanded)
        if let visibleSummary {
            item.setAccessibilityValue(visibleSummary.description)
            if !flow || graphic != nil || visibleSummary.description.count > 18 {
                item.toolTip = actionTitle + " · " + visibleSummary.description
            }
        } else if !flow {
            item.toolTip = actionTitle
        }
        header.translatesAutoresizingMaskIntoConstraints = false; item.addSubview(header)
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: item.leadingAnchor), header.trailingAnchor.constraint(equalTo: item.trailingAnchor), header.centerYAnchor.constraint(equalTo: item.centerYAnchor)])
        item.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return item
    }

    // MARK: 逐卡组装（一律从快照渲染）

    private func makeQuotaCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        card.content.spacing = 6
        func headingRow() -> NSStackView {
            let row = panelRow()
            row.spacing = 6
            row.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return row
        }
        let quotaHead = headingRow()
        quotaHead.addArrangedSubview(panelSymbol("stopwatch"))
        quotaHead.addArrangedSubview(panelLabel(GLMPanelCardID.quota.title, size: 12, bold: true))
        quotaHead.addArrangedSubview(panelSpacer())
        if s.quota.fiveHour.pacePermille != nil || s.quota.week.pacePermille != nil {
            let legend = panelLabel("│ 匀速参考", size: 10, color: .secondaryLabelColor)
            legend.toolTip = "竖线表示按时间匀速使用时应剩的额度；悬停或 Tab 聚焦进度条查看折算时长与进度差"
            quotaHead.addArrangedSubview(legend)
        }
        addCardContent(quotaHead, to: card)

        func quota(_ name: String, _ w: GLMPanelSnapshot.QuotaCard.Window) {
            let role = w.kind == .fiveHour ? "fiveHour" : "sevenDay"
            let progress = GLMQuotaBar(name: name, window: w)
            progress.identifier = NSUserInterfaceItemIdentifier("GLMRole.quota.\(role)")
            let group = GLMQuotaInteractionStack(progress: progress)
            func addToGroup(_ view: NSView) {
                group.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
            }

            let heading = headingRow()
            let title = panelLabel(name, size: 12, bold: true)
            title.setContentCompressionResistancePriority(.required, for: .horizontal)
            title.widthAnchor.constraint(equalToConstant: 38).isActive = true
            heading.addArrangedSubview(title)
            let ratio: Double? = w.bandPercent >= 0 ? Double(w.bandPercent) / 100 : nil
            let color: NSColor = w.muted ? .secondaryLabelColor : GLMRemainingColor.color(ratio)
            let pct = panelLabel(w.percentText, color: color)
            pct.identifier = NSUserInterfaceItemIdentifier("GLMRole.quota.\(role).percent")
            pct.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            pct.alignment = .right
            pct.maximumNumberOfLines = 1
            pct.widthAnchor.constraint(equalToConstant: 46).isActive = true
            if w.emphasized {
                pct.drawsBackground = true
                pct.backgroundColor = GLMPeakTint.accent.withAlphaComponent(0.2)
                pct.wantsLayer = true
                pct.layer?.cornerRadius = 4
                pct.layer?.masksToBounds = true
                pct.setAccessibilityLabel("\(name)剩余额度已更新，\(w.percentText)")
            }
            heading.addArrangedSubview(pct)
            heading.addArrangedSubview(panelSpacer())
            let approaching = w.resetPhase == .approaching
            let reset = panelLabel(w.resetText, size: panelContentWidth < 320 ? 11 : 12,
                                   color: approaching ? GLMPeakTint.accent : .secondaryLabelColor)
            reset.identifier = NSUserInterfaceItemIdentifier("GLMRole.quota.\(role).reset")
            reset.font = .monospacedDigitSystemFont(ofSize: panelContentWidth < 320 ? 11 : 12, weight: approaching ? .semibold : .regular)
            reset.alignment = .right
            reset.lineBreakMode = .byTruncatingTail
            reset.maximumNumberOfLines = 1
            reset.toolTip = w.resetOriginalText ?? w.resetText
            reset.setAccessibilityLabel(w.resetText)
            heading.addArrangedSubview(reset)
            addToGroup(heading)
            addToGroup(progress)
            // 匀速折算占用积分行，重置时间始终可见。两态共用相同的字体、行高和位置。
            let normal = w.remainingLine ?? "暂无数据"
            let balance = panelLabel(normal, color: .secondaryLabelColor)
            balance.identifier = NSUserInterfaceItemIdentifier("GLMRole.quota.\(role).balance")
            balance.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            balance.maximumNumberOfLines = 1
            balance.lineBreakMode = .byTruncatingTail
            balance.toolTip = normal
            addToGroup(balance)
            if let detail = w.interactionDetail {
                let normalColor = balance.textColor
                let detailColor = GLMPanelUI.material.foreground(w.detailColor)
                progress.onInteraction = { [weak balance] active in
                    let text = active ? detail : normal
                    GLMFlowMotion.enter(balance, y: 2, duration: GLMFlowMotion.quick)
                    balance?.stringValue = text
                    balance?.textColor = active ? detailColor : normalColor
                    balance?.setAccessibilityLabel(text)
                }
            }
            if let warning = w.persistentPaceWarning {
                let label = panelLabel(warning, size: 11, bold: true, color: GLMRemainingColor.color(0.1))
                label.identifier = NSUserInterfaceItemIdentifier("GLMRole.quota.\(role).paceWarning")
                label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
                label.toolTip = warning
                addToGroup(label)
            }
            if let line = w.lastOKLine { addToGroup(panelLabel(line, color: .secondaryLabelColor)) }
            else if let line = w.errorLine { addToGroup(panelLabel(line, color: .systemRed)) }
            if let line = w.warningLine { addToGroup(panelLabel(line, color: .systemOrange)) }
            if let line = w.staleLine { addToGroup(panelLabel(line, color: .systemOrange)) }
            addCardContent(group, to: card)
        }
        quota("5 小时", s.quota.fiveHour)
        quota("7 天", s.quota.week)
        if s.quota.subscriptionLine != nil || s.quota.subscriptionErrorLine != nil || s.quota.subscriptionStaleLine != nil {
            addCardContent(panelSeparator(), to: card)
        }
        if let line = s.quota.subscriptionLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
        if let line = s.quota.subscriptionErrorLine { addCardContent(panelLabel(line, color: .systemRed), to: card) }
        else if let line = s.quota.subscriptionStaleLine { addCardContent(panelLabel(line, color: .systemOrange), to: card) }
        return card
    }

    private func makePeakCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = GLMPanelCard()
        let p = s.peak
        let row = panelRow()
        row.spacing = 6
        row.addArrangedSubview(panelSymbol("clock"))
        let state = panelLabel("\(p.badge) · \(p.discount)", size: 12, bold: true,
                               color: p.isPeak ? GLMPeakTint.warm : GLMPeakTint.accent)
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(state)
        row.addArrangedSubview(panelSpacer())
        let next = panelLabel(p.nextTime + (p.isPeak ? " 起享 5 折" : " 恢复原价"), color: .secondaryLabelColor)
        next.alignment = .right
        next.toolTip = "北京时间 · \(p.nextLabel) \(p.nextTime)"
        next.setAccessibilityLabel(next.toolTip)
        row.addArrangedSubview(next)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        addCardContent(row, to: card)
        return card
    }

    private func makeResetCardsCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.resetCards)
        let model = s.resetCards
        let head = panelRow()
        head.spacing = 6
        head.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let compact = s.isFlow && model.canExpand && !model.expanded && model.summary != nil
        if compact, let summary = model.summary {
            let toggle = panelSection("重置卡", icon: "ticket", expanded: false, action: #selector(toggleResetDetails),
                                      identifier: "GLMRole.reset.toggle", summary: .text(summary.name), flow: true)
            toggle.toolTip = [summary.name, summary.detail, "展开查看到期时间及使用入口"].filter { !$0.isEmpty }.joined(separator: " · ")
            toggle.setAccessibilityValue(toggle.toolTip)
            head.addArrangedSubview(toggle)
            toggle.widthAnchor.constraint(equalTo: head.widthAnchor).isActive = true
        } else if model.canExpand {
            // 标题与使用分开命中，展开明细不会进入用卡流程。
            let title = model.countText.map { "重置卡 · \($0)" } ?? "重置卡"
            let toggle = panelSection(title, icon: "ticket", expanded: model.expanded,
                                      action: #selector(toggleResetDetails), identifier: "GLMRole.reset.toggle", flow: s.isFlow)
            toggle.setContentHuggingPriority(.defaultLow, for: .horizontal)
            head.addArrangedSubview(toggle)
            toggle.widthAnchor.constraint(equalTo: head.widthAnchor, constant: -92).isActive = true
            let use = GLMPanelAction(title: "使用重置卡", target: self, action: #selector(onResetCardIcon(_:)))
            use.identifier = NSUserInterfaceItemIdentifier("GLMRole.reset.use")
            use.isBordered = false
            use.alignment = .center
            use.focusRingType = .default
            use.wantsLayer = true
            use.layer?.cornerRadius = 6
            use.subtleBackground = model.useButtonEnabled
            use.pillNeutral = !model.useButtonEnabled
            use.font = .systemFont(ofSize: 12, weight: .medium)
            use.contentTintColor = GLMPanelUI.material.foreground(model.useButtonEnabled ? GLMPeakTint.accent : .secondaryLabelColor)
            use.widthAnchor.constraint(equalToConstant: 86).isActive = true
            use.heightAnchor.constraint(equalToConstant: 24).isActive = true
            use.isEnabled = model.useButtonEnabled
            use.toolTip = model.useButtonDisabledReason ?? "使用一张重置卡，立即重置对应额度窗口"
            use.setAccessibilityLabel(model.useButtonDisabledReason ?? "使用重置卡")
            head.addArrangedSubview(use)
        } else {
            head.addArrangedSubview(panelSymbol("ticket"))
            head.addArrangedSubview(panelLabel("重置卡", size: 12, bold: true))
            head.addArrangedSubview(panelSpacer())
            if let empty = model.emptyText {
                head.addArrangedSubview(panelLabel(empty, color: .secondaryLabelColor))
            }
        }
        addCardContent(head, to: card)

        if let guidance = model.loginGuidance {
            addCardContent(panelLabel(guidance, color: .secondaryLabelColor), to: card)
        }
        func addRow(_ row: GLMPanelSnapshot.ResetCardsCard.Row, summary: Bool) {
            let name = panelLabel(row.name, color: .secondaryLabelColor)
            let normal: NSColor = summary || row.old ? .secondaryLabelColor : .labelColor
            let tint: NSColor = row.urgent && !summary ? GLMRemainingColor.color(0.1) : (row.warning ? GLMPeakTint.warm : normal)
            let detail = panelLabel(row.detail, bold: row.warning, color: tint)
            detail.alignment = .right
            detail.toolTip = row.detail
            let available = panelContentWidth - (s.isFlow ? 2 * GLMFlowPalette.inset : 32 + 2 * GLMPanelCard.contentInset)
            // 长卡种名和临期倒计时在窄面板内分行，不能截掉到期时间。
            if row.detail.isEmpty || name.attributedStringValue.size().width + detail.attributedStringValue.size().width + 8 > available {
                addCardContent(name, to: card)
                if !row.detail.isEmpty { addCardContent(detail, to: card) }
            } else {
                let line = panelRow()
                line.addArrangedSubview(name)
                line.addArrangedSubview(panelSpacer())
                line.addArrangedSubview(detail)
                addCardContent(line, to: card)
            }
        }
        if let summary = model.summary, !compact { addRow(summary, summary: true) }
        for row in model.rows { addRow(row, summary: false) }
        for line in model.statusLines {
            let color: NSColor = s.failureSummary == nil ? GLMPeakTint.warm : .secondaryLabelColor
            addCardContent(panelLabel(line, color: color), to: card)
        }
        for line in model.errorLines { addCardContent(panelLabel(line, color: .systemRed), to: card) }
        return card
    }

    private func makeUsageCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.usage)
        card.content.spacing = 4
        let inner = panelContentWidth - 32
        let usageSection = panelSection("用量情况", icon: "square.stack.3d.up.fill",
                                        expanded: s.structure.tokenExpanded, action: #selector(toggleToken),
                                        identifier: "GLMRole.usage.section", summary: s.usage.summary, flow: s.isFlow)
        addCardContent(usageSection, to: card)
        guard s.structure.tokenExpanded else { return card }
        let windows: [(String, GLMPanelSnapshot.UsageCard.Window)] = [
            ("今日", s.usage.today), ("近 7 天", s.usage.sevenDays), ("近 30 天", s.usage.thirtyDays)]
        func tableCells(_ values: [String], header: Bool, modelDetail: Bool = false, outdated: Bool = false) -> NSStackView {
            let r = panelRow(); r.spacing = 4
            // 三列与两个间距填满卡片内容宽；展开指示仍保留在行首。
            let tableWidth = (s.isFlow ? panelContentWidth - 2 * GLMFlowPalette.inset
                                       : inner - GLMPanelCard.contentInset * 2) - 8
            // 明细行将调用次数列之前的空间更多留给模型名；Token 右边缘保持与汇总行对齐。
            let widths = modelDetail
                ? [tableWidth * 0.46, tableWidth * 0.20, tableWidth * 0.34]
                : [tableWidth * 0.32, tableWidth * 0.34, tableWidth * 0.34]
            for (index, text) in values.enumerated() {
                let subdued = header || modelDetail || outdated
                let flowSize: CGFloat = header || modelDetail ? 11 : (index == 1 ? 13 : 12)
                let f = panelLabel(text, size: s.isFlow ? flowSize : (header ? 10 : 11), bold: !subdued && index > 0,
                                   color: subdued ? .secondaryLabelColor : .labelColor)
                if index > 0 { f.alignment = .right }
                if modelDetail {
                    f.maximumNumberOfLines = 1
                    f.lineBreakMode = index == 0 ? .byTruncatingMiddle : .byTruncatingTail
                    if index == 0 { f.toolTip = text }
                    if index == 1 { f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular) }
                }
                if modelDetail && index == 0 {
                    let cell = panelRow(); cell.spacing = 0
                    cell.widthAnchor.constraint(equalToConstant: widths[index]).isActive = true
                    let indent = panelSpacer(); indent.widthAnchor.constraint(equalToConstant: 12).isActive = true
                    f.widthAnchor.constraint(equalToConstant: widths[index] - 12).isActive = true
                    cell.addArrangedSubview(indent); cell.addArrangedSubview(f); r.addArrangedSubview(cell)
                } else {
                    f.widthAnchor.constraint(equalToConstant: widths[index]).isActive = true
                    r.addArrangedSubview(f)
                }
            }
            return r
        }
        let tableHeader = tableCells(["周期", "Token", "调用次数"], header: true)
        addCardContent(tableHeader, to: card)
        // 参考 CodexUsage：普通汇总行紧凑排列，展开的明细组末留出间隔。
        var previous: NSView? = tableHeader
        var previousEndsGroup = false
        func tighten(after view: NSView?, gap: CGFloat) {
            if let view = view { card.content.setCustomSpacing(gap, after: view) }
        }
        for (index, window) in windows.enumerated() {
            let (name, stats) = window
            let models = stats.models
            let expanded = s.structure.modelExpandedWindows.contains(index)
            // 折叠指示符在行首（周期名前缀，CodexUsage 同款）；无明细不加
            let nameLabel = models.isEmpty ? name : (expanded ? "⌄ " : "› ") + name
            let outdated = s.usage.pendingLine != nil || stats.isOutdated
            let cells = tableCells([nameLabel, stats.totalTokensText, stats.totalCallsText], header: false, outdated: outdated)
            let item = GLMPanelAction(title: "", target: self, action: #selector(toggleModels(_:)))
            item.isBordered = false; item.wantsLayer = true; item.layer?.cornerRadius = 5; item.tag = index
            item.identifier = NSUserInterfaceItemIdentifier("GLMRole.usage.window.\(index)")
            item.isEnabled = !models.isEmpty
            item.setAccessibilityExpanded(expanded)
            if s.isFlow, expanded { item.flowTint = GLMFlowPalette.accent }
            let summary = "\(name)，Token \(stats.totalTokensText == "--" ? "暂无数据" : stats.totalTokensText)，调用 \(stats.totalCallsText == "--" ? "暂无数据" : stats.totalCallsText) 次"
            item.setAccessibilityLabel((outdated ? "未更新，" : "") + summary + (models.isEmpty ? "，无模型明细" : "，\(expanded ? "收起" : "展开")模型明细"))
            item.toolTip = stats.sourceDetail ?? (models.isEmpty ? "暂无模型明细" : (expanded ? "收起模型明细" : "展开模型明细"))
            item.setAccessibilityHelp(stats.sourceDetail)
            cells.translatesAutoresizingMaskIntoConstraints = false; item.addSubview(cells)
            NSLayoutConstraint.activate([cells.leadingAnchor.constraint(equalTo: item.leadingAnchor), cells.centerYAnchor.constraint(equalTo: item.centerYAnchor)])
            item.heightAnchor.constraint(equalToConstant: 23).isActive = true
            addCardContent(item, to: card)
            tighten(after: previous, gap: previous === tableHeader ? 3 : (previousEndsGroup ? 8 : 4))
            previous = item
            previousEndsGroup = false
            if expanded {
                for (modelIndex, model) in models.enumerated() {
                    let detail = tableCells([model.name, model.tokensText, ""], header: false, modelDetail: true)
                    detail.identifier = .init("GLMRole.usage.model.\(index).\(modelIndex)")
                    if s.isFlow, !outdated, let share = model.share, let column = detail.arrangedSubviews.last {
                        let meter = GLMFlowSummaryView(.meter(share))
                        meter.translatesAutoresizingMaskIntoConstraints = false
                        let caption = panelLabel("占 " + Fmt.pct(share), size: 10.5, color: GLMFlowPalette.ink)
                        caption.maximumNumberOfLines = 1
                        caption.translatesAutoresizingMaskIntoConstraints = false
                        column.toolTip = "占该周期 Token 的 " + Fmt.pct(share)
                        column.addSubview(meter)
                        column.addSubview(caption)
                        NSLayoutConstraint.activate([
                            meter.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 12),
                            meter.trailingAnchor.constraint(equalTo: caption.leadingAnchor, constant: -5),
                            caption.trailingAnchor.constraint(equalTo: column.trailingAnchor),
                            caption.centerYAnchor.constraint(equalTo: detail.centerYAnchor),
                            meter.centerYAnchor.constraint(equalTo: detail.centerYAnchor),
                            meter.heightAnchor.constraint(equalToConstant: 14)
                        ])
                        detail.setAccessibilityElement(true)
                        detail.setAccessibilityLabel(model.name + "，" + model.tokensText + " Token，" + (column.toolTip ?? ""))
                    }
                    detail.heightAnchor.constraint(equalToConstant: 20).isActive = true
                    addCardContent(detail, to: card)
                    tighten(after: previous, gap: 3)
                    previous = detail
                    previousEndsGroup = modelIndex == models.count - 1
                }
            }
        }
        if let line = s.usage.pendingLine {
            addCardContent(panelLabel(line, color: .systemOrange), to: card)
        }
        for (_, stats) in windows {
            // 异常/过期行文案在快照构造期已带窗口名与前缀，这里只按存在性挑选渲染
            if let line = stats.lastOKLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
            else if let line = stats.errorLine { addCardContent(panelLabel(line, color: .systemRed), to: card) }
            else if let line = stats.staleLine { addCardContent(panelLabel(line, color: .systemOrange), to: card) }
        }
        return card
    }

    private func makeDailyCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.daily)
        card.content.spacing = 6
        // 每日用量：标题、选中行、图表和比较条作为一个完整模块进入独立卡片。
        let dailySection = GLMDailyUsageSectionView(
            buckets: s.daily.buckets, selectedIndex: s.daily.selectedIndex, baselineDay: s.daily.baselineDay,
            expanded: s.structure.dailyExpanded, toggleTarget: self,
            toggleAction: #selector(toggleDaily), pendingNote: s.daily.pendingNote,
            onBaselineChange: { [weak self] day in
                self?.dailyBaselineDay = day
                self?.lastPanelSnapshot?.daily.baselineDay = day
            },
            onSelect: { [weak self] index in
                self?.dailySelectedIndex = index
                // 选中变化由区块视图原位呈现、不重建：快照基准必须同步树内实际选中，
                // 否则快照相等 ⇔ 渲染相等的前提被打破（重开面板时选中日重置会漏判为无变化）
                self?.lastPanelSnapshot?.daily.selectedIndex = index
            })
        addCardContent(dailySection, to: card)
        return card
    }

    private func makeHistoryCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.history)
        card.content.spacing = 3
        let summary: String
        if s.history.pending { summary = "窗口变化待确认" }
        else if let status = s.history.status { summary = status }
        else if let latest = s.history.records.last {
            let used = GLMQuotaHistoryGeometry.usedPercentLabel(latest.lastObservation.usedPercent)
            summary = latest.end == nil ? "本轮已用 \(used)" : "上轮最后已用 \(used)"
        } else { summary = "暂无记录" }
        let historyHeader = panelSection("额度周期回顾", icon: GLMPanelVisuals.historySymbol,
                                         expanded: s.structure.historyExpanded, action: #selector(toggleHistory),
                                         identifier: "GLMRole.history.section", summary: .text(summary), flow: s.isFlow,
                                         graphic: s.isFlow ? .history(s.history) : nil)
        addCardContent(historyHeader, to: card)
        if s.structure.historyExpanded {
            let connection = s.connection
            let historyView = GLMQuotaHistorySectionView(records: s.history.records, browser: s.history.browser,
                accent: s.isFlow ? GLMFlowPalette.accent : GLMPeakTint.accent, pending: s.history.pending, status: s.history.status, flow: s.isFlow) { [weak self, weak card] browser, needsRebuild in
                guard let self, let card, self.panelCardView(.history) === card,
                      self.planConnectionGeneration == connection else { return }
                self.historyBrowser = browser
                if needsRebuild {
                    self.rebuildPanel()
                } else {
                    // 选中变化原位呈现、不重建：同步快照基准（树内已展示新选中）
                    self.lastPanelSnapshot?.history.browser = browser
                }
            }
            historyCanvasForFocus = s.history.records.isEmpty ? nil : historyView.canvas
            historyView.canvas.identifier = NSUserInterfaceItemIdentifier("GLMRole.history.canvas")   // 稳定身份：焦点恢复/键盘链定位
            addCardContent(historyView, to: card)
        }
        return card
    }

    private func makeMCPCard(_ s: GLMPanelSnapshot) -> GLMPanelCard {
        let card = s.sectionCard(.mcp)
        card.content.spacing = 4
        let expanded = s.layout.expandedDetails.contains(.mcp)
        let mcpSection = panelSection(expanded ? "MCP 工具（近 30 天）" : "MCP 工具", icon: "square.stack.3d.up",
                                      expanded: expanded, action: #selector(toggleMCP),
                                      identifier: "GLMRole.mcp.section", summary: s.mcp.summary, flow: s.isFlow,
                                      graphic: s.mcp.searchShare.map(GLMFlowPreview.search))
        addCardContent(mcpSection, to: card)
        guard expanded else { return card }
        if !s.mcp.rows.isEmpty {
            card.content.spacing = 8
            for row in s.mcp.rows {
                addCardContent(statsLine(row.name, row.statA, row.statB, aWidth: 67, bWidth: 40,
                                         meter: row.ratio, tool: true), to: card)
            }
        } else if let line = s.mcp.contentLine {
            addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card)
        }
        if let line = s.mcp.lastOKLine { addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card) }
        else if let line = s.mcp.errorLine { addCardContent(panelLabel(line, color: .systemRed), to: card) }
        else if let line = s.mcp.staleLine { addCardContent(panelLabel(line, color: .systemOrange), to: card) }
        return card
    }

    // 模型速度 / 缓存命中：同一份本机只读统计喂两张卡（周期选择相互独立、行样式拆列对齐）。
    private func statsPeriodSelector(_ current: GLMLocalModelStats.Period, prefix: String,
                                     action: Selector, cardName: String, flow: Bool) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = flow ? 2 : 4
        stack.distribution = .fillEqually
        if flow {
            stack.wantsLayer = true
            stack.layer?.cornerRadius = 8
            stack.layer?.backgroundColor = GLMFlowPalette.ink.withAlphaComponent(0.08).cgColor
            stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        }
        for period in GLMLocalModelStats.Period.allCases {
            let shortLabel = period == .today ? "今日" : (period == .sevenDays ? "7 天" : "30 天")
            let item = GLMPanelAction(title: flow ? shortLabel : period.label, target: self, action: action)
            item.isBordered = false
            item.focusRingType = .default
            item.tag = period.rawValue
            item.identifier = NSUserInterfaceItemIdentifier("\(prefix).\(period.rawValue)")   // 既有回归依赖；亦为稳定焦点标识
            item.font = .systemFont(ofSize: 11, weight: period == current ? .semibold : .regular)
            item.contentTintColor = period == current ? GLMPeakTint.accent : GLMPanelUI.material.foreground(.secondaryLabelColor)
            item.alignment = .center
            item.setAccessibilitySelected(period == current)
            item.wantsLayer = true
            item.layer?.cornerRadius = 7
            item.heightAnchor.constraint(equalToConstant: flow ? 20 : 24).isActive = true
            item.setAccessibilityLabel("\(cardName)周期\(period.label)" + (period == current ? "，已选中" : ""))
            item.toolTip = "切换\(cardName)统计周期"
            stack.addArrangedSubview(item)
        }
        guard let selected = stack.arrangedSubviews.first(where: { $0.tag == current.rawValue }) else { return stack }
        let holder = NSView()
        let lens = GLMPeriodLens()
        lens.identifier = .init("GLMFlowPeriodLens")
        lens.wantsLayer = true
        lens.layer?.cornerRadius = 6
        lens.layer?.backgroundColor = GLMFlowPalette.accent.withAlphaComponent(flow ? 0.20 : 0.13).cgColor
        lens.layer?.borderColor = GLMFlowPalette.accent.withAlphaComponent(0.40).cgColor
        lens.layer?.borderWidth = GLMPanelUI.material.increasedContrast ? 1 : 0.5
        for v in [lens, stack] { v.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(v) }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            stack.topAnchor.constraint(equalTo: holder.topAnchor),
            stack.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            lens.leadingAnchor.constraint(equalTo: selected.leadingAnchor),
            lens.trailingAnchor.constraint(equalTo: selected.trailingAnchor),
            lens.topAnchor.constraint(equalTo: selected.topAnchor),
            lens.bottomAnchor.constraint(equalTo: selected.bottomAnchor)
        ])
        return holder
    }

    // 统计列宽（11pt monospacedDigit 实测自然宽 + 一档量级余量，保证当前数据与合理
    // 下一档都不截断）：速度列A 58 / 列B 54；缓存列A 58 / 列B 60。两卡列A同宽。
    private func statsLine(_ name: String, _ statA: String, _ statB: String,
                           aWidth: CGFloat, bWidth: CGFloat, boldName: Bool = false, outdated: Bool = false,
                           meter: Double? = nil, tool: Bool = false) -> NSView {
        let line = panelRow()
        let nameCell = panelLabel(name, bold: boldName && !outdated,
                                  color: outdated ? .secondaryLabelColor : .labelColor)
        nameCell.lineBreakMode = .byTruncatingMiddle
        nameCell.maximumNumberOfLines = 1
        nameCell.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        nameCell.toolTip = name
        func statCell(_ text: String, width: CGFloat) -> NSTextField {
            let cell = panelLabel(text, color: .secondaryLabelColor)
            cell.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            cell.alignment = .right
            cell.lineBreakMode = .byTruncatingTail
            cell.maximumNumberOfLines = 1
            cell.setContentCompressionResistancePriority(.required, for: .horizontal)
            cell.widthAnchor.constraint(equalToConstant: width).isActive = true
            return cell
        }
        let columnA = statCell(statA, width: aWidth)
        let columnB = statCell(statB, width: bWidth)
        line.addArrangedSubview(nameCell)
        line.addArrangedSubview(panelSpacer())
        if let meter, (0...1).contains(meter) {
            if tool || panelContentWidth >= 320 {
                let bar = GLMFlowSummaryView(.meter(meter))
                bar.widthAnchor.constraint(equalToConstant: tool ? (panelContentWidth < 320 ? 36 : 60) : 28).isActive = true
                line.addArrangedSubview(bar)
            }
            let label = tool ? columnB : columnA
            label.textColor = GLMFlowPalette.ink
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        }
        line.addArrangedSubview(columnA)
        line.setCustomSpacing(11, after: columnA)
        line.addArrangedSubview(columnB)
        return line
    }

    private func makeStatsCard(_ id: GLMPanelCardID, _ s: GLMPanelSnapshot) -> GLMPanelCard {
        let isSpeed = id == .speed
        let stats = isSpeed ? s.speed : s.cache
        let prefix = isSpeed ? "Speed" : "Cache"
        let card = s.sectionCard(id)
        card.content.spacing = 4
        let expanded = s.layout.expandedDetails.contains(id)
        let head = panelSection(id.title, icon: isSpeed ? "speedometer" : "arrow.triangle.2.circlepath", expanded: expanded,
            action: isSpeed ? #selector(toggleSpeed) : #selector(toggleCache),
            identifier: prefix + "Collapse", summary: stats.summary, flow: s.isFlow,
            graphic: stats.hitRate.map(GLMFlowPreview.cache))
        let help = isSpeed ? "仅统计本机 ZCode 有效样本。— 表示没有对应的测速记录。"
            : "本机样本按有缓存记录的模型输入量加权。— 表示无可用记录。"
        head.toolTip = help
        head.setAccessibilityHelp(help)
        guard expanded else { addCardContent(head, to: card); return card }
        let periods = statsPeriodSelector(stats.period, prefix: prefix + "Period",
            action: isSpeed ? #selector(onSpeedPeriod(_:)) : #selector(onCachePeriod(_:)), cardName: id.title, flow: s.isFlow)
        if s.isFlow {
            // 选择器在标题按钮上方，单独命中；点击周期不会同时折叠分区。
            let header = NSView()
            for child in [head, periods] { child.translatesAutoresizingMaskIntoConstraints = false; header.addSubview(child) }
            NSLayoutConstraint.activate([
                head.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                head.trailingAnchor.constraint(equalTo: header.trailingAnchor),
                head.topAnchor.constraint(equalTo: header.topAnchor),
                head.bottomAnchor.constraint(equalTo: header.bottomAnchor),
                periods.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -23),
                periods.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                periods.widthAnchor.constraint(equalToConstant: panelContentWidth < 320 ? 126 : 138)
            ])
            addCardContent(header, to: card)
            card.content.spacing = 8
        } else {
            addCardContent(head, to: card)
            addCardContent(periods, to: card)
        }
        if let error = stats.errorLine {
            addCardContent(panelLabel(error, color: .systemOrange), to: card)
        }
        if let line = stats.contentLine {
            addCardContent(panelLabel(line, color: .secondaryLabelColor), to: card)
        } else {
            for row in stats.rows {
                addCardContent(statsLine(row.name, row.statA, row.statB, aWidth: 58, bWidth: isSpeed ? 54 : 60,
                                         boldName: !isSpeed && row.name == "本机样本", outdated: stats.errorLine != nil,
                                         meter: row.ratio), to: card)
            }
        }
        return card
    }

    // MARK: 头部 / 底部（快照渲染；增量路径按需原位重建）

    private func makePanelHeader(_ s: GLMPanelSnapshot) -> NSView {
        if s.isFlow { return makeFlowHeader(s) }
        let inner = panelContentWidth - 32
        // 经典页眉包含图标、文字、弹性空白和设置按钮，三个间距均需扣除。
        let header = panelRow(); header.spacing = 12
        let textWidth = inner - 32 - 24 - 3 * header.spacing
        let icon = NSImageView(image: NSApp.applicationIconImage); icon.widthAnchor.constraint(equalToConstant: 32).isActive = true; icon.heightAnchor.constraint(equalToConstant: 32).isActive = true; header.addArrangedSubview(icon)
        // 头部（PRD §2.1）：GLM 自己的图标 + 「GLM 用量」 + 独立套餐 badge（服务端名称，
        // 不硬编码、不按套餐换图标）；第二行仅当前 GLM 账号邮箱可靠可得时显示，否则整行
        // 隐藏不占空高。套餐到期仍在冻结区原位置显示。
        let headerText = GLMPanelStack(); headerText.orientation = .vertical; headerText.alignment = .leading; headerText.spacing = 2
        let titleRow = panelRow(); titleRow.spacing = 7
        let title = GLMPanelAction(title: "GLM 用量", target: self, action: #selector(onConnectPlan))
        title.isBordered = false; title.focusRingType = .default; title.alignment = .left
        title.font = .systemFont(ofSize: 15, weight: .bold)
        title.contentTintColor = GLMPanelUI.material.foreground(.labelColor); title.cell?.lineBreakMode = .byTruncatingTail
        title.wantsLayer = true; title.layer?.cornerRadius = 4
        // 保留既有回归依赖的标识（--preview-connection-test 按它定位连接入口）
        title.identifier = NSUserInterfaceItemIdentifier("GLMConnectionTitle")
        title.toolTip = "连接设置（默认自动读取）"
        title.setAccessibilityLabel("GLM 用量，连接设置")
        title.heightAnchor.constraint(equalToConstant: 20).isActive = true
        title.setContentCompressionResistancePriority(.init(751), for: .horizontal)
        titleRow.addArrangedSubview(title)
        if let planName = s.planTier.title {
            let pillText = panelLabel(planName, size: 10, bold: true, color: s.planTier.foreground)
            pillText.lineBreakMode = .byTruncatingTail; pillText.maximumNumberOfLines = 1
            pillText.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            let pill = GLMPillBackground(); pill.translatesAutoresizingMaskIntoConstraints = false
            pill.radius = 9; pill.planTier = s.planTier; pill.toolTip = s.planPillTooltip ?? planName
            pill.addSubview(pillText); pillText.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                pill.heightAnchor.constraint(equalToConstant: 18),
                pillText.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                pillText.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 7), pillText.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -7)])
            pill.setContentCompressionResistancePriority(.required, for: .horizontal)
            pill.setContentHuggingPriority(.required, for: .horizontal)
            pill.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth - 70).isActive = true
            titleRow.addArrangedSubview(pill)
        }
        headerText.addArrangedSubview(titleRow)
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        if let email = s.accountEmail {
            let emailLabel = panelLabel(email, size: 11, color: .secondaryLabelColor)
            emailLabel.identifier = NSUserInterfaceItemIdentifier("GLMRole.header.account")
            emailLabel.lineBreakMode = .byTruncatingMiddle; emailLabel.maximumNumberOfLines = 1
            emailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth).isActive = true
            emailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            emailLabel.toolTip = s.accountEmailIsZCode ? "ZCode 登录邮箱：\(email)（可能与套餐账号不同）" : email
            emailLabel.setAccessibilityLabel(emailLabel.toolTip)
            headerText.addArrangedSubview(emailLabel)
        }
        header.addArrangedSubview(headerText); headerText.translatesAutoresizingMaskIntoConstraints = false
        headerText.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        header.addArrangedSubview(panelSpacer())
        // 右上角 ⚙ 设置入口（GLMPanelAction 自带 hover 灰底）：image-only、无 subtle/prominent
        // 走普通 hover 分支（labelColor 8%）；24×24 + cornerRadius 12 = 圆形 hover 底
        let settingsButton = GLMPanelAction(title: "", target: self, action: #selector(showPanelSettingsMenu(_:)))
        settingsButton.isBordered = false; settingsButton.focusRingType = .default
        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "面板设置")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        settingsButton.imagePosition = .imageOnly
        settingsButton.contentTintColor = GLMPanelUI.material.foreground(.secondaryLabelColor)
        settingsButton.wantsLayer = true; settingsButton.layer?.cornerRadius = 12
        settingsButton.toolTip = "面板设置"; settingsButton.setAccessibilityLabel("面板设置")
        settingsButton.identifier = NSUserInterfaceItemIdentifier("GLMRole.header.settings")   // 稳定身份：header 原位重建后焦点可恢复
        settingsButton.widthAnchor.constraint(equalToConstant: 24).isActive = true
        settingsButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(settingsButton)
        return header
    }

    private func addClassicVersion(to meta: NSView, snapshot: GLMPanelSnapshot) -> GLMPanelAction {
        let shortVersion = BuildInfo.version.split(separator: "-").first.map(String.init) ?? BuildInfo.version
        let version = GLMPanelAction(title: shortVersion, target: self, action: #selector(manualUpdate))
        version.isBordered = false; version.focusRingType = .default; version.wantsLayer = true
        version.layer?.cornerRadius = 12; version.pillNeutral = true
        version.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        version.attributedTitle = NSAttributedString(string: shortVersion, attributes: [
            .foregroundColor: GLMPanelUI.material.foreground(.labelColor),
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)])
        version.toolTip = snapshot.versionHint
        version.setAccessibilityLabel(version.toolTip)
        version.isEnabled = snapshot.canCheckVersion
        version.alignment = .center
        version.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.version")
        version.heightAnchor.constraint(equalToConstant: 24).isActive = true
        version.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(version.attributedTitle.size().width) + 20).isActive = true
        let dot = GLMAccentDotView(); dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true; dot.layer?.cornerRadius = 3; dot.layer?.masksToBounds = true
        dot.isHidden = !snapshot.updateButtonVisible
        meta.addSubview(version)
        meta.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6),
            dot.topAnchor.constraint(equalTo: version.topAnchor, constant: -2),
            dot.trailingAnchor.constraint(equalTo: version.trailingAnchor, constant: -2)])
        return version
    }

    /// 多项失败共用更新时间的位置，不另加警告行。细节保留在悬停、VoiceOver 和详情页。
    private func makeRefreshStatus(_ s: GLMPanelSnapshot) -> NSView {
        if let failure = s.failureSummary, !s.showingCardSettings, s.updateConfirmation == nil {
            let title = s.showingFailureDetails ? "返回面板" : "\(failure.items.count) 项未更新"
            let details = panelButton(title, #selector(toggleFailureDetails))
            details.identifier = .init("GLMRole.footer.failureDetails")
            details.pillNeutral = true
            details.widthAnchor.constraint(equalToConstant: ceil(details.attributedTitle.size().width) + 16).isActive = true
            details.toolTip = s.showingFailureDetails ? "返回面板" : failure.details
            details.setAccessibilityLabel(s.showingFailureDetails ? "返回面板" : failure.text + "，查看详情")
            if !s.showingFailureDetails { details.setAccessibilityHelp(failure.details) }
            return details
        }
        if let failure = s.flowFailure, !s.refreshInFlight, !s.isSecondaryPage, s.updateConfirmation == nil {
            let retry = panelButton("未更新 · 重试", #selector(onRefresh))
            retry.identifier = .init("GLMRole.footer.retry")
            retry.toolTip = failure.category + " · " + failure.error + " · 最后成功 " + (failure.lastSuccess ?? "从未")
            retry.setAccessibilityLabel(failure.category + "未更新，点击重试")
            retry.setAccessibilityHelp(retry.toolTip)
            retry.flowTint = GLMRemainingColor.color(0.10)
            retry.widthAnchor.constraint(equalToConstant: 88).isActive = true
            return retry
        }
        let updatedAt: NSTextField
        if s.isFlow && s.refreshBusy {
            updatedAt = panelLabel("正在刷新…", size: 11, color: .secondaryLabelColor)
        } else if s.updateConfirmation != nil, let summary = s.failureSummary {
            updatedAt = panelLabel("\(summary.items.count) 项未更新", size: 11, color: .systemRed)
            updatedAt.toolTip = summary.details
        } else if s.updateConfirmation != nil, let failure = s.flowFailure {
            updatedAt = panelLabel(failure.category + "未更新", size: 11, color: .systemRed)
            updatedAt.toolTip = failure.error + " · 最后成功 " + (failure.lastSuccess ?? "从未")
        } else if let errorLine = s.quotaFailure {
            updatedAt = panelLabel("刷新失败", size: 11, color: .systemRed)
            updatedAt.toolTip = errorLine
        } else if s.failureSummary == nil, let receipt = s.refreshReceipt, !s.refreshInFlight {
            updatedAt = panelLabel(receipt.text, size: 11, color: s.isFlow ? GLMFlowPalette.ink : .secondaryLabelColor)
            updatedAt.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            updatedAt.toolTip = "本次手动刷新结果：\(receipt.text)"
        } else if !s.quotaLastOKText.isEmpty {
            let prefix = s.isFlow ? "7 天额度" : "额度"
            updatedAt = panelLabel("\(prefix) \(s.quotaLastOKText) 更新", size: 11, color: .secondaryLabelColor)
        } else {
            updatedAt = panelLabel("—", size: 11, color: .secondaryLabelColor)
        }
        updatedAt.maximumNumberOfLines = 1
        updatedAt.lineBreakMode = .byTruncatingTail
        updatedAt.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.updatedAt")
        updatedAt.setAccessibilityLabel(updatedAt.toolTip ?? updatedAt.stringValue)
        return updatedAt
    }

    // 底栏单行（2026-11-22）：版本胶囊 … spacer … 更新时间 + 刷新按钮；updateMessage 出现时
    // footer 自然增高（不做 hard 高度约束，面板高度按 fittingSize 计算）。退出仅存 ⚙ 菜单，
    // ⌘Q 由 GLMPanelRootView 兜底。
    private func makePanelFooter(_ s: GLMPanelSnapshot) -> NSView {
        let footer = GLMPanelStack(); footer.orientation = .vertical; footer.alignment = .leading; footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets()   // NSStackView 默认 6pt insets 会让单行不贴 slot 边缘
        // 单行不用 NSStackView：gravityAreas 在固定行宽 + 弹性 spacer 下行尾不保证贴右
        // （实测按钮右缘距 slot 右缘 ~13pt，左右边缘间距不对称），改为普通视图手排约束
        let meta = NSView(); meta.translatesAutoresizingMaskIntoConstraints = false
        // 流光把版本入口移到固定页眉，经典保留原版本胶囊。
        let leading: GLMPanelAction
        if s.isFlow {
            leading = flowDetailsButton(s)
            meta.addSubview(leading)
        } else {
            leading = addClassicVersion(to: meta, snapshot: s)
        }
        let updatedAt = makeRefreshStatus(s)
        meta.addSubview(updatedAt)
        // 刷新按钮（右二，subtle accent 18% pill）：仅手动刷新在飞时「刷新中…」并禁点，
        // 自动 10s 轮询不置位；失败信号由同位置的状态或详情按钮承担
        let refresh = GLMIconAction(title: "刷新", target: self, action: #selector(onRefresh))
        refresh.isBordered = false; refresh.focusRingType = .default; refresh.wantsLayer = true
        refresh.layer?.cornerRadius = 6; refresh.subtleBackground = !s.isFlow
        refresh.image = s.refreshBusy ? nil : NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "数据刷新")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        refresh.imagePosition = s.isFlow ? .imageOnly : .imageLeft
        refresh.contentTintColor = GLMPeakTint.accent
        let refreshTitle = s.isFlow ? "" : (s.refreshBusy ? "刷新中…" : "刷新")
        refresh.attributedTitle = NSAttributedString(string: refreshTitle, attributes: [
            .foregroundColor: GLMPeakTint.accent,
            .font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        refresh.setAccessibilityLabel(s.refreshBusy ? "刷新中…" : "数据刷新")
        refresh.keyEquivalent = "r"; refresh.keyEquivalentModifierMask = .command
        refresh.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.refresh")
        refresh.heightAnchor.constraint(equalToConstant: 28).isActive = true
        refresh.widthAnchor.constraint(equalToConstant: s.isFlow ? 28 : 80).isActive = true
        meta.addSubview(refresh)
        if s.isFlow { styleFlowRefresh(refresh, s) }
        refresh.configureRefresh(inFlight: s.refreshInFlight, busy: s.refreshBusy)
        if s.refreshBusy && !s.staticBusyIndicator {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.identifier = NSUserInterfaceItemIdentifier("GLMRole.footer.refreshSpinner")
            refresh.centerIcon(indicator: spinner)
        } else {
            refresh.centerIcon()
        }
        for v in [leading, updatedAt, refresh] { v.translatesAutoresizingMaskIntoConstraints = false }
        footer.addArrangedSubview(meta)
        NSLayoutConstraint.activate([
            // 左：胶囊贴左缘；右：按钮贴右缘；更新时间贴按钮左侧 —— 与 slot 左右内缩对称
            leading.leadingAnchor.constraint(equalTo: meta.leadingAnchor, constant: s.isFlow ? 3 : 0),
            leading.centerYAnchor.constraint(equalTo: meta.centerYAnchor),
            refresh.trailingAnchor.constraint(equalTo: meta.trailingAnchor),
            refresh.centerYAnchor.constraint(equalTo: meta.centerYAnchor),
            updatedAt.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -8),
            updatedAt.centerYAnchor.constraint(equalTo: meta.centerYAnchor),
            updatedAt.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: 8),
            meta.heightAnchor.constraint(equalToConstant: 28)])
        meta.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
        if let msg = s.updateMessage {
            let label = panelLabel(msg, color: .secondaryLabelColor)
            footer.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
        }
        return footer
    }
}
