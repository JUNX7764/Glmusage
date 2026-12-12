import Foundation

// MARK: - 峰谷时段（新版积分制）
//
// 官方规则（docs.bigmodel.cn/cn/coding-plan/overview）：
//   高峰 = 周一~周五 14:00–18:00（北京时间 UTC+8），积分全价抵扣；
//   其余时间（含周末全天）= 非高峰，积分 5 折抵扣。
//   （老版 V1/V2 套餐的 3 倍/1 倍口径不适用于积分制账号）

enum Peak {
    static let tz = TimeZone(identifier: "Asia/Shanghai")!

    private static let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c
    }()

    /// 下一个高峰开始时刻（跳过周末）
    static func nextPeakStart(_ date: Date) -> Date {
        let today = cal.startOfDay(for: date)
        let h = cal.component(.hour, from: date)
        var day = today
        for _ in 0..<7 {
            let dc = cal.dateComponents([.weekday], from: day)
            if (2...6).contains(dc.weekday!), day > today || h < 14 {
                return cal.date(bySettingHour: 14, minute: 0, second: 0, of: day)!
            }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        return date
    }

    /// 高峰时刻判定（工作日 14:00–18:00）；evaluate 与面板 display 共用
    private static func isPeakMoment(_ c: DateComponents) -> Bool {
        (2...6).contains(c.weekday!) && c.hour! >= 14 && c.hour! < 18
    }

    /// 与峰谷判定同一时区（Asia/Shanghai）的「MM-dd HH:mm」：系统时区非 +8 时，
    /// 避免「今天 14:00」的判定与时刻文案用两套时区自相矛盾
    private static let dayTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f
    }()

    /// 目标时刻落在今天/明天时用相对表述，否则「MM-dd HH:mm」；文案口径与 evaluate 现有输出一致
    private static func relativeDayText(_ target: Date, time: String, at date: Date) -> String {
        if cal.isDate(target, inSameDayAs: date) { return "今天 \(time)" }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: date), cal.isDate(target, inSameDayAs: tomorrow) {
            return "明天 \(time)"
        }
        return dayTimeFmt.string(from: target)
    }

    /// emoji：🔥 高峰 ＞ 无（普通非高峰不占宽度）
    static func evaluate(at date: Date = Date()) -> (emoji: String?, line: String) {
        let c = cal.dateComponents([.year, .month, .day, .hour, .weekday], from: date)
        let peak = isPeakMoment(c)

        let npText = relativeDayText(nextPeakStart(date), time: "14:00", at: date)

        let emoji = peak ? "🔥" : nil
        let line = peak
            ? "🔥 高峰期 · 积分全价（18:00 后恢复 5 折）"
            : "⚡ 非高峰 · 积分 5 折（下个高峰 \(npText)）"
        return (emoji, line)
    }

    /// 面板峰谷卡的结构化展示数据：与 evaluate 共用同一套判定与时间措辞
    struct Display {
        let isPeak: Bool
        let badge: String        // 非高峰 / 高峰中
        let discount: String     // 5 折 / 原价
        let nextLabel: String    // 下次高峰开始 / 下次非高峰开始
        let nextTime: String     // 今天 14:00 / 明天 14:00 / 11-09 14:00 / 今天 18:00
    }

    static func display(at date: Date = Date()) -> Display {
        let c = cal.dateComponents([.year, .month, .day, .hour, .weekday], from: date)
        if isPeakMoment(c) {
            // 高峰窗口固定 14:00–18:00，结束时刻即当天 18:00（与 evaluate 文案「18:00 后恢复 5 折」同源）
            let end = cal.date(bySettingHour: 18, minute: 0, second: 0, of: date)!
            return Display(isPeak: true, badge: "高峰中", discount: "原价",
                           nextLabel: "下次非高峰开始", nextTime: relativeDayText(end, time: "18:00", at: date))
        }
        return Display(isPeak: false, badge: "非高峰", discount: "5 折",
                       nextLabel: "下次高峰开始", nextTime: relativeDayText(nextPeakStart(date), time: "14:00", at: date))
    }
}
