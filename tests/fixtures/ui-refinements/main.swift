import AppKit

private final class FlippedStack: NSStackView {
    override var isFlipped: Bool { true }
}

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

switch CommandLine.arguments.dropFirst().first {
case "dailyCorners":
    let rect = NSRect(x: 0, y: 0, width: 6, height: 20)
    let path = GLMPanelVisuals.dailyPath(in: rect, isZero: false)
    check(path.bounds == rect, "rounding must preserve width, height and baseline")
    check(path.contains(NSPoint(x: 0.1, y: 0.1)), "bottom remains square")
    check(!path.contains(NSPoint(x: 0.1, y: 19.9)), "top corner is rounded")
    let zero = GLMPanelVisuals.dailyPath(in: NSRect(x: 0, y: 0, width: 6, height: 2), isZero: true)
    check(zero.contains(NSPoint(x: 0.1, y: 1.9)), "zero-day marker remains rectangular")
    for height in [0.2, 1.0, 3.0] {
        let tiny = GLMPanelVisuals.dailyPath(in: NSRect(x: 0, y: 0, width: 6, height: height), isZero: false)
        check(tiny.bounds.minY >= 0 && tiny.bounds.maxY <= height + 0.0001, "short bars stay in bounds")
    }
    print("PASS: dailyCorners")
case "tokenTransition":
    check(GLMFlowMotion.speed == 0.75, "panel motion speed")
    for (scaled, base) in [(GLMFlowMotion.quick, 0.125), (GLMFlowMotion.content, 0.185),
                           (GLMFlowMotion.geometry, 0.245), (GLMFlowMotion.glint, 0.485),
                           (GLMTokenTransition.duration, 0.320)] {
        check(abs(scaled * 0.75 - base) < 0.00001, "0.75x time scale")
    }
    var s = GLMTokenTransition()
    s.set(100, at: 0, animated: true)
    check(s.display == 100 && !s.isAnimating, "first display snaps")
    s.set(200, at: 10, animated: true)
    check(s.isAnimating, "interaction animates")
    check(s.advance(at: 10) == 100, "starts at current value")
    let halfway = 10 + GLMTokenTransition.duration / 2
    let middle = s.advance(at: halfway)!
    check(abs(middle - 187.5) < 0.001, "cubic ease-out midpoint")
    s.set(50, at: halfway, animated: true)
    check(abs(s.display! - middle) < 0.001, "retarget without zero or jump")
    check(s.advance(at: halfway + GLMTokenTransition.duration + 0.001) == 50 && !s.isAnimating, "latest target wins")
    s.set(nil, at: 11, animated: true)
    check(s.display == nil && s.target == nil && !s.isAnimating, "missing cancels")
    s.set(0, at: 12, animated: true)
    check(s.display == 0 && !s.isAnimating, "recovery and zero are real values")
    s.set(1_000_000, at: 13, animated: false)
    check(s.display == 1_000_000 && !s.isAnimating, "reduce motion snaps")
    s.set(.nan, at: 14, animated: true)
    check(s.target == nil && !s.isAnimating, "nonfinite values do not animate")
    print("PASS: tokenTransition")
case "deltaChip":
    let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    for value in ["+100.0%", "-22.5%", "持平", "新增 9.99B", "数据不足"] {
        let size = GLMDeltaChip.size(for: value, font: font)
        check(size.height == 20 && size.width > 12, "chip has text and padding")
    }
    check(!GLMDeltaChip.requiresTwoRows(halfWidth: 135, captionWidth: 40, chipWidth: 65), "normal width stays one row")
    check(GLMDeltaChip.requiresTwoRows(halfWidth: 105, captionWidth: 40, chipWidth: 77), "narrow long values must not truncate numbers")
    let chip = GLMDeltaChip(text: "+7.4%")
    check(chip.valueLabel.textColor?.isEqual(NSColor.labelColor) == true,
          "comparison value uses body color")
    check(chip.layer?.backgroundColor == nil, "comparison value has no soft-chip background")
    print("PASS: deltaChip")
case "quotaDots":
    for (kind, expected) in [(GLMQuotaWindowKind.fiveHour, 4), (.sevenDay, 6), (.generic30Day, 3)] {
        let dots = GLMQuotaBarGeometry.dotFrames(in: CGRect(x: 0, y: 0, width: 500, height: 8),
                                                 divisions: kind.divisions)
        check(dots.count == expected, "internal dot count")
        check(dots.allSatisfy { $0.width == 3.2 && $0.height == 3.2 }, "3.2pt dots")
    }
    check(GLMQuotaBarGeometry.internalDotFractions(divisions: 4) == [0.25, 0.5, 0.75],
          "30D has only quarter divisions")
    let dot = GLMQuotaBarGeometry.dotFrames(in: CGRect(x: 0, y: 0, width: 500, height: 8), divisions: 5)[0]
    let marker = GLMQuotaBarGeometry.markerFrame(width: 500, barY: 0, height: 14, pacePermille: 200)
    check(GLMQuotaBarGeometry.dot(dot, collidesWith: marker), "marker hides overlapping dot")
    check(abs(GLMQuotaBarGeometry.filledWidth(dot: dot, fillEnd: dot.midX) - 1.6) < 0.0001,
          "fill edge clips half of dot")
    let aheadGap = GLMQuotaBarGeometry.comparisonGapFrame(width: 200, remaining: 0.4,
        pacePermille: 600, showsDetail: true)
    check(aheadGap == CGRect(x: 80, y: 0, width: 40, height: 2), "ahead gap spans actual to reference")
    let savingGap = GLMQuotaBarGeometry.comparisonGapFrame(width: 200, remaining: 0.8,
        pacePermille: 600, showsDetail: true)
    check(savingGap == CGRect(x: 120, y: 0, width: 40, height: 2), "saving gap spans reference to actual")
    check(GLMQuotaBarGeometry.comparisonGapFrame(width: 200, remaining: 0.6,
        pacePermille: 600, showsDetail: true) == nil, "zero gap is hidden")
    check(GLMQuotaBarGeometry.comparisonGapFrame(width: 200, remaining: 0.8,
        pacePermille: 600, showsDetail: false) == nil, "gap follows hover/focus detail")
    check(GLMQuotaBarGeometry.comparisonGapFrame(width: 200, remaining: 0.8,
        pacePermille: nil, showsDetail: true) == nil, "invalid pace has no gap")
    print("PASS: quotaDots")
case "historyTrack":
    let column = NSRect(x: 20, y: 0, width: 43, height: 92)
    let zero = GLMPanelVisuals.historyBar(in: column, baseline: 31, usedPercent: 0)
    check(zero.track.width == 12 && zero.track.midX == column.midX, "one centered 12pt slot")
    check(zero.fill == nil, "0% does not fabricate usage")
    let half = GLMPanelVisuals.historyBar(in: column, baseline: 31, usedPercent: 50)
    check(abs(half.fill!.height / half.track.height - 0.5) < 0.0001, "fill is normalized")
    check(half.fill!.minY == half.track.minY && half.fill!.width == half.track.width, "fill shares baseline and x")
    let full = GLMPanelVisuals.historyBar(in: column, baseline: 31, usedPercent: 100)
    check(full.fill == full.track, "100% fills the slot")
    let tiny = GLMPanelVisuals.historyBar(in: column, baseline: 31, usedPercent: 0.4)
    check(tiny.fill!.height < 1, "tiny use is not inflated to a 2pt bar")
    check(GLMPanelVisuals.historyBar(in: column, baseline: 31, usedPercent: .nan).fill == nil, "nonfinite does not fill")
    print("PASS: historyTrack")
case "distinctSymbols":
    check(GLMPanelVisuals.dailySymbol != GLMPanelVisuals.historySymbol, "history and daily must differ")
    check(GLMPanelVisuals.dailySymbol == "chart.bar", "keep daily identity")
    check(GLMPanelVisuals.historySymbol == "clock.arrow.circlepath", "history means cycles")
    check(NSImage(systemSymbolName: GLMPanelVisuals.historySymbol, accessibilityDescription: nil) != nil,
          "history symbol exists on this runtime")
    print("PASS: distinctSymbols")
case "readingAnchor":
    let stack = FlippedStack(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
    let a = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    let b = NSView(frame: NSRect(x: 0, y: 108, width: 300, height: 120))
    let c = NSView(frame: NSRect(x: 0, y: 236, width: 300, height: 100))
    for view in [a, b, c] { stack.addSubview(view) }
    let clip = NSClipView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    clip.bounds = NSRect(x: 0, y: 138, width: 300, height: 100)
    let position = GLMPanelReadingPosition(stack: stack, cards: ["a": a, "b": b, "c": c], clip: clip)
    check(position.cardID == "b" && abs(position.distance + 30) < 0.001 && position.scrollY == 138,
          "first partially visible card and intra-card distance")
    b.frame.origin.y = 350
    check(abs(position.target(in: stack, cards: ["a": a, "b": b, "c": c]) - 380) < 0.001,
          "moved card restores the same card-local position")
    check(position.target(in: stack, cards: ["a": a, "c": c]) == 138,
          "hidden card falls back to old scroll Y")
    clip.bounds = NSRect(x: 0, y: 0, width: 300, height: 100)
    let top = GLMPanelReadingPosition(stack: stack, cards: ["a": a, "b": b, "c": c], clip: clip)
    check(top.cardID == nil && top.target(in: stack, cards: ["a": a, "b": b, "c": c]) == 0,
          "top position has no card anchor")
    b.frame = NSRect(x: 0, y: 350, width: 300, height: 20)
    check(position.target(in: stack, cards: ["b": b]) == 342,
          "shrunk card avoids clamping to an unrelated following card")
    print("PASS: readingAnchor")
case "refreshFeedback":
    var state = GLMManualRefreshState()
    let first = state.begin()
    check(state.isActive && !state.showsBusy && state.pending == [.quota, .slow], "immediate lock without visual busy")
    check(state.revealBusy(token: first) && !state.revealBusy(token: first), "busy reveal is token-claimed and idempotent")
    check(!state.complete(.quota, token: first) && state.isActive, "one channel must not finish the session")
    check(!state.complete(.slow, token: first + 99) && state.isActive, "stale token completed a channel")
    check(state.complete(.slow, token: first) && !state.isActive && !state.showsBusy, "dual-channel completion")
    let second = state.begin()
    check(!state.revealBusy(token: first) && state.activeToken == second, "old busy task touched new session")
    check(!state.timeout(token: first) && state.activeToken == second, "old timeout ended new session")
    check(state.timeout(token: second) && !state.isActive && state.pending.isEmpty, "timeout only unlocks state")
    let third = state.begin()
    state.invalidate()
    check(!state.complete(.quota, token: third) && !state.isActive, "invalidated callback remained effective")

    let reset = Date(timeIntervalSince1970: 1_800_100_000)
    func baseline(_ connection: UInt64, _ five: Int?, _ week: Int?, limit: Double = 100) -> GLMRefreshQuotaBaseline {
        GLMRefreshQuotaBaseline(connection: connection,
            fiveHour: five.map { GLMRefreshQuotaWindow(percentText: "\($0)%", resetAt: reset, limit: limit) },
            week: week.map { GLMRefreshQuotaWindow(percentText: "\($0)%", resetAt: reset, limit: limit) })
    }
    let before = baseline(7, 80, 60)
    check(GLMRefreshReceipt.comparing(before: before, after: baseline(7, 75, 60, limit: 200),
                                     hasFailures: false)?.text == "额度窗口已更新", "plan limit changed")
    check(GLMRefreshReceipt.comparing(before: before, after: baseline(7, 75, 60), hasFailures: false)?.text == "5H 80% → 75%",
          "single 5H receipt")
    check(GLMRefreshReceipt.comparing(before: before, after: baseline(7, 80, 55), hasFailures: false)?.text == "7D 60% → 55%",
          "single 7D receipt")
    check(GLMRefreshReceipt.comparing(before: before, after: before, hasFailures: false)?.text == "额度无变化",
          "unchanged receipt")
    check(GLMRefreshReceipt.comparing(before: before, after: baseline(7, 75, 55), hasFailures: false)?.text == "额度已更新",
          "multi-window receipt")
    check(GLMRefreshReceipt.comparing(before: before, after: baseline(8, 75, 60), hasFailures: false) == nil
          && GLMRefreshReceipt.comparing(before: before, after: baseline(7, nil, 60), hasFailures: false) == nil
          && GLMRefreshReceipt.comparing(before: before, after: baseline(7, 75, 60), hasFailures: true) == nil,
          "different connection, invalid window or failure must not produce a receipt")
    let fiveFailure = GLMRefreshFailureItem(category: "5H 额度", error: "Authorization: Bearer fixture-secret", lastSuccess: "12:00")
    let mcpFailure = GLMRefreshFailureItem(category: "MCP", error: "模拟失败", lastSuccess: nil)
    let summary = GLMRefreshFailureSummary(items: [fiveFailure, fiveFailure, mcpFailure])
    check(summary?.items.count == 2 && summary?.details.contains("敏感详情已隐藏") == true
          && summary?.details.contains("fixture-secret") == false && summary?.details.contains("Bearer") == false
          && summary?.details.contains("MCP：模拟失败 · 最后成功 从未") == true,
          "failure deduplication and sensitive-detail masking")
    check(GLMRefreshFailureSummary(items: [mcpFailure]) == nil, "single failure stays in its original card")
    print("PASS: refreshFeedback")
default:
    fputs("FAIL: unknown visual fixture\n", stderr); exit(1)
}
