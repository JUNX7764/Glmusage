import Foundation

// MARK: - 面板内容快照（L1 无变化跳过重建 / L2 逐卡增量的比较基准）
//
// 口径（2026-11-21 面板性能加固）：
// - 快照字段 = buildPanel 实际渲染的最终展示值：除流光的官方窗口边界用于防止跨周期插值，其余 Date 先转成展示字符串
//   （Fmt 系列，分钟粒度），连续比例量化为档位（进度条 0.5%、参考线 0.1%、颜色带取整百分比），
//   保证「快照相等 ⇔ 渲染内容相等」。分钟粒度意味着 lastOK/重置时间等至多每分钟
//   产生一次可感知差异，不会让 10s 刷新把快照每轮都打脏。
// - 全部显式字段 + Equatable；禁止 String(reflecting:) 深比较。
// - 结构层字段（卡片显隐/排序、设置页、更新按钮/确认/进度行、恢复入口、展开收起、
//   周期切换）单独归类：任一变化必须整棵重建，不走逐卡短路（containsStructuralChange）。
// - 所有子结构字段带默认值：memberwise 空初始化即可构造基线，供 --self-test 等价性断言。

struct GLMPanelSnapshot: Equatable {

    // MARK: 结构层（任一变化 → 整棵重建）

    /// 仅保存未由布局和统计卡持有的展开状态。
    struct Structure: Equatable {
        var tokenExpanded = true
        var modelExpandedWindows: Set<Int> = []
        var dailyExpanded = true
        var historyExpanded = true
    }

    struct Confirmation: Equatable {
        var tag: String
        var notes: String
    }

    var connection: UInt64 = 0
    var design = GLMPanelDesign.classic
    var flowDetails = false
    var flowPeakExpanded = false
    var layout = GLMPanelLayout.default
    var showingCardSettings = false
    var updateAvailable = false
    var updateProgressActive = false
    var updateConfirmation: Confirmation?
    var canCheckVersion: Bool { !isSecondaryPage && updateConfirmation == nil && !updateProgressActive }
    var updateButtonVisible: Bool { updateAvailable && canCheckVersion }
    var recoveryAction: GLMConnectionRecovery.Action = .none
    var structure = Structure()
    /// 生效背景、明暗与增强对比度；变化走逐卡/头底增量，不属于布局结构变化。
    var material = GLMPanelMaterial.solid

    // MARK: 头部 / 底部（局部更新单元）
    var versionHint: String {
        BuildInfo.version + (updateAvailable ? " · 有新版本，点击查看更新说明" : " · 点击检查更新")
    }

    var planTier: GLMPlanTier = .unknown
    var planPillTooltip: String?
    var accountEmail: String?
    var accountEmailIsZCode = false
    var updateMessage: String?
    // 底栏单行化（2026-11-22）：quotaLastOKText = 主额度（7 天窗口）成功时间展示文案，
    // 空串 = 无数据（底栏显示「—」）；refreshInFlight 仅手动刷新在飞为 true，
    // 自动 10s 轮询不置位。修复连接时也要显示失败信号。
    var quotaFailure: String?
    var flowFailure: GLMRefreshFailureItem?
    var quotaLastOKText = ""
    var refreshInFlight = false       // 逻辑在飞：立即禁用按钮
    var refreshBusy = false           // 视觉忙碌：延迟 200ms，快速完成不闪转圈
    var staticBusyIndicator = false
    var refreshReceipt: GLMRefreshReceipt?
    var failureSummary: GLMRefreshFailureSummary?
    var showingFailureDetails = false
    var isSecondaryPage: Bool { showingCardSettings || showingFailureDetails }

    // MARK: 剩余额度

    struct QuotaCard: Equatable {
        struct Window: Equatable {
            var cycle: GLMFlowQuotaID?
            var kind = GLMQuotaWindowKind.fiveHour
            var percentText = "—"
            var muted = false
            var emphasized = false
            var bandPercent = -1              // 颜色档判别值：Int((remaining*100).rounded())，与 GLMRemainingColor.color 同判据
            var barFill: Int?                 // 进度条填充 0…200（0.5% 量化）；nil = 无数据不画
            var pacePermille: Int?            // 剩余时间占整个窗口的千分比
            var resetText = "时间未知"
            var resetOriginalText: String?
            var resetPhase = GLMQuotaResetPhase.unknown
            var comparison: GLMQuotaComparison? // 仅新鲜、无 warning 且官方 reset 有效的精确百分比窗口
            var remainingLine: String?        // nil = 「暂无数据」
            var errorLine: String?
            var warningLine: String?
            var staleLine: String?
            var lastOKLine: String?           // 连接恢复期的「上次更新」

            /// 只依据本窗口的官方重置时间。峰谷折扣已体现在剩余积分中。
            static func pace(for entry: LimitEntry, now: Date, fresh: Bool,
                             kind: GLMQuotaWindowKind? = nil) -> Int? {
                let duration = (kind ?? (entry.isFiveHour ? .fiveHour : .sevenDay)).duration
                guard fresh, let seconds = entry.reset?.timeIntervalSince(now),
                      seconds > 0, seconds <= duration else { return nil }
                return Int((seconds / duration * 1000).rounded())
            }

            var persistentPaceWarning: String? {
                comparison?.persistentWarning(resetPhase: resetPhase)
            }

            var interactionDetail: String? {
                guard persistentPaceWarning == nil else { return nil }
                return comparison?.detailText
            }

            var barHint: String {
                if resetPhase == .elapsed { return "等待重置确认" }
                guard barFill != nil else { return "剩余额度未知" }
                let remaining = (muted ? "上次剩余 " : "剩余 ") + percentText
                guard let pacePermille else { return remaining + "，匀速参考暂不可用" }
                let reference = (pacePermille + 5) / 10
                let hint = remaining + "，匀速参考 \(reference)%"
                // 与主行显示精度一致，<1% 不能当作 0% 或 1% 比较。
                guard let percent = Int(percentText.dropLast()) else { return hint }
                let difference = percent - reference
                if difference == 0 { return hint + "，与参考持平" }
                return hint + "，比参考\(difference > 0 ? "多" : "少") \(abs(difference)) 个百分点"
            }
        }
        var fiveHour = Window()
        var week = Window(kind: .sevenDay)
        var subscriptionLine: String?
        var subscriptionErrorLine: String?
        var subscriptionStaleLine: String?
    }

    // MARK: 峰谷卡

    struct PeakCard: Equatable {
        var isPeak = false
        var badge = ""
        var discount = ""
        var nextLabel = ""
        var nextTime = ""
    }

    // MARK: 重置卡

    struct ResetCardsCard: Equatable {
        struct Row: Equatable {
            var name: String
            var detail: String
            var warning: Bool
            var urgent = false
            var old = false
        }
        var countText: String?                // 两类都成功且新鲜才能报告可用总数
        var emptyText: String?
        var loginGuidance: String?
        var canExpand = false
        var expanded = false
        var useButtonDisabledReason: String?
        var summary: Row?
        var rows: [Row] = []
        var statusLines: [String] = []        // 即使多项失败合并，各卡仍保留上次成功时间
        var errorLines: [String] = []
        var useButtonEnabled = false
    }

    // MARK: 折叠标题

    /// 折叠标题右侧的读数。速度单独保留模型名，窄面板只压缩它，周期和速度始终可见。
    enum SectionSummary: Equatable {
        case text(String)
        case speed(period: String, model: String, value: String)

        var description: String {
            switch self {
            case .text(let text): return text
            case let .speed(period, model, value): return "\(period) · \(model) \(value)"
            }
        }
    }

    // MARK: 用量情况卡

    struct UsageCard: Equatable {
        struct Model: Equatable {
            var name: String
            var tokensText: String
            var share: Double?
        }
        struct Window: Equatable {
            var totalTokensText = "--"
            var totalCallsText = "--"
            var sourceDetail: String?
            var models: [Model] = []
            var errorLine: String?
            var staleLine: String?
            var lastOKLine: String?

            var isOutdated: Bool { errorLine != nil || staleLine != nil || lastOKLine != nil }
        }
        var pendingLine: String?
        var today = Window()
        var sevenDays = Window()
        var thirtyDays = Window()

        var summary: SectionSummary {
            if pendingLine != nil || today.isOutdated { return .text("今日未更新") }
            if sevenDays.isOutdated || thirtyDays.isOutdated { return .text("部分未更新") }
            return .text(today.totalTokensText == "--" ? "今日暂无数据" : "今日 · \(today.totalTokensText) Token")
        }
    }

    // MARK: 每日用量卡

    struct DailyCard: Equatable {
        var visibleDays = 30
        var buckets: [GLMDayBucket]?
        var selectedIndex: Int?
        var baselineDay: Date?
        var pendingNote = false
    }

    // MARK: 额度周期回顾卡

    struct HistoryCard: Equatable {
        var records: [GLMQuotaCycleRecord] = []
        var browser = GLMQuotaHistoryBrowser()
        var pending = false
        var status: String?
    }

    // MARK: MCP 工具卡

    struct MCPCard: Equatable {
        var searchShare: Double?
        var rows: [StatsCard.Row] = []
        var countText: String?
        var contentLine: String?              // nil = 收起（展开收起走结构层，此处冗余记录便于核对）
        var errorLine: String?
        var staleLine: String?
        var lastOKLine: String?

        var summary: SectionSummary {
            let outdated = errorLine != nil || staleLine != nil || lastOKLine != nil
            let value = outdated ? "未更新" : countText ?? "暂无数据"
            return .text("近 30 天 · \(value)")
        }
    }

    // MARK: 模型速度 / 缓存命中卡

    struct StatsCard: Equatable {
        var hitRate: Double?
        var period = GLMLocalModelStats.Period.sevenDays
        var errorLine: String?
        var summary: SectionSummary?
        var contentLine: String?              // 空窗口文案（「今日样本不足」等）
        var rows: [Row] = []
        struct Row: Equatable {
            var name: String
            var statA: String
            var statB: String
            var ratio: Double?
        }

        func foldedSummary(for id: GLMPanelCardID, snapshot: GLMLocalModelStats.Snapshot?) -> SectionSummary {
            func text(_ value: String) -> SectionSummary { .text("\(period.label) · \(value)") }
            guard errorLine == nil else { return text("未更新") }
            guard let snapshot else { return text("暂无数据") }
            if id == .speed {
                // 按用量顺序取第一个有本机有效样本的模型。
                for row in snapshot.rows where row.decodeSamples > 0 {
                    let value = GLMLocalModelStats.speedStat(row).speed
                    if value != "—" { return .speed(period: period.label, model: row.name, value: value) }
                }
                return text("样本不足")
            }
            guard let overall = snapshot.overall, overall.inputTokens > 0 else { return text("暂无数据") }
            guard let rate = overall.cacheHitRate else { return text("暂无缓存活动") }
            return text("本机 " + Fmt.pct(rate))
        }
    }

    var quota = QuotaCard()
    var peak = PeakCard()
    var resetCards = ResetCardsCard()
    var usage = UsageCard()
    var daily = DailyCard()
    var history = HistoryCard()
    var mcp = MCPCard()
    var speed = StatsCard()
    var cache = StatsCard()

    // MARK: 渲染判别值（快照构造与 --self-test 共用同一公式）

    /// 额度余量的量化判别值：band = 颜色档取整百分比（GLMRemainingColor.color 判据），
    /// fill = 进度条填充 0…200（0.5% 量化，亚档位漂移视为同一画面）。
    static func quantizedRatio(_ remaining: Double) -> (band: Int, fill: Int) {
        (Int((remaining * 100).rounded()), Int((max(0, min(1, remaining)) * 200).rounded()))
    }

    // MARK: 分类比较

    /// 结构性变化：布局/设置页/更新按钮/更新确认/进度行/恢复入口/展开收起/周期切换。
    /// 任一成立必须整棵重建，不得逐卡短路。
    func containsStructuralChange(to other: GLMPanelSnapshot) -> Bool {
        connection != other.connection || design != other.design || flowDetails != other.flowDetails
            || layout != other.layout
            || showingCardSettings != other.showingCardSettings
            || showingFailureDetails != other.showingFailureDetails
            || (showingFailureDetails && failureSummary != other.failureSummary)
            || updateProgressActive != other.updateProgressActive
            || updateConfirmation != other.updateConfirmation
            || updateButtonVisible != other.updateButtonVisible
            || recoveryAction != other.recoveryAction
            || structure != other.structure
            || speed.period != other.speed.period
            || cache.period != other.cache.period
    }

    /// 指定卡的内容子快照是否变化（逐卡增量更新单位）
    func cardDiffers(from other: GLMPanelSnapshot, id: GLMPanelCardID) -> Bool {
        if material != other.material { return true }
        switch id {
        case .quota: return quota != other.quota
        case .peak: return peak != other.peak || flowPeakExpanded != other.flowPeakExpanded
        case .resetCards: return resetCards != other.resetCards
        case .usage: return usage != other.usage
        case .daily: return daily != other.daily || (isFlow && flowTodayCalls != other.flowTodayCalls)
        case .history: return history != other.history
        case .mcp: return mcp != other.mcp
        case .speed: return speed != other.speed
        case .cache: return cache != other.cache
        }
    }
}

// GLMQuotaHistoryBrowser 已在 GLMQuotaCycleHistory.swift 声明 Equatable（同模块合成）。
