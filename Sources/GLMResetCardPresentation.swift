import Foundation

/// 只处理已拉取的卡片。过期、临期、每类卡片的新鲜度共用同一时刻，
/// 展开或刷新显示均不读取凭据，也不触发用卡。
enum GLMResetCardPresentation {
    typealias Card = GLMPanelSnapshot.ResetCardsCard
    private static let soon: TimeInterval = 72 * 3600
    private static let urgent: TimeInterval = 24 * 3600

    struct Source {
        let dates: [Date]?
        var error: String?
        var stale = false
        var lastOK: Date?
        var awaitingInventory = false
        var fresh: Bool { dates != nil && error == nil && !stale && !awaitingInventory }
    }

    private struct Entry {
        let name: String
        let date: Date
        let fresh: Bool

        func row(now: Date) -> Card.Row {
            let seconds = date.timeIntervalSince(now)
            let warning = fresh && seconds <= soon
            let urgent = fresh && seconds <= GLMResetCardPresentation.urgent
            let expiry = warning ? shortTime(date, now: now) : Fmt.fullTime.string(from: date)
            let remaining = urgent ? " · " + countdown(seconds) : ""
            return Card.Row(name: fresh ? name : "\(name)（上次）", detail: "\(expiry) 到期\(remaining)",
                            warning: warning, urgent: urgent, old: !fresh)
        }
    }

    private static func shortTime(_ date: Date, now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "今天 " + Fmt.time(date) }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) { return "明天 " + Fmt.time(date) }
        return Fmt.dayTime(date)
    }

    /// 不向上取整，避免提示的剩余时间超出卡片实际有效期。
    private static func countdown(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes == 0 { return "不足 1 分钟" }
        if seconds <= 3600 { return "剩 \(minutes) 分钟" }
        let extra = minutes % 60
        return "剩 \(minutes / 60) 小时" + (extra == 0 ? "" : " \(extra) 分")
    }

    /// 可用卡跨种类按到期时间排列，旧记录仅供核对，不参与提醒。
    private static func entries(fiveHour: Source, week: Source, now: Date) -> [Entry] {
        let groups = [("5 小时卡", fiveHour), ("周卡", week)]
        return groups.flatMap { name, source in
            GLMFreshness.availableCards(source.dates ?? [], now: now)
                .map { Entry(name: name, date: $0, fresh: source.fresh) }
        }.sorted { $0.date < $1.date }
    }

    static func menuBarNotice(cards: ResetCards?, fiveHourFresh: Bool, weekFresh: Bool, now: Date) -> String? {
        let expiring = entries(fiveHour: Source(dates: fiveHourFresh ? cards?.fiveHour : nil),
                               week: Source(dates: weekFresh ? cards?.week : nil), now: now)
            .prefix { $0.date.timeIntervalSince(now) <= urgent }
        guard let first = expiring.first else { return nil }
        let row = first.row(now: now)
        return "\(expiring.count) 张重置卡将在 24 小时内到期 · \(row.name) \(row.detail)"
    }

    static func make(fiveHour: Source, week: Source, now: Date, expanded: Bool? = nil,
                     loginUnsupported: Bool = false, canUse: Bool = false) -> Card {
        var card = Card()
        guard !loginUnsupported else {
            card.loginGuidance = "请在 ZCode 的「使用统计 → 编程套餐」查看和使用"
            return card
        }
        let all = entries(fiveHour: fiveHour, week: week, now: now)
        let current = all.filter(\.fresh)
        let verified = fiveHour.fresh && week.fresh
        if verified && all.isEmpty {
            card.emptyText = "暂无可用"
            return card
        }
        if verified { card.countText = "\(all.count) 张" }
        let expiring = current.prefix { $0.date.timeIntervalSince(now) <= soon }
        card.canExpand = !all.isEmpty
        // 仅在没有手动选择时自动展开多张临期卡。旧库存和待核对的卡不触发展开。
        card.expanded = card.canExpand && (expanded ?? (expiring.count > 1))
        // 已确认用过的卡数只供核对，等待同一会话的新库存后才允许再次选择该卡种。
        card.useButtonEnabled = canUse && [fiveHour, week].contains { source in
            !source.awaitingInventory && source.dates?.contains(where: { $0 > now }) == true
        }

        var counts: [String] = []
        for (name, source) in [("5 小时卡", fiveHour), ("周卡", week)] {
            let count = all.filter { $0.name == name }.count
            if source.fresh { counts.append("\(name) \(count) 张") }
            else if count > 0 { counts.append("\(name) 上次 \(count) 张") }
            else { counts.append("\(name) 未知") }
            if source.awaitingInventory && source.error == nil {
                card.statusLines.append(name + "已使用，卡数待更新")
            } else if source.error != nil || source.stale {
                let last = source.lastOK.map { " · 最后成功 " + Fmt.lastOK($0) } ?? ""
                let state = source.error == nil ? "数据已过期" : "未更新"
                card.statusLines.append(name + state + last)
            }
            if let error = source.error {
                card.errorLines.append(name + "获取失败 · " + GLMRefreshFailureSummary.sanitized(error))
            }
        }
        let detail: String
        if !expiring.isEmpty {
            detail = "\(expiring.count) 张临期"
        } else if !card.expanded, let first = current.first {
            let date = Fmt.dayTick(first.date)
            detail = "\(first.name) \(date) " + (verified && all.count > 1 ? "先到期" : "到期")
        } else {
            detail = ""
        }
        card.summary = Card.Row(name: counts.joined(separator: " · "), detail: detail, warning: !expiring.isEmpty,
                                urgent: expiring.first.map { $0.date.timeIntervalSince(now) <= urgent } ?? false)
        if card.expanded { card.rows = all.map { $0.row(now: now) } }
        else if let nearest = expiring.first { card.rows = [nearest.row(now: now)] }
        return card
    }
}

/// 成功后，只有发起时间晚于该次用卡的有效响应，才能恢复对应类型的提醒。
struct GLMResetInventoryState {
    private(set) var revision: UInt64 = 0
    private(set) var awaiting = Set<ResetCardType>()

    func selectable(_ type: ResetCardType, in cards: ResetCards?, now: Date) -> [Date] {
        guard !awaiting.contains(type) else { return [] }
        let dates = type == .fiveHour ? cards?.fiveHour : cards?.week
        return GLMFreshness.availableCards(dates ?? [], now: now)
    }

    mutating func clearSession() {
        revision &+= 1
        awaiting.removeAll()
    }

    mutating func used(_ type: ResetCardType) {
        revision &+= 1
        awaiting.insert(type)
    }

    mutating func received(_ fresh: UsageData, revision request: UInt64) {
        guard request == revision else { return }
        if fresh.resetCards?.fiveHour != nil && fresh.fiveHourCardsError == nil { awaiting.remove(.fiveHour) }
        if fresh.resetCards?.week != nil && fresh.weekCardsError == nil { awaiting.remove(.week) }
    }
}

extension AppDelegate {
    func resetCountText(_ count: Int, for type: ResetCardType) -> String {
        let old = type == .fiveHour
            ? (fiveHourCardsStale || usage.fiveHourCardsError != nil)
            : (weekCardsStale || usage.weekCardsError != nil)
        return old || inventory.awaiting.contains(type) ? "上次读取 \(count) 张，请先核对" : "剩余 \(count) 张"
    }

    @objc func toggleResetDetails() {
        guard let card = lastPanelSnapshot?.resetCards, card.canExpand else { return }
        resetDetailsExpanded = !card.expanded
        rebuildPanel()
    }
}
