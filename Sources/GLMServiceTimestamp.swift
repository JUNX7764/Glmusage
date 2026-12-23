import Foundation

/// 智谱接口收发的是本地墙上时间，不是 UTC，也不随系统显示语言或历法而变。
enum GLMServiceTimestamp {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func window(from: Date, to: Date) -> [URLQueryItem] {
        [URLQueryItem(name: "startTime", value: formatter.string(from: from)),
         URLQueryItem(name: "endTime", value: formatter.string(from: to))]
    }

    static func parse(_ value: String) -> Date? {
        formatter.date(from: value)
    }
}
