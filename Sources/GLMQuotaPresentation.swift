import Foundation

enum GLMQuotaResetPhase: Equatable {
    case unknown
    case scheduled
    case approaching
    case elapsed
}

struct GLMQuotaResetPresentation: Equatable {
    let phase: GLMQuotaResetPhase
    let text: String
    let originalTime: String
}

struct GLMQuotaComparison: Equatable {
    let remainingPercent: Int
    let referencePercent: Int
    let pacePermille: Int
    let allowanceText: String

    var difference: Int { remainingPercent - referencePercent }
    var fraction: Double { Double(pacePermille) / 1_000 }
    var statusText: String {
        if difference == 0 { return "进度正常" }
        return difference > 0 ? "节余 \(difference)%" : "超前消耗 \(-difference)%"
    }
    var detailText: String { allowanceText + " · " + statusText }

    /// Codex 规则：当前窗口低余量且消耗超前时常驻；临近重置的一小时不再叠加警告。
    func persistentWarning(resetPhase: GLMQuotaResetPhase) -> String? {
        guard remainingPercent < 20, difference < 0, resetPhase != .approaching else { return nil }
        return detailText
    }
}

/// 额度详情与重置时间的纯展示逻辑。只消费官方剩余比例和官方 reset，不从 Token 反推、不二次打折。
enum GLMQuotaPresentation {
    static func allowanceText(remainingPercent: Int, kind: GLMQuotaWindowKind) -> String? {
        guard (0...100).contains(remainingPercent) else { return nil }
        if remainingPercent == 0 { return "本轮额度已用完" }
        return "还可用 " + timeText(kind.duration * Double(remainingPercent) / 100)
    }

    static func comparison(percentText: String, pacePermille: Int?, kind: GLMQuotaWindowKind,
                           resetPhase: GLMQuotaResetPhase) -> GLMQuotaComparison? {
        guard let pacePermille, (0...1_000).contains(pacePermille),
              resetPhase == .scheduled || resetPhase == .approaching,
              percentText.hasSuffix("%"),
              let remaining = Int(percentText.dropLast()), (0...100).contains(remaining),
              let reference = Optional((pacePermille + 5) / 10),
              let allowance = allowanceText(remainingPercent: remaining, kind: kind) else { return nil }
        return GLMQuotaComparison(remainingPercent: remaining, referencePercent: reference,
                                  pacePermille: pacePermille, allowanceText: allowance)
    }

    static func resetPresentation(_ reset: Date?, now: Date, fresh: Bool = true,
                                  calendar: Calendar = .autoupdatingCurrent) -> GLMQuotaResetPresentation? {
        guard let reset else { return nil }
        let remaining = reset.timeIntervalSince(now)
        guard remaining.isFinite else { return nil }
        let originalTime = Fmt.weekDayTime(reset) + " 重置"
        if remaining <= 0 {
            return .init(phase: .elapsed, text: "已到重置时间", originalTime: originalTime)
        }
        let displayTime: String
        if calendar.isDate(reset, inSameDayAs: now) {
            displayTime = "今天 \(Fmt.time(reset))"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(reset, inSameDayAs: tomorrow) {
            displayTime = "明天 \(Fmt.time(reset))"
        } else {
            displayTime = Fmt.weekDayTime(reset)
        }
        if fresh && remaining <= 3_600 {
            let minutes = Int(ceil(remaining / 60))
            let interval = minutes == 60 ? "1 小时后重置" : "\(minutes) 分钟后重置"
            return .init(phase: .approaching, text: "\(interval) · \(displayTime)", originalTime: originalTime)
        }
        return .init(phase: .scheduled, text: displayTime + " 重置", originalTime: originalTime)
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "不足 1 分钟" }
        let minutes = Int((seconds / 60).rounded())
        if minutes >= 1_440 {
            let hours = Int((seconds / 3_600).rounded())
            let rest = hours % 24
            return "\(hours / 24) 天" + (rest == 0 ? "" : " \(rest) 小时")
        }
        if minutes >= 360 { return "\(Int((seconds / 3_600).rounded())) 小时" }
        if minutes < 60 { return "\(minutes) 分钟" }
        let rest = minutes % 60
        return "\(minutes / 60) 小时" + (rest == 0 ? "" : " \(rest) 分")
    }
}
