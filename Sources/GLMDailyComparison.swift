import Foundation

/// 每日图基准日纯状态：今日（未结束）和缺失日不可比较，有记录的真实 0 日可以比较。
struct GLMDailyComparisonState: Equatable {
    private(set) var baselineDay: Date?

    init(baselineDay: Date? = nil) { self.baselineDay = baselineDay }

    /// 未手选时跟随最新一天；滚动窗口换日时，已选日期不能随数组下标漂移。
    static func remappedSelection(_ index: Int?, from previous: [GLMDayBucket]?,
                                  to next: [GLMDayBucket], visibleDays: Int = .max) -> Int? {
        guard let index, let previous, previous.indices.contains(index) else { return nil }
        return next.suffix(visibleDays).firstIndex { $0.day == previous[index].day }
    }

    static func comparableAmount(_ bucket: GLMDayBucket, now: Date,
                                 calendar: Calendar = .autoupdatingCurrent) -> Double? {
        guard bucket.day < calendar.startOfDay(for: now),
              let tokens = bucket.tokens, tokens.isFinite, tokens >= 0 else { return nil }
        return tokens
    }

    static func difference(from baseline: GLMDayBucket, to current: GLMDayBucket,
                           now: Date, calendar: Calendar = .autoupdatingCurrent) -> Double? {
        guard let base = comparableAmount(baseline, now: now, calendar: calendar),
              let value = comparableAmount(current, now: now, calendar: calendar) else { return nil }
        return value - base
    }

    /// 同一天再次固定会取消；今日/缺失日拒绝成为基准，其余有效日替换旧基准。
    @discardableResult
    mutating func toggle(index: Int, buckets: [GLMDayBucket], now: Date,
                         calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard buckets.indices.contains(index) else { return false }
        let day = buckets[index].day
        if baselineDay == day {
            baselineDay = nil
            return true
        }
        guard Self.comparableAmount(buckets[index], now: now, calendar: calendar) != nil else { return false }
        baselineDay = day
        return true
    }

    @discardableResult
    mutating func cancel() -> Bool {
        guard baselineDay != nil else { return false }
        baselineDay = nil
        return true
    }

    /// 数据刷新后保留同一自然日；基准消失、变成今日或变缺失时立即取消。
    @discardableResult
    mutating func validate(buckets: [GLMDayBucket], now: Date, visibleDays: Int = .max,
                           calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard let baselineDay else { return false }
        let valid = buckets.suffix(visibleDays).contains {
            $0.day == baselineDay && Self.comparableAmount($0, now: now, calendar: calendar) != nil
        }
        guard !valid else { return false }
        self.baselineDay = nil
        return true
    }
}
