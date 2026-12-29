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

/// 回执比较只接受已验证的官方额度展示读数；不从 Token 或赠送量反推。
struct GLMRefreshQuotaWindow: Equatable {
    let percentText: String
    let resetAt: Date
    let limit: Double
}

struct GLMRefreshQuotaBaseline: Equatable {
    let connection: UInt64
    let fiveHour: GLMRefreshQuotaWindow?
    let week: GLMRefreshQuotaWindow?
}

struct GLMRefreshReceipt: Equatable {
    let text: String
    let changedWindows: [GLMQuotaWindowKind]

    static func comparing(before: GLMRefreshQuotaBaseline, after: GLMRefreshQuotaBaseline,
                          hasFailures: Bool) -> GLMRefreshReceipt? {
        guard before.connection == after.connection, !hasFailures,
              let oldFive = before.fiveHour, let newFive = after.fiveHour,
              let oldWeek = before.week, let newWeek = after.week else { return nil }
        // 调整重置时间或换轮时两端不再属于同一窗口，不能把跨轮数值当成消耗差。
        if oldFive.resetAt != newFive.resetAt || oldWeek.resetAt != newWeek.resetAt
            || oldFive.limit != newFive.limit || oldWeek.limit != newWeek.limit {
            return .init(text: "额度窗口已更新", changedWindows: [])
        }
        var changes: [GLMRefreshReceipt] = []
        if oldFive.percentText != newFive.percentText {
            changes.append(.init(text: "5H \(oldFive.percentText) → \(newFive.percentText)",
                                 changedWindows: [.fiveHour]))
        }
        if oldWeek.percentText != newWeek.percentText {
            changes.append(.init(text: "7D \(oldWeek.percentText) → \(newWeek.percentText)",
                                 changedWindows: [.sevenDay]))
        }
        if changes.count == 1 { return changes[0] }
        return GLMRefreshReceipt(text: changes.isEmpty ? "额度无变化" : "额度已更新", changedWindows: changes.flatMap(\.changedWindows))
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
