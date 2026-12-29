import AppKit

extension AppDelegate {
    /// 流光的整个明细区共用一层材质，滚动时不会在分区之间露出不连续的底色。
    func updateFlowSurface(_ s: GLMPanelSnapshot) {
        flowHeaderBackdrop.isHidden = !s.isFlow
        headerRule?.isHidden = s.isFlow
        panelBackground.flow = s.isFlow
        guard s.continuousBody, s.material.usesGlass else {
            flowBodyGlass?.removeFromSuperview()
            flowBodyGlass = nil
            return
        }
        guard flowBodyGlass?.material != s.material else { return }
        flowBodyGlass?.removeFromSuperview()
        let face = GLMPanelMaterialFace(material: s.material, continuous: true)
        let container = panelController.view
        // 只在背后绘制，避免 NSGlassEffectView 的固有尺寸参与滚动视口求解。
        face.frame = container.bounds
        face.autoresizingMask = [.width, .height]
        container.addSubview(face, positioned: .below, relativeTo: flowHeaderBackdrop)
        flowBodyGlass = face
    }

    func makeFlowHeader(_ s: GLMPanelSnapshot) -> NSView {
        let inner = panelContentWidth - 2 * GLMFlowPalette.inset
        let header = panelRow()
        header.spacing = 7
        header.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 1)
        header.appearance = NSAppearance(named: .darkAqua)
        // 共用的玻璃底层与滚动区同高，不能让自动布局把剩余高度分配给页眉。
        header.heightAnchor.constraint(equalToConstant: s.accountEmail == nil ? 24 : 40).isActive = true
        let identity = GLMPanelStack()
        identity.orientation = .vertical
        identity.alignment = .leading
        identity.spacing = 2
        let brand = panelRow()
        brand.spacing = 6
        let versionText = BuildInfo.version.split(separator: "-").first.map(String.init) ?? BuildInfo.version

        func button(_ text: String, _ action: Selector, _ role: String, font: NSFont,
                    tint: NSColor = GLMFlowPalette.secondary) -> GLMPanelAction {
            let b = GLMPanelAction(title: text, target: self, action: action)
            b.isBordered = false; b.focusRingType = .default
            b.alignment = .left
            b.font = font
            b.attributedTitle = NSAttributedString(string: text, attributes: [.foregroundColor: tint, .font: font])
            b.contentTintColor = tint
            b.cell?.lineBreakMode = .byTruncatingTail
            b.wantsLayer = true; b.layer?.cornerRadius = 5
            b.identifier = .init(role)
            b.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return b
        }

        let connect = button("GLMUsage", #selector(onConnectPlan), "GLMConnectionTitle",
                             font: .systemFont(ofSize: panelContentWidth < 320 ? 16 : 18, weight: .semibold), tint: .white)
        connect.toolTip = "连接设置"
        connect.setAccessibilityLabel("GLM 用量，连接设置")
        connect.setContentCompressionResistancePriority(.required, for: .horizontal)
        brand.addArrangedSubview(connect)
        if let name = s.planTier.title {
            let plan = button("·  " + name, #selector(showFlowPlan(_:)), "GLMRole.header.plan",
                              font: .systemFont(ofSize: 13, weight: .medium))
            plan.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .medium))
            plan.imagePosition = .imageTrailing
            plan.imageHugsTitle = true
            plan.alignment = .center
            plan.toolTip = [s.planPillTooltip, s.quota.subscriptionLine].compactMap { $0 }.joined(separator: "\n")
            plan.setAccessibilityLabel("套餐信息，" + (plan.toolTip ?? name))
            plan.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            brand.addArrangedSubview(plan)
        }
        identity.addArrangedSubview(brand)
        let version = button(versionText, #selector(manualUpdate), "GLMRole.footer.version",
                             font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular))
        version.toolTip = s.versionHint
        version.isEnabled = s.canCheckVersion
        version.setAccessibilityLabel(version.toolTip)
        version.alignment = .center
        let versionWidth = max(45, ceil(version.attributedTitle.size().width) + 8)
        version.widthAnchor.constraint(equalToConstant: versionWidth).isActive = true
        if s.updateButtonVisible {
            let dot = GLMAccentDotView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true; dot.layer?.cornerRadius = 3
            version.addSubview(dot)
            NSLayoutConstraint.activate([dot.topAnchor.constraint(equalTo: version.topAnchor),
                dot.trailingAnchor.constraint(equalTo: version.trailingAnchor),
                dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6)])
        }
        let nameWidth = inner - versionWidth - 34
        brand.widthAnchor.constraint(lessThanOrEqualToConstant: nameWidth).isActive = true
        identity.widthAnchor.constraint(equalToConstant: nameWidth).isActive = true
        if let email = s.accountEmail {
            let account = panelRow()
            account.spacing = 4
            let avatar = panelSymbol("person.crop.circle", color: GLMFlowPalette.mint)
            avatar.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            avatar.setAccessibilityElement(false)
            account.addArrangedSubview(avatar)
            let label = NSTextField(labelWithString: (s.accountEmailIsZCode ? "ZCode · " : "") + email)
            label.identifier = .init("GLMRole.header.account")
            label.font = .systemFont(ofSize: 11.5, weight: .regular)
            label.textColor = GLMFlowPalette.secondary
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            account.widthAnchor.constraint(equalToConstant: nameWidth).isActive = true
            label.toolTip = s.accountEmailIsZCode ? "ZCode 登录邮箱：\(email)（可能与套餐账号不同）" : email
            label.setAccessibilityLabel(label.toolTip)
            account.addArrangedSubview(label)
            identity.addArrangedSubview(account)
        }
        header.addArrangedSubview(identity)
        header.addArrangedSubview(version)
        let settings = button("", #selector(showPanelSettingsMenu(_:)), "GLMRole.header.settings",
                              font: .systemFont(ofSize: 13), tint: .white)
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "面板设置")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        settings.imagePosition = .imageOnly
        settings.alignment = .center
        settings.toolTip = "面板设置"
        settings.setAccessibilityLabel("面板设置")
        settings.widthAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(settings)
        return header
    }

    @objc private func showFlowPlan(_ sender: NSButton) {
        guard let snapshot = lastPanelSnapshot else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let info = [snapshot.planPillTooltip, snapshot.quota.subscriptionLine, snapshot.quota.subscriptionErrorLine,
                    snapshot.quota.subscriptionStaleLine].compactMap { $0 }
        for text in info {
            menu.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false
        }
        if !info.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: "连接设置…", action: #selector(onConnectPlan), keyEquivalent: "").target = self
        presentPanelMenu(menu, from: sender)
    }

    func flowDetailsButton(_ s: GLMPanelSnapshot) -> GLMPanelAction {
        let label = s.flowSummary ? "查看明细" : "收起明细"
        let button = GLMIconAction(title: label, target: self, action: #selector(toggleFlowDetails))
        button.identifier = .init("GLMRole.footer.details")
        button.isBordered = false
        button.wantsLayer = true; button.layer?.cornerRadius = 6
        button.flowTint = GLMFlowPalette.accent
        button.contentTintColor = GLMFlowPalette.ink
        button.attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .foregroundColor: GLMFlowPalette.ink])
        button.image = NSImage(systemSymbolName: s.flowSummary ? "chevron.down" : "chevron.up", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        button.imagePosition = .imageTrailing
        button.centerIcon(trailing: true)
        button.setAccessibilityLabel(label)
        button.setAccessibilityExpanded(!s.flowSummary)
        button.isHidden = !s.offersFlowDetails
        button.isEnabled = s.offersFlowDetails
        button.widthAnchor.constraint(equalToConstant: s.offersFlowDetails ? 83 : 0).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }
}

extension GLMPanelSnapshot {
    enum FlowRefresh: Equatable { case idle, busy, updated, unchanged, failure }
    var flowRefresh: FlowRefresh {
        if refreshBusy { return .busy }
        if failureSummary != nil || flowFailure != nil || quotaFailure != nil { return .failure }
        guard !refreshInFlight, let receipt = refreshReceipt else { return .idle }
        return receipt.text == "额度无变化" ? .unchanged : .updated
    }
}

extension AppDelegate {
    func styleFlowRefresh(_ refresh: GLMPanelAction, _ s: GLMPanelSnapshot) {
        let symbol: String
        let label: String
        let tint: NSColor
        switch s.flowRefresh {
        case .busy:
            symbol = "hourglass"
            label = "正在刷新"
            tint = GLMFlowPalette.accent
        case .failure:
            symbol = "exclamationmark.circle"
            label = "部分数据未更新，点击重试"
            tint = GLMRemainingColor.color(0.10)
        case .updated, .unchanged:
            symbol = "checkmark"
            label = (s.refreshReceipt?.text ?? "") + "，再次刷新"
            tint = GLMFlowPalette.accent
        case .idle:
            symbol = "arrow.clockwise"
            label = "刷新数据"
            tint = s.material.foreground(.secondaryLabelColor)
        }
        if !s.refreshBusy || s.staticBusyIndicator {
            refresh.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        }
        refresh.layer?.cornerRadius = 14
        refresh.contentTintColor = tint
        refresh.flowTint = s.flowRefresh == .idle || s.refreshBusy ? nil : tint
        refresh.toolTip = label + "（⌘R）"
        refresh.setAccessibilityLabel(label)
    }
}
