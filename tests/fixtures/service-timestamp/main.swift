import Foundation

// 固定时刻，时区和系统 Locale 由测试子进程分别设置。
let instant = Date(timeIntervalSince1970: 1_800_000_000)
let items = GLMServiceTimestamp.window(from: instant, to: instant.addingTimeInterval(3600))
for item in items { print("\(item.name)=\(item.value ?? "")") }
if let parsed = GLMServiceTimestamp.parse(CommandLine.arguments[1]) {
    print(Int(parsed.timeIntervalSince1970))
}
