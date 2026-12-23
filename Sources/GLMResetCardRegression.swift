import Foundation

extension GLMOfflineRegression {
    static func testResetCardPresentation(now: Date) throws {
        typealias Display = GLMResetCardPresentation
        func check(_ valid: Bool, _ message: String) throws {
            if !valid { throw Failure(description: "reset expiry: " + message) }
        }
        func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }
        func single(_ seconds: TimeInterval) -> Display.Card {
            Display.make(fiveHour: .init(dates: [at(seconds)]), week: .init(dates: []), now: now, expanded: nil)
        }
        let empty = Display.make(fiveHour: .init(dates: [at(-1), now]), week: .init(dates: []),
                                 now: now, expanded: true, canUse: true)
        try check(!empty.canExpand && !empty.useButtonEnabled && empty.emptyText == "暂无可用",
                  "expired or exactly due cards must be excluded")
        let partial = Display.make(fiveHour: .init(dates: nil), week: .init(dates: []), now: now, expanded: nil)
        try check(partial.emptyText == nil && partial.summary?.name.contains("未知") == true && partial.countText == nil,
                  "missing card data treated as zero")
        let ordinary = Display.make(fiveHour: .init(dates: [at(600_000)]), week: .init(dates: [at(400_000)]),
                                    now: now, expanded: nil, canUse: true)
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
        let auto = Display.make(fiveHour: five, week: week, now: now, expanded: nil)
        try check(auto.expanded && !auto.useButtonEnabled && auto.rows.map(\.name) == ["周卡", "5 小时卡", "5 小时卡"]
                  && auto.summary?.detail == "2 张临期", "automatic expansion and date order")
        let hidden = Display.make(fiveHour: five, week: week, now: now, expanded: false)
        try check(!hidden.expanded && hidden.rows.count == 1 && hidden.rows.first?.name == "周卡",
                  "collapsing must keep the earliest warning")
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
                                     now: now, expanded: nil)
        try check(inTransit.rows.isEmpty && inTransit.statusLines.first?.contains("待更新") == true,
                  "awaiting replacement inventory should not alert")
        response.weekCardsError = "unavailable"
        afterUse.received(response, revision: afterUse.revision)
        try check(afterUse.awaiting == [.week], "failed inventory re-enabled an expiry notice")
        response.weekCardsError = nil
        afterUse.received(response, revision: afterUse.revision)
        try check(afterUse.awaiting.isEmpty, "fresh inventory should restore notices")
        let notice = Display.menuBarNotice(cards: cards, fiveHourFresh: false, weekFresh: true, now: now)
        try check(notice?.contains("1 张重置卡将在 24 小时内到期 · 周卡") == true
                  && Display.menuBarNotice(cards: cards, fiveHourFresh: false, weekFresh: false, now: now) == nil,
                  "menu bar must only alert on valid current cards within 24 hours")
    }
}
