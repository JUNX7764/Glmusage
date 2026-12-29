import Foundation

enum GLMManualRefreshChannel: Hashable {
    case quota, slow
}

/// 手动刷新会话的纯状态机。按钮锁定立即生效，视觉忙碌由独立延迟任务认领；
/// token 使超时、旧回调和新会话彼此隔离。timeout 只清状态，不产生成功结果。
struct GLMManualRefreshState {
    static let busyDelay: TimeInterval = 0.2
    static let timeout: TimeInterval = 20
    static let receiptDuration: TimeInterval = 2.0

    private(set) var latestToken: UInt64 = 0
    private(set) var activeToken: UInt64?
    private(set) var showsBusy = false
    private(set) var pending: Set<GLMManualRefreshChannel> = []

    var isActive: Bool { activeToken != nil }

    mutating func begin() -> UInt64 {
        latestToken &+= 1
        let token = latestToken
        activeToken = token
        showsBusy = false
        pending = [.quota, .slow]
        return token
    }

    @discardableResult
    mutating func revealBusy(token: UInt64) -> Bool {
        guard activeToken == token, !showsBusy else { return false }
        showsBusy = true
        return true
    }

    /// 返回 true 表示两个通道都已完成，本次会话可以结算回执。
    @discardableResult
    mutating func complete(_ channel: GLMManualRefreshChannel, token: UInt64) -> Bool {
        guard activeToken == token else { return false }
        pending.remove(channel)
        guard pending.isEmpty else { return false }
        activeToken = nil
        showsBusy = false
        return true
    }

    @discardableResult
    mutating func timeout(token: UInt64) -> Bool {
        guard activeToken == token else { return false }
        activeToken = nil
        showsBusy = false
        pending = []
        return true
    }

    mutating func invalidate() {
        latestToken &+= 1
        activeToken = nil
        showsBusy = false
        pending = []
    }
}

/// 同一截止时刻也可能换规格或用卡换轮。额度条和手动回执共用这份官方证据。
struct GLMQuotaWindowEvidence: Equatable {
    var level: String?
    var historyID: UUID?
    var awaitingReset = false
}

/// 回执的结算值包含未取整的官方余额。文案比较仍按面板显示精度。
struct GLMRefreshQuotaWindow: Equatable {
    let percentText: String
    let resetAt: Date
    let limit: Double
    var evidence = GLMQuotaWindowEvidence()
    var remaining: Double?
    var ratio: Double?

    func confirmsChange(from old: Self) -> Bool {
        if resetAt != old.resetAt || limit != old.limit { return true }
        if let level = evidence.level, let prior = old.evidence.level, level != prior { return true }
        if let id = evidence.historyID, let prior = old.evidence.historyID, id != prior { return true }
        return false
    }
}

struct GLMRefreshQuotaBaseline: Equatable {
    let connection: UInt64
    let fiveHour: GLMRefreshQuotaWindow?
    let week: GLMRefreshQuotaWindow?
    var retryingFailure = false
}

struct GLMRefreshReceipt: Equatable {
    let text: String
    let changedWindows: [GLMQuotaWindowKind]
    let settlement: GLMRefreshQuotaBaseline

    static func comparing(before: GLMRefreshQuotaBaseline, after: GLMRefreshQuotaBaseline,
                          hasFailures: Bool) -> GLMRefreshReceipt? {
        guard before.connection == after.connection, !hasFailures,
              let newFive = after.fiveHour, let newWeek = after.week,
              !newFive.evidence.awaitingReset, !newWeek.evidence.awaitingReset else { return nil }
        func receipt(_ text: String, _ changed: [GLMQuotaWindowKind] = []) -> Self {
            .init(text: text, changedWindows: changed, settlement: after)
        }
        // 失败前的缓存不能用来计算本次变化。两个窗口都恢复有效才显示成功。
        if before.retryingFailure { return receipt("刷新已恢复") }
        guard let oldFive = before.fiveHour, let oldWeek = before.week,
              !oldFive.evidence.awaitingReset, !oldWeek.evidence.awaitingReset else { return nil }
        if newFive.confirmsChange(from: oldFive) || newWeek.confirmsChange(from: oldWeek) {
            return receipt("额度窗口已更新")
        }
        // 等级或历史一端缺失时，仅确认刷新完成，不推断换轮或消耗差。
        if newFive.evidence != oldFive.evidence || newWeek.evidence != oldWeek.evidence {
            return receipt("刷新完成")
        }
        switch (oldFive.percentText != newFive.percentText, oldWeek.percentText != newWeek.percentText) {
        case (true, false): return receipt("5H \(oldFive.percentText) → \(newFive.percentText)", [.fiveHour])
        case (false, true): return receipt("7D \(oldWeek.percentText) → \(newWeek.percentText)", [.sevenDay])
        case (true, true): return receipt("额度已更新", [.fiveHour, .sevenDay])
        case (false, false): return receipt("额度无变化")
        }
    }
}

struct GLMRefreshFailureItem: Equatable {
    let category: String
    let error: String
    let lastSuccess: String?
}

struct GLMRefreshFailureSummary: Equatable {
    let items: [GLMRefreshFailureItem]
    let text: String
    let details: String

    static func sanitized(_ raw: String) -> String {
        let flattened = raw.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = flattened.lowercased()
        let sensitive = ["authorization", "x-bigmodel", "api_key", "api-key", "apikey",
                         "access_token", "refresh_token", "zcodejwttoken", "bearer "]
        if sensitive.contains(where: { lower.contains($0) }) { return "请求失败（敏感详情已隐藏）" }
        if flattened.isEmpty { return "未知错误" }
        return flattened.count <= 300 ? flattened : String(flattened.prefix(300)) + "…"
    }

    init?(items input: [GLMRefreshFailureItem]) {
        var unique: [GLMRefreshFailureItem] = []
        for item in input where !unique.contains(item) { unique.append(item) }
        guard unique.count > 1 else { return nil }
        items = unique
        let names = unique.map(\.category)
        let prefix = names.prefix(3).joined(separator: "、")
        text = "部分数据未更新（\(unique.count) 项）：" + prefix + (names.count > 3 ? " 等" : "")
        details = unique.map { item in
            let reason = Self.sanitized(item.error)
            return "\(item.category)：\(reason) · 最后成功 \(item.lastSuccess ?? "从未")"
        }.joined(separator: "\n")
    }
}
