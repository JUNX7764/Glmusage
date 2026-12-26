import Foundation

extension GLMOfflineRegression {
    static func testResetCardPresentation(now: Date) throws {
        typealias Display = GLMResetCardPresentation
        func check(_ valid: Bool, _ message: String) throws {
            if !valid { throw Failure(description: "reset expiry: " + message) }
        }
        func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }
        func single(_ seconds: TimeInterval) -> Display.Card {
            Display.make(fiveHour: .init(dates: [at(seconds)]), week: .init(dates: []), now: now)
        }
        let empty = Display.make(fiveHour: .init(dates: [at(-1), now]), week: .init(dates: []),
                                 now: now, expanded: true, canUse: true)
        try check(!empty.canExpand && !empty.useButtonEnabled && empty.emptyText == "暂无可用",
                  "expired or exactly due cards must be excluded")
        let partial = Display.make(fiveHour: .init(dates: nil), week: .init(dates: []), now: now)
        try check(partial.emptyText == nil && partial.summary?.name.contains("未知") == true && partial.countText == nil,
                  "missing card data treated as zero")
        try check(GLMOnceReport.cardsLine(ResetCards(fiveHour: nil, week: []), now: now) == "cards: 5h -- week x0"
                  && GLMOnceReport.cardsLine(ResetCards(fiveHour: [now], week: nil), now: now) == "cards: 5h x0 week --",
                  "CLI must distinguish missing inventory from a successful empty response")
        let ordinary = Display.make(fiveHour: .init(dates: [at(600_000)]), week: .init(dates: [at(400_000)]),
                                    now: now, canUse: true)
        try check(!ordinary.expanded && ordinary.rows.isEmpty && ordinary.summary?.detail.contains("周卡") == true
                  && ordinary.useButtonEnabled && ordinary.countText == "2 张", "cross-type nearest expiry")
        try check(single(72 * 3600 + 1).rows.isEmpty && single(72 * 3600).rows.first?.warning == true,
                  "72 hour boundary")
        try check(single(24 * 3600 + 1).rows.first?.urgent == false && single(24 * 3600).rows.first?.urgent == true,
                  "24 hour boundary")
        try check(single(3600).rows.first?.detail.contains("60 分钟") == true
                  && single(59).rows.first?.detail.contains("不足 1 分钟") == true,
                  "last hour/minute precision")
        let five = Display.Source(dates: [at(300_000), at(7200)])
        let week = Display.Source(dates: [at(600)])
        let auto = Display.make(fiveHour: five, week: week, now: now)
        try check(auto.expanded && auto.rows.map(\.name) == ["周卡", "5 小时卡", "5 小时卡"]
                  && auto.summary?.detail == "2 张临期", "multiple current expiries must automatically expand in order")
        let hidden = Display.make(fiveHour: five, week: week, now: now, expanded: false)
        try check(!hidden.expanded && hidden.rows.count == 1 && hidden.rows.first?.name == "周卡"
                  && hidden.summary?.detail == "2 张临期", "manual collapse must preserve the closest expiry")
        for other in [Display.Source(dates: [at(600)], stale: true),
                      Display.Source(dates: [at(600)], error: "unavailable"),
                      Display.Source(dates: [at(600)], awaitingInventory: true)] {
            let partial = Display.make(fiveHour: five, week: other, now: now)
            try check(!partial.expanded && partial.rows.count == 1 && partial.rows.first?.name == "5 小时卡",
                      "unverified stock must not trigger expansion or hide the only current expiry")
        }
        let shown = Display.make(fiveHour: five, week: week, now: now, expanded: true)
        try check(shown.expanded && !shown.useButtonEnabled && shown.rows.map(\.name) == ["周卡", "5 小时卡", "5 小时卡"],
                  "manual expansion and date order")
        let stale = Display.make(fiveHour: .init(dates: [at(600)], error: "Bearer fixture", lastOK: at(-100)),
                                 week: .init(dates: [at(100)], stale: true, lastOK: at(-999)),
                                 now: now, expanded: true)
        try check(stale.countText == nil && stale.statusLines.count == 2
                  && stale.statusLines.allSatisfy { $0.contains("最后成功") }
                  && stale.rows.count == 2 && stale.rows.allSatisfy { $0.old && !$0.warning }
                  && !stale.errorLines.joined().contains("fixture"), "outdated counts or leaked failure details")
        let unsupported = Display.make(fiveHour: five, week: week, now: now, expanded: true,
                                       loginUnsupported: true, canUse: true)
        try check(!unsupported.canExpand && !unsupported.useButtonEnabled && unsupported.rows.isEmpty,
                  "unsupported login must not offer resets")
        let cards = ResetCards(fiveHour: [at(300)], week: [now, at(24 * 3600), at(24 * 3600 + 1)])
        var afterUse = GLMResetInventoryState()
        let oldRequest = afterUse.revision
        afterUse.used(.week)
        var response = UsageData()
        response.resetCards = cards
        afterUse.received(response, revision: oldRequest)
        try check(afterUse.awaiting == [.week], "pre-use inventory resurrected an expiry notice")
        let inTransit = Display.make(fiveHour: .init(dates: []),
                                     week: .init(dates: [at(300)], awaitingInventory: true),
                                     now: now, canUse: true)
        try check(!inTransit.useButtonEnabled && inTransit.rows.isEmpty && inTransit.statusLines.first?.contains("待更新") == true,
                  "awaiting replacement inventory should not alert")
        let mixed = Display.make(fiveHour: five, week: .init(dates: [at(300)], awaitingInventory: true),
                                 now: now, expanded: true, canUse: true)
        try check(mixed.useButtonEnabled && afterUse.selectable(.week, in: cards, now: now).isEmpty
                  && afterUse.selectable(.fiveHour, in: cards, now: now) == [at(300)],
                  "only the type pending reconciliation must stop accepting new uses")
        response.weekCardsError = "unavailable"
        afterUse.received(response, revision: afterUse.revision)
        try check(afterUse.awaiting == [.week], "failed inventory re-enabled an expiry notice")
        response.weekCardsError = nil
        afterUse.received(response, revision: afterUse.revision)
        try check(afterUse.awaiting.isEmpty && afterUse.selectable(.week, in: cards, now: now).count == 2,
                  "fresh inventory should restore notices and exclude expired cards")
        let notice = Display.menuBarNotice(cards: cards, fiveHourFresh: false, weekFresh: true, now: now)
        try check(notice?.contains("1 张重置卡将在 24 小时内到期 · 周卡") == true
                  && Display.menuBarNotice(cards: cards, fiveHourFresh: false, weekFresh: false, now: now) == nil,
                  "menu bar must only alert on valid current cards within 24 hours")
    }
}
