import Foundation

/// 所有预览参数都必须在初始化凭据、历史、登录项与网络任务之前进入离线路径。
struct GLMPreviewMode {
    static let current = GLMPreviewMode(
        arguments: Array(CommandLine.arguments.dropFirst()),
        previewBundle: Bundle.main.bundleIdentifier == "com.local.glm-usage.preview",
        bundledPopover: Bundle.main.object(forInfoDictionaryKey: "GLMPreviewPopover") as? Bool == true
    )

    let enabled: Bool
    let popover: Bool
    let testingPopover: Bool
    let testsKeyboard: Bool
    let autoOpen: Bool

    /// macOS 的 Foundation 临时目录可能忽略测试运行器指定的 TMPDIR。
    static var scratchDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["TMPDIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
    }

    /// 每个预览进程各用自己的结果文件，避免冲掉另一轮验收或读到旧结果。
    static func artifactPath(_ name: String) -> String {
        scratchDirectory
            .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(name)").path
    }

    init(arguments: [String], previewBundle: Bool = false, bundledPopover: Bool = false) {
        let keyboard: Set<String> = [
            "--preview-flow-test", "--preview-daily-test", "--preview-quota-test", "--preview-quota-history-test",
            "--preview-card-settings-test", "--preview-perf-test", "--preview-material-test"
        ]
        testsKeyboard = !keyboard.isDisjoint(with: arguments)
        testingPopover = testsKeyboard || !Set(["--preview-popover-test", "--preview-hover-test", "--preview-refresh-test"])
            .isDisjoint(with: arguments)
        // 入场回归走普通自动打开的 transient Popover，复现状态项挂窗时的外观交接。
        let opensPopover = testingPopover || bundledPopover || arguments.contains("--preview-flow-open-test")
        popover = opensPopover || arguments.contains("--preview-popover")
        autoOpen = opensPopover || arguments.contains("--preview-auto-open")
        enabled = previewBundle || bundledPopover || arguments.contains { $0 == "--preview" || $0.hasPrefix("--preview-") }
    }
}
