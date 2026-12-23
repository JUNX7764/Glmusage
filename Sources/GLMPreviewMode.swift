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
    let autoOpen: Bool

    init(arguments: [String], previewBundle: Bool = false, bundledPopover: Bool = false) {
        let tests: Set<String> = [
            "--preview-flow-test", "--preview-popover-test", "--preview-daily-test", "--preview-quota-test", "--preview-quota-history-test",
            "--preview-card-settings-test", "--preview-perf-test", "--preview-material-test", "--preview-hover-test", "--preview-refresh-test"
        ]
        testingPopover = !tests.isDisjoint(with: arguments)
        popover = testingPopover || bundledPopover || arguments.contains("--preview-popover")
        autoOpen = testingPopover || bundledPopover || arguments.contains("--preview-auto-open")
        enabled = previewBundle || bundledPopover || arguments.contains { $0 == "--preview" || $0.hasPrefix("--preview-") }
    }
}
