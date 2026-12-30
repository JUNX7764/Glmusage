import AppKit

extension AppDelegate {
    /// 图层动画和画布时钟分别检查。即使还没到错峰启动时间，也不能留下延迟播放的任务。
    private func checkStaticPanel(_ phase: String) {
        func fail(_ reason: String) -> Never {
            fputs("GLM open: FAIL \(panelDesign) \(phase) \(reason)\n", stderr)
            exit(1)
        }
        func checkLayer(_ layer: CALayer) {
            if let key = layer.animationKeys()?.first(where: { $0.hasPrefix(GLMFlowMotion.prefix) }) {
                fail("active \(key) on \(String(describing: layer.delegate))")
            }
            if let name = layer.name, name.hasPrefix(GLMFlowMotion.temporary) { fail("decoration \(name)") }
            for child in layer.sublayers ?? [] { checkLayer(child) }
        }
        func settled(_ reveal: GLMPlotReveal) -> Bool {
            reveal.startedAt == nil && reveal.progress == 1
        }
        guard let layer = panelController.view.layer, let snapshot = lastPanelSnapshot,
              let daily = findPanelView(panelRoot, identifier: "GLMRole.daily.canvas") as? GLMDailyChartCanvas,
              settled(daily.reveal) else { fail("layer or daily chart") }
        checkLayer(layer)
        let valueID = GLMDailyUsageSectionView.valueLabelIdentifier.rawValue
        // 流光使用静态富文本，经典读数另有插值时钟。两条路径都必须实际找到图表的读数。
        guard let value = findPanelView(panelRoot, identifier: valueID) as? NSTextField,
              !value.stringValue.isEmpty else { fail("missing daily reading") }
        if !snapshot.isFlow {
            guard let animated = value as? GLMAnimatedTokenLabel,
                  !animated.isAnimating, animated.stringValue == animated.accessibilityValue() else { fail("daily reading") }
        }
        for (role, reading) in [("fiveHour", snapshot.quota.fiveHour), ("sevenDay", snapshot.quota.week)] {
            let label = findPanelView(panelRoot, identifier: "GLMRole.quota.\(role).percent") as? NSTextField
            guard label?.stringValue == reading.percentText, let bar = flowBar(reading.kind),
                  !bar.animatingFill, settled(bar.reveal),
                  bar.displayedRemaining == reading.barFill.map({ Double($0) / 200 }) else { fail(role) }
        }
        if snapshot.hasFlowQuotaHeader {
            guard let mark = findPanelView(panelRoot, identifier: "GLMRole.flow.mark") as? GLMFlowMark,
                  settled(mark.reveal) else { fail("brand mark") }
        }
        if snapshot.displayedCards.contains(.history), snapshot.structure.historyExpanded, !snapshot.history.records.isEmpty {
            guard let graph = findPanelView(panelRoot, identifier: "GLMRole.history.canvas") as? GLMQuotaHistoryCanvas,
                  graph === historyCanvasForFocus, settled(graph.reveal) else { fail("history chart") }
        }
    }

    /// 通过真实状态项挂窗。深色用原始预览路径，另一组强制产生挂窗前后的明暗差异。
    func testPanelOpening() {
        func fail(_ reason: String) -> Never { fputs("GLM open: FAIL \(reason)\n", stderr); exit(1) }
        guard preview, previewPopover, !popover.isShown, !popover.animates,
              historyCoordinator == nil, let hover = panelHoverController else { fail("fixture") }
        let detachedDark = currentPanelMaterial().dark
        let previewDark = CommandLine.arguments.contains("--preview-dark")
        if !previewDark {
            popover.appearance = NSAppearance(named: detachedDark ? .aqua : .darkAqua)
            guard currentPanelMaterial().dark == detachedDark else { fail("appearance changed before show") }
        }
        func verify(_ phase: String, byHover: Bool = false, next: @escaping () -> Void) {
            guard !popover.isShown else { fail("\(phase) previous popover still visible") }
            if byHover { hover.performShow() } else { togglePanel() }
            let material = currentPanelMaterial()
            guard popover.isShown, panelPresentedByHover == byHover, panelController.view.window?.isVisible == true,
                  material.dark == (previewDark || !detachedDark), lastPanelSnapshot?.material == material,
                  panelMaterialVeil.material == material, let bar = flowBar(.fiveHour), !bar.visibleRect.isEmpty else {
                fail("\(phase) initial appearance or quota")
            }
            checkStaticPanel("\(phase) first frame")
            // 挂窗后的主队列外观通知执行完毕，额度卡仍须是同一实例，且没有启动任何入场时钟。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard self.popover.isShown else { fail("\(phase) popover closed before deferred sample") }
                guard self.currentPanelMaterial() == material else { fail("\(phase) appearance changed") }
                guard self.flowBar(.fiveHour) === bar else { fail("\(phase) quota card replaced") }
                self.checkStaticPanel("\(phase) deferred")
                print("GLM \(phase) static: first + 120ms dark=\(detachedDark)->\(material.dark) quota=\(bar.reveal.progress)")
                self.popover.performClose(nil)
                DispatchQueue.main.async(execute: next)
            }
        }
        verify("click") {
            verify("hover", byHover: true) {
                verify("reopen") {
                    guard !self.popover.isShown else { fail("close") }
                    print("GLM open: PASS \(self.panelDesign) \(self.panelContentWidth)pt click, hover, reopen")
                    exit(0)
                }
            }
        }
    }

    /// 独立预览窗口，原生控件和 AppKit 绘制。系统键盘路由仍由 Popover 交互套件验证。
    func testPanelMotion() {
        func fail(_ message: String) -> Never { fputs("GLM motion: FAIL \(message)\n", stderr); exit(1) }
        guard preview, !previewPopover, let window = previewWindow, window.isVisible,
              historyCoordinator == nil, panelDesign == .flow else { fail("offline window required") }
        let root = panelController.view
        let motion = GLMFlowMotion.self
        let moving = !motion.reduced
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { fail("\(panelDesign) \(message)") }
        }
        func view<T: NSView>(_ id: String, as: T.Type = T.self) -> T {
            guard let node = findPanelView(root, identifier: id) as? T else { fail("missing \(id)") }
            return node
        }
        func bar() -> GLMQuotaBar { view("GLMRole.quota.fiveHour") }
        func chart() -> GLMDailyChartCanvas { view("GLMRole.daily.canvas") }
        func button(_ id: String) -> NSButton { view(id) }
        func wait(_ duration: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(duration))
            root.layoutSubtreeIfNeeded()
        }
        func active(_ view: NSView, _ key: String) -> Bool {
            view.layer?.animation(forKey: motion.prefix + key) != nil
        }
        func turnStart(_ layer: CALayer?) -> CATransform3D? {
            let turn = layer?.animation(forKey: motion.prefix + "transform") as? CABasicAnimation
            return (turn?.fromValue as? NSValue)?.caTransform3DValue
        }
        func checkHit(_ control: NSButton) {
            root.layoutSubtreeIfNeeded()
            for x in [CGFloat(2), control.bounds.midX, control.bounds.maxX - 2] {
                let point = control.convert(CGPoint(x: x, y: control.bounds.midY), to: nil)
                check(window.contentView?.hitTest(point) === control, "hit \(String(describing: control.identifier)) x=\(x)")
            }
            var ancestor: NSView? = control
            while let node = ancestor {
                check(!active(node, "position") && !active(node, "transform"), "moving hit target")
                ancestor = node.superview
            }
        }
        func bitmap(_ node: NSView) -> NSBitmapImageRep {
            root.layoutSubtreeIfNeeded()
            guard let result = node.bitmapImageRepForCachingDisplay(in: node.bounds) else { fail("bitmap") }
            node.cacheDisplay(in: node.bounds, to: result)
            return result
        }
        func frame(_ name: String) {
            guard CommandLine.arguments.contains("--preview-motion-frames") else { return }
            let file = GLMPreviewMode.artifactPath("glm_\(panelDesign)_\(name).png")
            guard let data = bitmap(root).representation(using: .png, properties: [:]) else { fail("encode") }
            do { try data.write(to: URL(fileURLWithPath: file)) } catch { fail("write \(error)") }
        }
        func rgba(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> SIMD4<Double> {
            guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { fail("color") }
            let a = c.alphaComponent
            return SIMD4(c.redComponent * a, c.greenComponent * a, c.blueComponent * a, a)
        }
        func verifyInk(_ control: NSButton) {
            checkHit(control)
            let image = bitmap(control)
            let scale = CGFloat(image.pixelsWide) / control.bounds.width
            let pad = Int(5 * scale) // 避开 28pt 高玻璃按钮的圆角描边，保留图标和字形。
            let background = rgba(image, pad, image.pixelsHigh / 2)
            var ink = CGRect.null
            var columns = Set<Int>()
            for y in pad..<(image.pixelsHigh - pad) {
                for x in pad..<(image.pixelsWide - pad) {
                    let delta = rgba(image, x, y) - background
                    if (delta * delta).sum() > 0.07 {
                        ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                        columns.insert(x)
                    }
                }
            }
            // NSProgressIndicator 由系统合成，单独缓存父按钮时可能只有文字。以原生转轮的实际占位矩形
            // 和文字墨迹联合量距，避免把某一帧里透明的辐条误判成图标边距。
            if let spinner = control.subviews.first(where: { $0 is NSProgressIndicator }) {
                let box = spinner.frame.applying(CGAffineTransform(scaleX: scale, y: scale))
                ink = ink.union(box)
                columns.formUnion(Int(box.minX)..<Int(box.maxX))
            }
            let xs = columns.sorted()
            let gap = CGFloat(zip(xs, xs.dropFirst()).map { $1 - $0 - 1 }.max() ?? 0) / scale
            let dx = ink.midX / scale - control.bounds.midX
            let dy = ink.midY / scale - control.bounds.midY
            print("GLM ink \(control.title) dx=\(dx)pt dy=\(dy)pt gap=\(gap)pt")
            check(!ink.isNull && abs(dx) <= 1 / scale && abs(dy) <= 1.25 && (3...8).contains(gap),
                  "icon + text group \(control.title) \(ink), gap=\(gap)")
        }
        let details = "GLMRole.footer.details"
        let refresh = "GLMRole.footer.refresh"
        let lighting = moving && !motion.solid && !motion.increasedContrast
        func depth(_ card: GLMPanelCard) -> CALayer? {
            card.layer?.sublayers?.first { $0.name == GLMCardMotion.depth }
        }
        func folds() -> [CALayer] { GLMCardMotion.lines(in: self) }
        func foldFrame(_ id: GLMPanelCardID) -> CGFloat {
            guard let card = panelCardView(id), let line = GLMCardMotion.line(for: card, in: self),
                  let frame = line.presentation(),
                  let move = line.animation(forKey: motion.prefix + "position.y") as? CABasicAnimation,
                  let from = move.fromValue as? CGFloat else { fail("missing shared edge \(id)") }
            let y = frame.position.y
            print("GLM \(panelDesign) \(id) edge=\(from) -> \(y) -> \(card.frame.maxY) opacity=\(frame.opacity)")
            check(card.layer?.frame.maxY == line.position.y && frame.opacity > 0.15
                  && abs(y - from) > 0.5 && abs(y - card.frame.maxY) > 0.1
                  && abs(line.position.y - card.frame.maxY) < 0.01, "edge presentation")
            return y - panelScroll.contentView.bounds.minY
        }
        func checkReversal(_ y: CGFloat, for id: GLMPanelCardID) {
            guard let card = panelCardView(id), let line = GLMCardMotion.line(for: card, in: self) else {
                fail("missing returning edge \(id)")
            }
            let move = line.animation(forKey: motion.prefix + "position.y") as? CABasicAnimation
            let fade = line.animation(forKey: motion.prefix + "opacity") as? CAKeyframeAnimation
            guard let start = move?.fromValue as? CGFloat, (fade?.values?.first as? CGFloat ?? 0) > 0.1
            else { fail("missing returning edge") }
            check(abs(start - panelScroll.contentView.bounds.minY - y) < 1.5, "edge jumped \(y) -> \(start)")
        }
        func checkParallelFolds() {
            guard let overview = lastPanelSnapshot, let host = panelRoot.layer else { fail("parallel fixture") }
            let unrelated = CALayer()
            unrelated.name = GLMCardMotion.depth
            host.addSublayer(unrelated)
            defer { unrelated.removeFromSuperlayer() }
            // 一次假数据重排同时改变峰谷卡和每日图，验证排在第二的每日图能独立反向接续。
            var expanded = overview
            expanded.flowPeakExpanded.toggle()
            expanded.flowDetails.toggle()
            // 在较短的概览视口内取样，再反向展开，确保采样点始终可见。
            GLMFlowMotion.$suppressMotion.withValue(true) { applyPanelSnapshot(expanded) }
            applyPanelSnapshot(overview)
            let original = folds()
            guard original.count == 2, let daily = panelCardView(.daily),
                  GLMCardMotion.line(for: daily, in: self) === original.last else { fail("two folds") }
            wait(0.065)
            let y = foldFrame(.daily)
            applyPanelSnapshot(expanded)
            checkReversal(y, for: .daily)
            check(original.allSatisfy { $0.superlayer == nil } && folds().count == 2, "old folds after reversal")

            var account = expanded, source = expanded, material = expanded
            account.accountEmail = "other@example.invalid"
            source.accountEmailIsZCode.toggle()
            material.material = .init(style: expanded.material.style, dark: !expanded.material.dark,
                                      increasedContrast: expanded.material.increasedContrast)
            for changed in [account, source, material] {
                applyPanelSnapshot(changed)
                check(folds().isEmpty && unrelated.superlayer === host, "fold cleanup")
                applyPanelSnapshot(overview)
                check(folds().isEmpty, "fold carried across identity or material")
                applyPanelSnapshot(expanded)
                check(folds().count == 2, "parallel folds not restored")
            }
            wait(motion.geometry + motion.quick)
            check(folds().isEmpty && unrelated.superlayer === host, "parallel folds did not settle")
            GLMFlowMotion.$suppressMotion.withValue(true) { applyPanelSnapshot(overview) }
            print("GLM parallel folds: PASS (second edge reversed, account, source, material, unrelated layer)")
        }
        func returnFromSettings() {
            showCardSettings()
            check(cardSettingsEditor != nil, "settings entry")
            finishCardSettings()
            check(!showingCardSettings, "settings exit")
        }
        checkStaticPanel("preview window")
        guard let area = bar().superview as? GLMQuotaInteractionStack,
              let week = flowBar(.sevenDay)?.superview as? GLMQuotaInteractionStack,
              area.trackingAreas.contains(where: { ($0.owner as? NSView) === area }) else { fail("quota tracking area") }
        let mark: GLMFlowMark = view("GLMRole.flow.mark")
        func event(_ type: NSEvent.EventType) -> NSEvent {
            let center = area.convert(CGPoint(x: area.bounds.midX, y: area.bounds.midY), to: nil)
            return NSEvent.enterExitEvent(with: type, location: center, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        }
        let enter = event(.mouseEntered), leave = event(.mouseExited)
        week.mouseEntered(with: enter)
        week.mouseExited(with: leave)
        check(!mark.isIlluminated, "secondary bar lit the mark")
        area.mouseExited(with: leave)
        area.mouseEntered(with: enter)
        let start = mark.reveal.startedAt
        let five = lastPanelSnapshot?.quota.fiveHour
        let shouldLight = moving && !motion.increasedContrast && (five?.flowPower ?? 0) > 0 && (five?.barFill ?? 0) > 0
        check(bar().showsDetail && (start != nil) == shouldLight, "bar hover")
        wait(0.10)
        area.mouseEntered(with: enter)
        check(mark.reveal.startedAt == start, "duplicate hover restarted the mark")
        frame("hover")
        wait(motion.glint)
        area.mouseEntered(with: enter)
        check(!mark.isIlluminated && bar().showsDetail, "hold replayed mark")
        area.mouseExited(with: leave)
        area.mouseEntered(with: enter)
        check(mark.isIlluminated == shouldLight, "bar re-entry")
        area.mouseExited(with: leave)
        if let start = mark.reveal.startedAt, let before = lastPanelSnapshot, five?.flowID != nil {
            var updated = before
            updated.quota.fiveHour.remainingLine = "更新后余额"
            applyPanelSnapshot(updated)
            let next: GLMFlowMark = view("GLMRole.flow.mark")
            check(next !== mark && next.reveal.startedAt == start, "quota refresh interrupted hover")
            applyPanelSnapshot(before)
        }
        wait(motion.glint + 0.08)
        guard let activeArea = bar().superview as? GLMQuotaInteractionStack else { fail("rebuilt bar") }
        let activeMark: GLMFlowMark = view("GLMRole.flow.mark")
        GLMFlowMotion.$suppressMotion.withValue(true) { activeArea.mouseEntered(with: enter) }
        activeArea.mouseExited(with: leave)
        check(!activeMark.isIlluminated, "reduced hover")
        print("GLM bar hover: PASS (enter, hold, re-enter, reduced)")
        check(motion.speed == 0.75, "interaction speed")
        for design in [GLMPanelDesign.flow, .classic] {
            if design != panelDesign {
                let item = NSMenuItem()
                item.representedObject = design.rawValue
                selectDesign(item)
            } else {
                returnFromSettings()
            }
            check(panelDesign == design, "design switch")
            guard let card = panelCardView(.quota) else { fail("missing quota") }
            if !motion.solid && !motion.increasedContrast {
                check(active(card.content, "opacity") == moving && active(panelFooterSlot, "opacity") == moving,
                      "page transition layers")
            }
            var daily = chart()
            check((daily.reveal.progress < 1) == moving && (bar().reveal.progress < 1) == moving, "plot entrance")
            wait(0.27)
            let intermediate = daily.reveal.progress
            check(!moving || (intermediate > 0 && intermediate < 1), "missing chart frame \(intermediate)")
            print("GLM \(design) daily frame=\(intermediate), quota frame=\(bar().reveal.progress)")
            frame("wave")
            wait(motion.glint)
            check(daily.reveal.progress == 1 && bar().reveal.progress == 1, "reveal did not finish")
            frame("settled")
            if lighting {
                let still = (findPanelView(root, identifier: "GLMRole.flow.mark") as? GLMFlowMark).map(bitmap)
                returnFromSettings()
                // 返回主页会换树，取新卡片验证按序过渡、标志像素和概览/明细间的时钟交接。
                guard let card = panelCardView(.quota), let lower = panelCardView(.daily) else { fail("missing cards") }
                daily = chart()
                let mark = findPanelView(root, identifier: "GLMRole.flow.mark") as? GLMFlowMark
                wait(0.055)
                guard let front = depth(card)?.presentation(), let back = depth(lower)?.presentation() else {
                    fail("missing depth presentation")
                }
                print("GLM \(design) depth alpha=\(front.opacity),\(back.opacity) scale=\(front.transform.m11),\(back.transform.m11)")
                check(front.opacity > back.opacity && front.transform.m11 > 0.84 && back.transform.m11 < 0.99,
                      "depth order")
                let early = mark.map(bitmap)
                frame("gather")
                wait(0.23)
                let ripple = mark.map(bitmap)
                frame("ripple")
                if let mark, let still, let early, let ripple, mark.isIlluminated {
                    guard let start = mark.reveal.startedAt else { fail("mark clock") }
                    let chartStart = daily.reveal.startedAt
                    let quotaStart = bar().reveal.startedAt
                    let reading = daily.reveal.progress
                    check(chartStart != nil && quotaStart != nil, "missing page transition clocks")
                    toggleFlowDetails()
                    let live: GLMFlowMark = view("GLMRole.flow.mark")
                    check(live !== mark && !mark.isIlluminated && live.reveal.startedAt == start
                          && chart().reveal.startedAt == chartStart && chart().reveal.progress >= reading
                          && bar().reveal.startedAt == quotaStart,
                          "shared page transition time")
                    wait(0.065)
                    let edge = foldFrame(.daily)
                    toggleFlowDetails()
                    checkReversal(edge, for: .daily)
                    print("GLM shared daily progress=\(reading) -> \(chart().reveal.progress)")
                    frame("trail")
                    if CommandLine.arguments.contains("--preview-motion-frames") {
                        wait(max(0, start + motion.glint * 0.9 - ProcessInfo.processInfo.systemUptime))
                        frame("glint")
                    }
                    wait(motion.glint)
                    let current: GLMFlowMark = view("GLMRole.flow.mark")
                    let settled = bitmap(current)
                    // 直接对比原生画布像素，外圈珠点和中心折光分别取样，排除只有时钟在跑。
                    func ink(_ other: NSBitmapImageRep, central: Bool) -> Int {
                        var count = 0
                        let cx = still.pixelsWide / 2, cy = still.pixelsHigh / 2
                        for y in stride(from: 0, to: still.pixelsHigh, by: 2) {
                            for x in stride(from: 0, to: still.pixelsWide, by: 2) {
                                let distance = hypot(Double(x - cx), Double(y - cy)) / Double(cy)
                                guard central ? distance < 0.51 : distance > 0.56 else { continue }
                                let delta = rgba(other, x, y) - rgba(still, x, y)
                                if (delta * delta).sum() > 0.02 { count += 1 }
                            }
                        }
                        return count
                    }
                    let beads = ink(early, central: false), wave = ink(ripple, central: true)
                    print("GLM mark changed samples beads=\(beads) wave=\(wave) end=\(current.reveal.progress)")
                    check(beads > 16 && wave > 12 && !current.isIlluminated
                          && ink(settled, central: true) == 0 && ink(settled, central: false) == 0, "mark pixels")
                } else {
                    check(mark == nil || (lastPanelSnapshot?.quota.fiveHour.barFill ?? 0) == 0, "unlit mark")
                    wait(motion.glint)
                }
                check(folds().isEmpty && depth(card) == nil && depth(lower) == nil, "decorations not removed")
                if design == .flow { checkParallelFolds() }
                daily = chart()
            }
            func pointer(_ type: NSEvent.EventType, _ index: Int) -> NSEvent {
                let x = (CGFloat(index) + 0.5) * daily.bounds.width / CGFloat(daily.dayBuckets.count)
                let visible = daily.bounds.intersection(daily.visibleRect)
                let point = daily.convert(NSPoint(x: x, y: visible.midY), to: nil)
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { fail("chart pointer") }
                return event
            }
            let day = daily.selectedIndex
            let other = day > 0 ? day - 1 : day + 1
            daily.reveal.start(in: daily)
            daily.mouseMoved(with: pointer(.mouseMoved, day))
            check((daily.reveal.progress < 1) == moving, "same day hover stopped entrance")
            daily.mouseMoved(with: pointer(.mouseMoved, other))
            check(daily.selectedIndex == other && daily.reveal.progress == 1,
                  "new day must settle \(daily.selectedIndex) / \(other), \(daily.bounds) \(daily.visibleRect)")
            daily.reveal.start(in: daily)
            daily.mouseDown(with: pointer(.leftMouseDown, other))
            check(daily.reveal.progress == 1, "press must settle even on the selected day")
            daily.mouseUp(with: pointer(.leftMouseUp, day))
            window.makeFirstResponder(nil)
            let section = design == .flow ? "GLMRole.peak.toggle" : "GLMRole.usage.section"
            func disclosure() -> CALayer? {
                findPanelView(button(section), identifier: "GLMFlowDisclosure")?.layer
            }
            var prior = CATransform3DMakeScale(0.8, 0.8, 1)
            for step in 0..<4 {
                let action = button(section)
                let expanded = action.isAccessibilityExpanded()
                checkHit(action)
                if moving && step == 1 {
                    wait(0.06)
                    guard let frame = disclosure()?.presentation()?.transform,
                          abs(frame.m12) > 0.01 else { fail("missing disclosure frame") }
                    prior = frame
                }
                let edge = lighting && step == 1 ? foldFrame(design == .flow ? .peak : .usage) : nil
                check(action.sendAction(action.action, to: action.target)
                      && button(section).isAccessibilityExpanded() != expanded, "disclosure action")
                if let edge { checkReversal(edge, for: design == .flow ? .peak : .usage) }
                let start = turnStart(disclosure())
                check((start != nil) == moving, "disclosure motion")
                if let start {
                    // 将上一帧的单位横轴旋转 ±90°，同时验证方向和长度。后两次不等待呈现帧。
                    let sign: CGFloat = expanded ? -1 : 1
                    check(abs(start.m11 + sign * prior.m12) < 0.03 && abs(start.m12 - sign * prior.m11) < 0.03,
                          "disclosure jumped at step \(step)")
                    prior = start
                }
            }
            if design == .flow {
                verifyInk(button(details))
                func arrow() -> CALayer? {
                    findPanelView(button(details), identifier: "GLMActionSymbol")?.layer
                }
                for step in 0..<5 {
                    let wasSummary = lastPanelSnapshot?.flowSummary
                    let action = button(details)
                    checkHit(action)
                    check(action.accessibilityLabel() == (wasSummary == true ? "查看明细" : "收起明细")
                          && action.isAccessibilityExpanded() == (wasSummary == false), "details accessibility")
                    let reversing = moving && (step == 1 || step == 2)
                    if reversing { wait(step == 1 ? 0.065 : 0.115) }
                    let before = reversing ? arrow()?.presentation()?.transform : turnStart(arrow())
                    check(action.sendAction(action.action, to: action.target), "details action")
                    let current = button(details)
                    check(lastPanelSnapshot?.flowSummary != wasSummary && active(current, "borderWidth") == moving,
                          "rapid expand or collapse")
                    checkHit(current)
                    if moving && step > 0 {
                        guard let before, let start = turnStart(arrow()) else { fail("arrow frame") }
                        // 静止字形已翻转 180°，新旧旋转向量相反时，屏幕上的朝向才一致。
                        let dot = before.m11 * start.m11 + before.m12 * start.m12
                        print("GLM reverse step=\(step) prior=\(atan2(before.m12, before.m11)) start=\(atan2(start.m12, start.m11))")
                        check(dot < -0.98 && (!reversing || abs(before.m12) > 0.01), "arrow jumped at reversal")
                    }
                }
                wait(motion.geometry + 0.05)
                verifyInk(button(details))
                frame("details")
            } else {
                verifyInk(button(refresh))
            }
            let action: GLMIconAction = view(refresh)
            action.highlight(true)
            check(active(action, "borderWidth") == moving, "press")
            checkHit(action)
            if moving {
                wait(0.09)
                guard let plate = action.press, let down = plate.presentation(), down.transform.m11 < 0.98,
                      down.opacity > 0.9 else { fail("missing press frame") }
                let compressed = down.transform.m11
                action.highlight(false)
                wait(0.125)
                guard let rebound = plate.presentation(), rebound.transform.m11 > 1.001,
                      rebound.opacity > 0.1 else { fail("missing spring overshoot \(String(describing: plate.presentation()?.transform.m11))") }
                let scale = rebound.transform.m11
                action.highlight(true)
                let press = plate.animation(forKey: motion.prefix + "transform.scale") as? CABasicAnimation
                check(abs((press?.fromValue as? CGFloat ?? 0) - scale) < 0.003, "press interrupted")
                print("GLM \(design) spring scale=\(compressed) -> \(scale)")
            }
            frame("pressed")
            action.highlight(false)
            guard let token = beginManualRefresh() else { fail("refresh start") }
            let pending: GLMIconAction = view(refresh)
            _ = bitmap(pending)
            check(!pending.isEnabled && !manualRefreshState.showsBusy && pending.accessibilityLabel() == "已接收刷新请求"
                  && (pending.layer?.borderWidth ?? 0) >= 1 && (pending.alphaValue < 1) != pending.material.increasedContrast,
                  "missing immediate refresh feedback")
            frame("accepted")
            wait(0.34)
            check(manualRefreshState.showsBusy && !button(refresh).isEnabled && button(refresh).alphaValue == 1, "busy")
            if moving {
                let spinner: NSProgressIndicator = view("GLMRole.footer.refreshSpinner")
                check(abs(spinner.frame.midY - button(refresh).bounds.midY) < 1, "busy alignment")
            }
            frame("busy")
            if design == .classic && moving { verifyInk(button(refresh)) }
            func change(_ fraction: Double) {
                guard let limit = usage.fiveHour?.limit else { fail("quota fixture") }
                usage.fiveHour?.remaining = fraction * limit
                usage.fiveHour?.used = (1 - fraction) * limit
                usage.fiveHour?.usedRatio = 1 - fraction
                rebuildPanel()
            }
            change(0.59)
            completeManualChannel(.quota, token: token)
            completeManualChannel(.slow, token: token)
            check(button(refresh).isEnabled && active(button(refresh), "borderColor") == moving, "receipt")
            check(lastPanelSnapshot?.quota.fiveHour.emphasized == true && bar().animatingFill == moving
                  && (bar().reveal.progress < 1) == moving, "receipt should start fill and glint together")
            if design == .flow {
                let mark: GLMFlowMark = view("GLMRole.flow.mark")
                check(mark.isIlluminated == (moving && !motion.increasedContrast), "refresh mark")
            }
            wait(motion.geometry + 0.07)
            print("GLM receipt fill=\(bar().displayedRemaining ?? -1) glint=\(bar().reveal.progress)")
            check(!bar().animatingFill && bar().displayedRemaining == 0.59
                  && (!moving || (0..<1).contains(bar().reveal.progress)), "short fill interrupted longer glint")
            invalidateManualRefreshSession()
            change(0.42)
            check(bar().animatingFill == moving, "same window fill")
            wait(0.06)
            let old = bar()
            let mid = old.displayedRemaining
            change(0.74)
            check(!old.animatingFill && (!moving || bar().displayedRemaining == mid), "fill interruption")
            planConnectionGeneration &+= 1
            change(0.66)
            check(!bar().animatingFill && bar().displayedRemaining == 0.66, "changed connection")
            toggleSpeed()
            root.layoutSubtreeIfNeeded()
            var measured = false
            for i in [2, 0, 1, 2] where i != speedStatsPeriod.rawValue {
                let choice = button("SpeedPeriod.\(i)")
                choice.scrollToVisible(choice.bounds)
                checkHit(choice)
                let priorX = view("GLMFlowPeriodLens", as: GLMPeriodLens.self).displayedX
                onSpeedPeriod(choice)
                let current = button("SpeedPeriod.\(i)")
                checkHit(current)
                let lens: GLMPeriodLens = view("GLMFlowPeriodLens")
                check(speedStatsPeriod.rawValue == i && active(lens, "borderWidth") == moving, "period feedback")
                if moving {
                    check(abs(lens.displayedX - priorX) < 1, "period jumped \(priorX) -> \(lens.displayedX)")
                    if !measured {
                        wait(0.06)
                        let x = lens.displayedX
                        print("GLM \(design) period x=\(priorX) -> \(x) -> \(lens.frame.midX)")
                        check(abs(x - priorX) > 1 && abs(x - lens.frame.midX) > 1, "period presentation")
                        measured = true
                    }
                }
            }
            frame("period")
            showCardSettings()
            guard let editor = cardSettingsEditor else { fail("settings") }
            for _ in 0..<2 {
                editor.move(.quota, direction: .down)
                let up = button("CardMoveUp.quota")
                checkHit(up)
                check(up.sendAction(up.action, to: up.target) && editor.layout.order.first == .quota, "sort")
            }
            frame("settings")
            finishCardSettings()
            if let quota = panelCardView(.quota) { quota.scrollToVisible(quota.bounds) }
            motion.cancel(in: root)
            GLMFlowMotion.$suppressMotion.withValue(true) {
                returnFromSettings()
                if design == .flow {
                    toggleFlowDetails()
                    toggleFlowDetails()
                }
                let logo = findPanelView(root, identifier: "GLMRole.flow.mark") as? GLMFlowMark
                check(logo?.isIlluminated != true && folds().isEmpty && panelCardView(.quota).flatMap(depth) == nil,
                      "reduced decorations")
                change(0.32)
                button(refresh).highlight(true)
                check(view(refresh, as: GLMIconAction.self).press == nil, "reduced press")
                button(refresh).highlight(false)
                check(!bar().animatingFill && bar().displayedRemaining == 0.32 && chart().reveal.progress == 1
                      && !active(panelHeaderSlot, "opacity") && !active(button(refresh), "borderWidth"), "reduced motion")
                change(0.66)
            }
            returnFromSettings()
            check((bar().reveal.progress < 1) == moving, "missing transition before close")
            popoverWillClose(Notification(name: NSPopover.willCloseNotification))
            let stopped = findPanelView(root, identifier: "GLMRole.flow.mark") as? GLMFlowMark
            check(stopped?.isIlluminated != true && folds().isEmpty && panelCardView(.quota).flatMap(depth) == nil
                  && bar().reveal.progress == 1, "close cleanup")
            wait(0.12)
            check(chart().reveal.progress == 1 && bar().reveal.progress == 1 && !active(panelHeaderSlot, "opacity"),
                  "motion cleanup")
            print("GLM motion: PASS \(design) \(panelContentWidth)pt \(backgroundStyle) active=\(moving)")
        }
        exit(0)
    }
}
