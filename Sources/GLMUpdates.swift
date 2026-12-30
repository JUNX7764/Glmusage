import Cocoa


// 从应用直接启动更新子进程，保留 TCC 的责任应用归属。
// nohup 与独立的临时脚本确保应用退出换包后，子进程仍能完成更新或回滚。
// 进度在下拉面板内原位展示，不弹独立窗口、不抢占焦点：
// 任务与 UI 解耦，关闭面板不影响更新，重开面板时根据这里的状态恢复进度行；
// 用户确认安装后，失败由应用弹窗提示。换包导致旧进程已退出时，改由脚本兜底。
final class UpdateProgressController: NSObject {
    static let shared = UpdateProgressController()
    static let didChangeNotification = Notification.Name("GlmUsage.UpdateProgress.didChange")

    enum Phase: Equatable {
        case idle, preparing, downloading, verifying, staging, installing, finished, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var fraction: Double = 0   // 仅 downloading 阶段有意义，0–100
    /// 进行中（含安装重启阶段）暂时禁用版本号入口。
    var isActive: Bool { [.preparing, .downloading, .verifying, .staging, .installing].contains(phase) }
    var statusLine: String {
        switch phase {
        case .idle: return ""
        case .preparing: return "正在准备更新…"
        case .downloading: return "正在下载更新… \(Int(fraction))%"
        case .verifying: return "正在校验更新…"
        case .staging: return "正在准备安装…"
        case .installing: return "正在安装并重启…"
        case .finished: return "更新完成，正在重启…"
        case .failed: return "更新失败"
        }
    }
    /// 安装阶段的重启预告：用户需要知道应用即将自己退出，不是异常消失
    var detailLine: String? {
        phase == .installing ? "应用将自动退出并重启，无需手动操作" : nil
    }

    private static let progressPercentRegex = try? NSRegularExpression(pattern: #"([0-9]+(?:\.[0-9]+)?)%"#)

    private var timer: Timer?
    private var directory: URL?

    func start(script: String, tag: String, appPath: String) {
        guard !isActive else { return }   // 进度行已替换按钮，这里再兜底防重入
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usage-update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = dir
            let copiedScript = dir.appendingPathComponent("update.sh")
            try FileManager.default.copyItem(atPath: script, toPath: copiedScript.path)
            let wrapper = dir.appendingPathComponent("run.sh")
            let wrapperText = """
            #!/bin/bash
            cd "$1" || exit 1
            export UPDATE_PROGRESS_FILE="$1/progress"
            /bin/bash "$1/update.sh" "$2" "$3" > "$1/log" 2>&1
            result=$?
            printf '%s' "$result" > "$1/result.tmp" && /bin/mv "$1/result.tmp" "$1/result"
            if [ "$result" -ne 0 ] && /usr/bin/grep -q '^==> 4/5 ' "$1/log" && ! kill -0 "$4" 2>/dev/null; then
                detail=$(/usr/bin/grep '^!! ' "$1/log" | /usr/bin/tail -1)
                /usr/bin/osascript - "${detail:-更新未完成，请查看日志。}" "$1/log" <<'APPLESCRIPT' >/dev/null 2>&1
            on run argv
                display dialog ((item 1 of argv) & return & return & "日志：" & (item 2 of argv)) with title "更新失败" buttons {"好"} default button 1 with icon caution
            end run
            APPLESCRIPT
            fi
            if [ "$result" -eq 0 ]; then /bin/sleep 5; /bin/rm -rf "$1"; fi
            exit "$result"
            """
            try wrapperText.write(to: wrapper, atomically: true, encoding: .utf8)
            phase = .preparing
            fraction = 0
            notify()
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            launch.arguments = ["/bin/bash", wrapper.path, dir.path, tag, appPath, String(ProcessInfo.processInfo.processIdentifier)]
            launch.currentDirectoryURL = dir
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice
            try launch.run()
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
        } catch {
            finishError("无法启动更新，请稍后重试。")
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func setPhase(_ newPhase: Phase, fraction newFraction: Double? = nil) {
        let changed = phase != newPhase || (newFraction.map { $0 != fraction } ?? false)
        phase = newPhase
        if let newFraction = newFraction { fraction = newFraction }
        if changed { notify() }
    }

    /// 从 update.sh 日志解析当前更新阶段（纯函数，--self-test 覆盖无 v 前缀 tag 与全阶段识别）。
    static func phase(fromLog log: String) -> Phase? {
        for line in log.split(separator: "\n").reversed() where line.hasPrefix("==> ") {
            switch line.dropFirst(4).split(separator: " ").first {
            case "4/5", "5/5": return .installing
            case "3/5": return .staging
            case "2/5": return .verifying
            case "下载": return .downloading
            default: continue
            }
        }
        return nil
    }

    private func refresh() {
        guard let dir = directory else { return }
        let log = (try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        if let detected = Self.phase(fromLog: log) {
            if detected == .downloading {
                var value: Double?
                if let text = try? String(contentsOf: dir.appendingPathComponent("progress"), encoding: .utf8),
                   let regex = Self.progressPercentRegex,
                   let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
                   let range = Range(match.range(at: 1), in: text) {
                    if let percent = Double(text[range]), (0...100).contains(percent) { value = percent }
                }
                setPhase(.downloading, fraction: value)   // 百分比尚未写出时保留旧值
            } else {
                setPhase(detected)
            }
        }
        if let result = try? String(contentsOf: dir.appendingPathComponent("result"), encoding: .utf8) {
            if result != "0" {
                let detail = log.components(separatedBy: .newlines).last(where: { $0.hasPrefix("!! ") })
                finishError(detail.map { String($0.dropFirst(3)) } ?? "更新未完成，请查看日志。")
            } else {
                // 正常路径下旧进程已被脚本替换重启，走不到这里；兜底停止轮询
                timer?.invalidate(); timer = nil
                setPhase(.finished)
            }
        }
    }

    /// 只用于用户发起的安装。先停止轮询并恢复更新入口，关闭面板也能收到这一次失败提示。
    func finishError(_ detail: String, present: (NSAlert) -> Void = { _ = $0.runModal() }) {
        timer?.invalidate(); timer = nil
        let logURL = directory?.appendingPathComponent("log")
        directory = nil
        phase = .failed
        notify()
        let alert = NSAlert()
        alert.messageText = "更新失败"
        alert.informativeText = GLMRefreshFailureSummary.sanitized(detail)
        if let logURL, FileManager.default.fileExists(atPath: logURL.path) {
            alert.informativeText += "\n\n日志：\(logURL.path)"
        }
        alert.addButton(withTitle: "好")
        present(alert)
    }

    /// 视觉预览专用：不启动子进程，仅呈现进行中的进度行。
    func simulateForPreview(phase previewPhase: Phase, fraction previewFraction: Double) {
        phase = previewPhase
        fraction = previewFraction
    }
}

/// 下拉面板内的更新进度行，原位替换安装确认。
/// 自身订阅进度通知刷新文本与进度条，避免每 0.25s 重建整个面板；
/// 面板关闭后重开，buildPanel 会新建本行并同步到当前进度。
final class UpdateProgressRowView: NSView, GLMFlowMotionStopping {
    private let status = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let bar = NSProgressIndicator()
    private var observer: NSObjectProtocol?
    private var phase: UpdateProgressController.Phase?
    private var accessibilityObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        status.font = .systemFont(ofSize: 12, weight: .semibold)
        status.maximumNumberOfLines = 1
        status.alignment = .left
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .left
        bar.style = .bar
        bar.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [status, bar, detail] {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        observer = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        sync()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
    }

    func stopMotion() { bar.stopAnimation(nil) }

    func sync() {
        let controller = UpdateProgressController.shared
        if phase != nil && phase != controller.phase {
            GLMFlowMotion.enter(status, y: 2)
        }
        phase = controller.phase
        status.stringValue = controller.statusLine
        bar.setAccessibilityLabel(controller.statusLine)
        detail.stringValue = controller.detailLine ?? ""
        detail.isHidden = controller.detailLine == nil
        if controller.phase == .downloading {
            if bar.isIndeterminate { bar.stopAnimation(nil) }
            bar.isIndeterminate = false
            bar.minValue = 0; bar.maxValue = 100
            bar.doubleValue = controller.fraction
        } else {
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            if GLMFlowMotion.allowed(self), controller.isActive { bar.startAnimation(nil) }
            else { bar.stopAnimation(nil) }
        }
    }
}

// MARK: - 版本与更新检查（成熟项目惯例，Sparkle 生态同款语义：只认 GitHub Release，
// 不认 main 分支 commit——日常 push 与用户无关，发布了更高版本才提示。
// build.sh 打包时写 Info.plist 自定义键；就地更新脚本随包内置，见 Resources/update.sh）

/// 构建版本：build.sh 打包时写入产物 Info.plist 自定义键（CUBuildVersion，git describe），
/// 运行时读 Bundle。仓库模板没有该键 → 非 build.sh 产物（直接 swiftc 的裸二进制）为 unknown，
/// 此时更新检查自然禁用、菜单显示「版本 unknown」。不生成第二个 .swift：多文件编译下
/// 只有 main.swift 允许 top-level 代码，本文件的命令行入口依赖 top-level。
enum BuildInfo {
    static let version = (Bundle.main.infoDictionary?["CUBuildVersion"] as? String) ?? "unknown"
}

/// 更新判定的纯逻辑：Release 版本号比较（--self-test 覆盖）。
/// 提示的唯一触发条件是「GitHub 发布了更高版本的 Release」；commit hash 回答的是
/// 「分支动没动」，不代表存在可安装的新版本。
enum UpdateCheck {
    static let apiURL = URL(string: "https://api.github.com/repos/JUNX7764/Glmusage/releases?per_page=20")!
    static let repositoryURL = URL(string: "https://github.com/JUNX7764/Glmusage")!
    static let releasesPage = repositoryURL.appendingPathComponent("releases", isDirectory: false)
    /// GitHub 匿名限额 60 次/小时/IP，30 分钟一查仅 2 次/小时；ETag/304 条件请求不耗配额
    static let interval: TimeInterval = 30 * 60

    /// 版本号归一化：v1.0.1 / v1.0.1-3-gabc / v1.0.1-dirty → [1, 0, 1]；
    /// 破折号后缀（预发布/dirty/git describe 尾巴）丢弃，任一段非数字视为无法比较
    static func normalized(_ v: String) -> [Int]? {
        var core = v.trimmingCharacters(in: .whitespaces).lowercased()
        guard !core.isEmpty else { return nil }
        if core.hasPrefix("v") { core.removeFirst() }
        if let dash = core.firstIndex(of: "-") { core = String(core[..<dash]) }
        guard !core.isEmpty else { return nil }
        var parts: [Int] = []
        for seg in core.split(separator: ".", omittingEmptySubsequences: false) {
            guard !seg.isEmpty, seg.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(seg) else { return nil }
            parts.append(n)
        }
        return parts.count >= 2 ? parts : nil
    }

    static func canCompare(local: String, remote: String) -> Bool {
        normalized(local) != nil && normalized(remote) != nil
    }

    /// 已装版本是否低于远端 Release 版本。任一侧无法解析（unknown / 裸二进制 / 非法 tag）
    /// = 不提示；逐段数值比较（1.10 > 1.9），短侧补 0（1.2 == 1.2.0）
    static func isOutdated(local: String, remote: String) -> Bool {
        guard var l = normalized(local), var r = normalized(remote) else { return false }
        if l.count < r.count { l.append(contentsOf: repeatElement(0, count: r.count - l.count)) }
        if r.count < l.count { r.append(contentsOf: repeatElement(0, count: l.count - r.count)) }
        for i in 0..<l.count where l[i] != r[i] {
            return l[i] < r[i]
        }
        return false
    }

    /// GitHub 按创建时间倒序返回 Release；空 Release 或附件上传不完整时跳过，
    /// 与 update.sh 选择同一个「最近可安装版本」，避免提示后下载 404。
    static func latestDownloadableRelease(in releases: [[String: Any]]) -> (tag: String, notes: String)? {
        for release in releases {
            // 远端必须能直接交给 update.sh，仅本机构建版本允许 git describe 后缀。
            guard let tag = release["tag_name"] as? String,
                  tag.range(of: #"^v?[0-9]+(\.[0-9]+)+\z"#, options: .regularExpression) != nil,
                  normalized(tag) != nil,
                  release["draft"] as? Bool != true, release["prerelease"] as? Bool != true
            else { continue }
            let assets = release["assets"] as? [[String: Any]] ?? []
            let base = releasesPage.absoluteString + "/download/\(tag)/"
            let valid = ["GlmUsage.zip", "GlmUsage.zip.sha256"].allSatisfy { name in
                let matches = assets.filter { $0["name"] as? String == name }
                return matches.count == 1 && matches[0]["browser_download_url"] as? String == base + name
            }
            if valid {
                return (tag, release["body"] as? String ?? "")
            }
        }
        return nil
    }
    static func latestDownloadableTag(in releases: [[String: Any]]) -> String? {
        latestDownloadableRelease(in: releases)?.tag
    }
    static func displayNotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "本版本暂未提供详细更新说明" }
        return trimmed.components(separatedBy: .newlines).map { line in
            var value = line
            if let range = value.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { value.removeSubrange(range) }
            if let range = value.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) { value.replaceSubrange(range, with: "• ") }
            return value.replacingOccurrences(of: "**", with: "")
        }.joined(separator: "\n")
    }
}

/// 更新检查状态：低频匿名请求 GitHub，失败静默保留旧结论（不打扰主刷新，也不弹任何东西）。
/// 状态只在主线程读写（回调统一 dispatch 回主线程），无需加锁。
final class UpdateChecker {
    static let shared = UpdateChecker()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config)
    }()
    private(set) var available = false
    private(set) var targetTag: String?
    private(set) var releaseNotes = ""
    private var etag: String?
    private var lastCheck: Date?
    private var inFlight = false
    private var completions: [() -> Void] = []
    private var hasValidResult = false
    private(set) var lastError: String?

    /// force=false 时按 interval 节流；completion 固定主线程回调
    func check(force: Bool = false, completion: @escaping () -> Void = {}) {
        if BuildInfo.version == "unknown" { completion(); return }   // 非 build.sh 产物：无版本可比，不发请求
        if inFlight { completions.append(completion); return }
        if !force, let last = lastCheck, (0..<UpdateCheck.interval).contains(Date().timeIntervalSince(last)) {
            completion()
            return
        }
        inFlight = true
        completions.append(completion)
        var req = URLRequest(url: UpdateCheck.apiURL, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData   // ETag/304 语义自己管，不用 URLCache
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("GlmUsage/1.0 (menubar; update check)", forHTTPHeaderField: "User-Agent")
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        Self.session.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.inFlight = false
                self.lastCheck = Date()
                let http = resp as? HTTPURLResponse
                if http?.statusCode == 304 && self.hasValidResult {
                    self.lastError = nil
                    // 内容未变：结论保持
                } else if err == nil, let data = data, http?.statusCode == 200,
                          let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                    self.lastError = nil
                    self.hasValidResult = true
                    if let release = UpdateCheck.latestDownloadableRelease(in: releases) {
                        let tag = release.tag
                        self.releaseNotes = release.notes
                        self.available = UpdateCheck.isOutdated(local: BuildInfo.version, remote: tag)
                        self.targetTag = self.available ? tag : nil
                    } else {
                        self.available = false
                        self.targetTag = nil
                        self.releaseNotes = ""
                    }
                    self.etag = http?.value(forHTTPHeaderField: "ETag").flatMap { $0.isEmpty ? nil : $0 }
                } else { self.lastError = "检查失败，请稍后重试" }
                let callbacks = self.completions; self.completions.removeAll()
                callbacks.forEach { $0() }
            }
        }.resume()
    }
}
