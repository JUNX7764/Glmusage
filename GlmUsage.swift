import Cocoa

if CommandLine.arguments.contains("--once") && GLMPreviewMode.current.enabled {
    fputs("--once 不能与离线预览同时使用\n", stderr)
    exit(2)
}

// 独立诊断仅校验双方身份与协议，绝不请求凭据。
if CommandLine.arguments.contains("--keychain-service-test") {
    #if GLM_KEYCHAIN_XPC
    let check = GLMKeychainClient.request(nil, payload: nil)
    guard check.pid > 0 && check.reply.status == 0 else { exit(1) }
    print("GlmUsage keychain service handshake: PASS")
    exit(0)
    #else
    fputs("GlmUsage: no authenticated service in this development build\n", stderr)
    exit(2)
    #endif
}

if CommandLine.arguments.contains("--self-test") {
    exit(GLMOfflineRegression.run())
}

if CommandLine.arguments.contains("--peak-test") {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm"
    f.timeZone = Peak.tz
    let peakLine = "🔥 高峰期 · 积分全价（18:00 后恢复 5 折）"
    func offPeak(_ next: String) -> String { "⚡ 非高峰 · 积分 5 折（下个高峰 \(next)）" }
    let cases: [(String, String?, String)] = [
        ("2026-09-24 15:00", "🔥", peakLine),
        ("2026-10-08 09:00", nil, offPeak("今天 14:00")),
        ("2026-10-08 14:00", "🔥", peakLine),
        ("2026-10-08 17:59", "🔥", peakLine),
        ("2026-10-08 18:00", nil, offPeak("明天 14:00")),
        ("2026-10-08 15:00", "🔥", peakLine),
        ("2026-10-08 21:00", nil, offPeak("明天 14:00")),
        ("2026-10-09 01:00", nil, offPeak("今天 14:00")),
        ("2026-10-09 18:00", nil, offPeak("10-12 14:00")),
        ("2026-10-10 15:00", nil, offPeak("10-12 14:00")),
        ("2026-10-11 14:00", nil, offPeak("明天 14:00")),
        ("2026-10-12 14:00", "🔥", peakLine),
    ]
    var failures = 0
    for (c, emoji, line) in cases {
        guard let d = f.date(from: c) else {
            fputs("FAIL \(c): invalid fixture\n", stderr)
            failures += 1
            continue
        }
        let r = Peak.evaluate(at: d)
        if r.emoji == emoji && r.line == line {
            print("PASS \(c)")
        } else {
            fputs("FAIL \(c)\n  expected: \(emoji ?? "-") | \(line)\n  actual:   \(r.emoji ?? "-") | \(r.line)\n", stderr)
            failures += 1
        }
    }
    print("GlmUsage --peak-test: \(cases.count - failures)/\(cases.count) passed")
    exit(failures == 0 ? 0 : 1)
}

for option in ["--preview-menubar", "--preview-screenshot"] {
    guard let i = CommandLine.arguments.firstIndex(of: option) else { continue }
    guard CommandLine.arguments.count > i + 1, !CommandLine.arguments[i + 1].hasPrefix("--"),
          !CommandLine.arguments[i + 1].isEmpty else {
        fputs("\(option) 需要指定 PNG 输出路径\n", stderr)
        exit(2)
    }
}

// 离线菜单栏图标预览：按生产画法渲染一张带 🔥 badge 的 PNG（不启动 GUI、不读凭据），
// 供 badge 几何/垂直位置调整时放大对比。用法：--preview-menubar <path>
if let i = CommandLine.arguments.firstIndex(of: "--preview-menubar") {
    let line1 = StackImage.Line(badge: "🔥", label: "5H", value: "88%", remaining: 0.88)
    let line2 = StackImage.Line(badge: "", label: "7D", value: "45%", remaining: 0.45)
    let img = StackImage.make(line1: line1, line2: line2, expiringCard: CommandLine.arguments.contains("--preview-reset-expiring"))
    if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        let path = CommandLine.arguments[i + 1]
        do { try png.write(to: URL(fileURLWithPath: path), options: .atomic) }
        catch {
            fputs("GlmUsage --preview-menubar: 无法写入 PNG 文件\n", stderr)
            exit(1)
        }
        print("GlmUsage --preview-menubar: \(img.size) -> \(path)")
    } else {
        fputs("GlmUsage --preview-menubar: render failed\n", stderr)
        exit(1)
    }
    exit(0)
}


// 显式确认当前连接的本机用量归属。只设置统计偏好，无网络、无凭据写入。
if CommandLine.arguments.contains("--confirm-local-usage") {
    guard CommandLine.arguments.count == 2, !GLMPreviewMode.current.enabled else { exit(2) }
    let scope = GLMUsageScope.current(CredStore.loadPlanCredentialTyped())
    guard GLMUsageScope.setConfirmed(true, for: scope) else {
        fputs("无法绑定当前套餐和 ZCode 登录身份，统计偏好未更改。\n", stderr)
        exit(1)
    }
    print("已确认当前套餐与本机 ZCode 同账号，仅用于用量统计。")
    exit(0)
}

if CommandLine.arguments.contains("--once") {
    onceMode()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // 不显示 Dock 图标
let delegate = AppDelegate()
app.delegate = delegate
app.run()
