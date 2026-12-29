import AppKit

extension AppDelegate {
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
        func verifyInk(_ control: NSButton) {
            checkHit(control)
            let image = bitmap(control)
            let scale = CGFloat(image.pixelsWide) / control.bounds.width
            let pad = Int(5 * scale) // 避开 28pt 高玻璃按钮的圆角描边，保留图标和字形。
            func rgb(_ x: Int, _ y: Int) -> SIMD4<Double> {
                guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { fail("color") }
                let a = c.alphaComponent
                return SIMD4(c.redComponent * a, c.greenComponent * a, c.blueComponent * a, a)
            }
            let background = rgb(pad, image.pixelsHigh / 2)
            var ink = CGRect.null
            var columns = Set<Int>()
            for y in pad..<(image.pixelsHigh - pad) {
                for x in pad..<(image.pixelsWide - pad) {
                    let delta = rgb(x, y) - background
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
            check(!ink.isNull && abs(dx) <= 1.25 && abs(dy) <= 1.25 && (3...8).contains(gap),
                  "icon + text group \(control.title) \(ink), gap=\(gap)")
        }
        let details = "GLMRole.footer.details"
        let refresh = "GLMRole.footer.refresh"
        for design in [GLMPanelDesign.flow, .classic] {
            if design != panelDesign {
                let item = NSMenuItem()
                item.representedObject = design.rawValue
                selectDesign(item)
            } else {
                presentPanelContent()
            }
            check(panelDesign == design, "design switch")
            guard let card = panelCardView(.quota) else { fail("missing quota") }
            if !motion.solid && !motion.increasedContrast {
                check(active(card.content, "opacity") == moving && active(panelFooterSlot, "opacity") == moving,
                      "opening layer sequence")
            }
            let daily = chart()
            check((daily.reveal.progress < 1) == moving && (bar().reveal.progress < 1) == moving, "plot entrance")
            wait(0.27)
            let intermediate = daily.reveal.progress
            check(!moving || (intermediate > 0 && intermediate < 1), "missing chart frame \(intermediate)")
            print("GLM \(design) daily frame=\(intermediate), quota frame=\(bar().reveal.progress)")
            frame("wave")
            wait(motion.glint)
            check(daily.reveal.progress == 1 && bar().reveal.progress == 1, "reveal did not finish")
            frame("settled")
            if design == .flow {
                verifyInk(button(details))
                for _ in 0..<5 {
                    let wasSummary = lastPanelSnapshot?.flowSummary
                    let action = button(details)
                    checkHit(action)
                    check(action.sendAction(action.action, to: action.target), "details action")
                    let current = button(details)
                    check(lastPanelSnapshot?.flowSummary != wasSummary && active(current, "borderWidth") == moving,
                          "rapid expand or collapse")
                    checkHit(current)
                }
                wait(motion.geometry + 0.05)
                verifyInk(button(details))
                frame("details")
            } else {
                verifyInk(button(refresh))
            }
            let action = button(refresh)
            action.highlight(true)
            check(active(action, "borderWidth") == moving, "press")
            checkHit(action)
            action.highlight(false)
            guard let token = beginManualRefresh() else { fail("refresh start") }
            wait(0.34)
            check(manualRefreshState.showsBusy && !button(refresh).isEnabled, "busy")
            if moving {
                let spinner: NSProgressIndicator = view("GLMRole.footer.refreshSpinner")
                check(abs(spinner.frame.midY - button(refresh).bounds.midY) < 1, "busy alignment")
            }
            frame("busy")
            if design == .classic && moving { verifyInk(button(refresh)) }
            completeManualChannel(.quota, token: token)
            completeManualChannel(.slow, token: token)
            check(button(refresh).isEnabled && active(button(refresh), "borderColor") == moving, "receipt")
            invalidateManualRefreshSession()
            func change(_ fraction: Double) {
                guard let limit = usage.fiveHour?.limit else { fail("quota fixture") }
                usage.fiveHour?.remaining = fraction * limit
                usage.fiveHour?.used = (1 - fraction) * limit
                usage.fiveHour?.usedRatio = 1 - fraction
                rebuildPanel()
            }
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
            for i in [2, 0, 1, 2] where i != speedStatsPeriod.rawValue {
                let choice = button("SpeedPeriod.\(i)")
                choice.scrollToVisible(choice.bounds)
                checkHit(choice)
                onSpeedPeriod(choice)
                let current = button("SpeedPeriod.\(i)")
                checkHit(current)
                let lens: GLMPeriodLens = view("GLMFlowPeriodLens")
                check(speedStatsPeriod.rawValue == i && active(lens, "borderWidth") == moving, "period feedback")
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
            motion.cancel(in: root)
            GLMFlowMotion.$suppressMotion.withValue(true) {
                presentPanelContent()
                change(0.32)
                button(refresh).highlight(true)
                button(refresh).highlight(false)
                check(!bar().animatingFill && bar().displayedRemaining == 0.32 && chart().reveal.progress == 1
                      && !active(panelHeaderSlot, "opacity") && !active(button(refresh), "borderWidth"), "reduced motion")
                change(0.66)
            }
            presentPanelContent()
            motion.cancel(in: root)
            check(chart().reveal.progress == 1 && bar().reveal.progress == 1 && !active(panelHeaderSlot, "opacity"),
                  "motion cleanup")
            print("GLM motion: PASS \(design) \(panelContentWidth)pt \(backgroundStyle) active=\(moving)")
        }
        exit(0)
    }
}
