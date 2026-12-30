import Cocoa
import CryptoKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private struct BarRenderKey: Equatable {
        let line1: StackImage.Line
        let line2: StackImage.Line
        let dark: Bool
        let toolTip: String
    }

    var statusItem: NSStatusItem!
    // 状态栏底色随全屏进出/深浅模式翻转时，KVO 触发按新外观重画（否则浅色栏上残留白色余量文字）；
    // setImage 也会再次触发 KVO 通知，用明暗主题快照去重防止 renderBar↔KVO 反馈循环
    private var statusItemAppearanceObs: NSKeyValueObservation?
    var barThemeDark: Bool?
    private var lastBarRenderKey: BarRenderKey?
    private var wakeObserver: NSObjectProtocol?
    private var wakeRefreshWorkItem: DispatchWorkItem?
    // 菜单栏可因深色壁纸、双屏或全屏而与 App 外观合法地不同，不能用 App 外观覆盖菜单栏。
    // 2026-11-21 起 App 级 effectiveAppearance KVO 取代 5s 轮询 timer：系统深浅色两个方向
    // 切换都会触发同一套对账路径 reconcileBarAppearance，不一致时仅重建不缓存的动态颜色图片，
    // 不切换 isVisible、不钉死绘制外观；深浅切换防重复仍由 renderBarIfThemeChanged 承担。
    private var appAppearanceObs: NSKeyValueObservation?
    // 重置卡使用：进行中防重入；结果未知（网络/5xx）时按类型保留同一幂等 key，重试不重复扣卡
    var resetCardSession: String?
    var resetUseInFlight = false
    var pendingResetKeys: [String: GLMPendingResetStore.Entry] = [:]
    var historyResetAttempts: [String: (token: GLMQuotaCaptureToken, baseline: UUID?, attributable: Bool)] = [:]
    // 自诊断与幂等 key 持久化目录（与 status.json 同目录；key 文件不含任何凭据）
    static let supportDir = NSHomeDirectory() + "/Library/Application Support/GlmUsage"

    let popover = NSPopover()
    let panelController = NSViewController()
    let panelRoot = GLMPanelStack()
    let panelScroll = NSScrollView()
    let panelHeaderSlot = NSView()
    let panelFooterSlot = NSView()
    let panelEffect = NSVisualEffectView()
    let panelBackground = GLMPanelBackground()
    let panelMaterialVeil = GLMPanelMaterialVeil()
    var backgroundStyle: GLMPanelBackgroundStyle = GLMPreviewMode.current.enabled
        ? .solid : .parse(UserDefaults.standard.string(forKey: GLMPanelBackgroundStyle.defaultsKey))
    var previewMaterialCapabilities: (liquidSupported: Bool, reduceTransparency: Bool, increasedContrast: Bool)?
    private var backgroundObserver: NSObjectProtocol?
    var updateConfirmation: (tag: String, notes: String)?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    // 悬停显示状态面板（Sources/PanelHover.swift）：panelPresentedByHover 仅在 hover 打开
    // 且未 pin 时为真；点击图标、面板内点击、面板关闭任一者即复位
    var panelHoverController: PanelHoverController?
    var panelPresentedByHover = false
    private var panelSession = 0
    private var pendingPanelClose: DispatchWorkItem?
    private var trackingPanelMenu = false
    private var pendingPinReveal = false
    var hoverAccountMaskEnabled = true
    var savedPanelReadingPosition: GLMPanelReadingPosition?
    var panelConfigured = false
    var panelLayoutScreenHeight: CGFloat?
    var previewWindow: NSWindow?
    var previewScene = GLMPreviewScene.ordinary
    var showcase: Bool {
        preview && !previewPopover && (CommandLine.arguments.contains("--preview-demo") ||
            Bundle.main.object(forInfoDictionaryKey: "GLMPreviewDemo") as? Bool == true)
    }
    weak var activeScroll: NSScrollView?
    var tokenExpanded: Bool { panelLayout.expandedSections.contains(.usage) }
    var expandedModelWindows: Set<Int> = []
    var mcpExpanded: Bool { panelLayout.expandedDetails.contains(.mcp) }
    var dailyExpanded: Bool { panelLayout.expandedSections.contains(.daily) }
    var updateMessage: String?
    private var updateMessageDismissal: DispatchWorkItem?
    private var updateProgressObserver: NSObjectProtocol?
    private var updateProgressWasActive = false
    let preview = GLMPreviewMode.current.enabled
    let previewPopover = GLMPreviewMode.current.popover
    var timer: Timer?
    private var updateTimer: Timer?
    var usage = UsageData()
    var cycle = 0
    let refreshGate = RefreshGate()
    let quotaGate = RefreshGate()
    // 手动刷新会话：立即锁定按钮，200ms 后才显示忙碌；额度与慢项双通道完成后才结算。
    // 20s 兜底仅解除状态，不伪造回执；token 隔离旧回调、旧延迟任务与超时会话。
    var manualRefreshState = GLMManualRefreshState()
    var manualRefreshInFlight: Bool { manualRefreshState.isActive }
    var manualRefreshReset: DispatchWorkItem?
    var manualRefreshBusyWork: DispatchWorkItem?
    var manualRefreshBaseline: GLMRefreshQuotaBaseline?
    var manualRefreshReceipt: GLMRefreshReceipt?
    var manualRefreshReceiptDismissal: DispatchWorkItem?
    // token 统计每 N 个刷新周期拉一次（主循环 10s × 30 = 5 分钟；额度窗口每轮都刷）
    private let tokenEveryCycles = 30
    var lastSlowWindowDay: Date?
    // 数据过期阈值：额度 10 分钟、token 统计 30 分钟——超过该时长未成功刷新即在 UI 标 ⚠️
    let quotaStaleAfter: TimeInterval = 600
    private let tokensStaleAfter: TimeInterval = 1800
    // 重置卡/套餐慢通道的过期阈值：慢项 5 分钟一刷，15 分钟（900s）内无成功即视为过期
    private let cardsStaleAfter: TimeInterval = 900
    var lastAttemptAt = Date()
    var fiveHourLastOK: Date?
    var weekLastOK: Date?
    var tokensTodayLastOK: Date?
    var tokens7dLastOK: Date?
    var tokens30dLastOK: Date?
    var toolsLastOK: Date?
    var fiveHourCardsLastOK: Date?
    var weekCardsLastOK: Date?
    var subscriptionLastOK: Date?
    var planLevelLastOK: Date?
    var historyCoordinator: GLMQuotaCycleCoordinator?
    private var historyContext: GLMQuotaHistoryContext?
    var historySnapshot: GLMQuotaCycleSnapshot? {
        didSet {
            reconcilePanelHistory()
            // 新增轮次可能把固定柱挤出最近一页，先清掉 Esc 使用的会话基准。
            if historyBrowser.comparisonID != nil {
                historyBrowser.comparisonID = historyBrowser.visibleComparison(historySnapshot?.state.records ?? [])
            }
        }
    }
    var historyBrowser = GLMQuotaHistoryBrowser()
    var historyExpanded: Bool { panelLayout.expandedSections.contains(.history) }
    weak var historyCanvasForFocus: GLMQuotaHistoryCanvas?
    private func bindHistoryContext(_ context: GLMQuotaHistoryContext?) {
        guard historyContext != context else { return }
        historyContext = context
        if let context, historyCoordinator != nil {
            historySnapshot = GLMQuotaCycleSnapshot(state: GLMQuotaCycleState(), isVolatile: context.partition == nil,
                                                    isProtected: false, isUnsaved: false, isLoading: true)
        } else { historySnapshot = nil }
        historyBrowser = GLMQuotaHistoryBrowser()
        historyCoordinator?.activate(context)
    }
    // 仅在内存中记录显示数据归属。读取暂时失败时保留旧数据和归属，恢复后再比对。
    private var planDisplayOwner: String?
    var planConnectionGeneration: UInt64 = 0
    var usageScope: GLMUsageScope?
    var usageGeneration: UInt64 = 0

    private func clearPlanDisplay() {
        planConnectionGeneration &+= 1
        panelResets.removeAll()
        invalidateManualRefreshSession()
        planDisplayOwner = nil
        usageScope = nil
        usageGeneration &+= 1
        clearUsageWindows()
        resetCardSession = nil
        inventory.clearSession()
        resetDetailsExpanded = nil
        usage = UsageData()
        fiveHourLastOK = nil; weekLastOK = nil
        toolsLastOK = nil
        fiveHourCardsLastOK = nil; weekCardsLastOK = nil
        subscriptionLastOK = nil; planLevelLastOK = nil
    }
    func bindPlanCredential(_ credential: CredStore.TypedPlanCredential) {
        let generation = planConnectionGeneration
        let context = credential.context
        if let key = credential.key {
            // 有账号分区时 OAuth 续期仍是同一连接。无法证明账号时，保守地按本次凭据隔离。
            let owner = context?.partition ?? SHA256.hash(data: Data(key.utf8)).description
            if let previous = planDisplayOwner, previous != owner {
                clearPlanDisplay()
                bindHistoryContext(nil)
            }
            planDisplayOwner = owner
        } else {
            usage.accountEmail = nil; usage.accountEmailIsZCode = false
        }
        bindHistoryContext(context)
        // 慢项回调也可能先发现连接切换，不等其余网络请求结束才清除旧账号视图。
        if panelConfigured, generation != planConnectionGeneration { rebuildPanel() }
    }
    var dailyLastOK: Date?
    // 每日图选中日与固定基准日（仅本次面板会话；重建按自然日恢复，不写历史/偏好）
    var flowDailyDays = 30
    var dailySelectedIndex: Int?
    var dailyBaselineDay: Date?
    // 本机模型速度/缓存命中（两卡共享同一份只读统计；跟随慢项刷新节奏，无新定时器/网络请求）。
    // 三个周期窗一次读齐，周期切换不重读；读取失败保留旧快照并置异常态，绝不静默造 0。
    var localModelStats: [GLMLocalModelStats.Period: GLMLocalModelStats.Snapshot] = [:]
    var localModelStatsError: String?
    var localModelStatsLastOK: Date?
    // 两卡周期选择相互独立（默认近 7 天）；会话内记忆、不落盘，对齐「用量情况」状态不持久化的现状
    var speedStatsPeriod = GLMLocalModelStats.Period.sevenDays
    var cacheStatsPeriod = GLMLocalModelStats.Period.sevenDays
    var speedExpanded: Bool { panelLayout.expandedDetails.contains(.speed) }
    var cacheExpanded: Bool { panelLayout.expandedDetails.contains(.cache) }
    // 面板九张内容卡的显隐与纵向顺序；preview 进程强制默认基线且不落盘生产偏好
    var panelDesign = GLMPanelDesign.flow
    private var classicLayout = GLMPanelLayout.default
    private var flowLayout = GLMPanelLayout.flowDefault
    var panelLayout: GLMPanelLayout {
        get { panelDesign == .flow ? flowLayout : classicLayout }
        set {
            if panelDesign == .flow { flowLayout = newValue } else { classicLayout = newValue }
        }
    }
    var flowDetails = false
    var flowPeakExpanded = false
    var pinnedFlowReading: GLMFlowQuotaID?
    var panelResets: [GLMQuotaWindowKind: GLMPanelResetBoundary] = [:]
    var classicReadingPosition: GLMPanelReadingPosition?
    let flowHeaderBackdrop = GLMFlowHeaderBackdrop()
    let flowPullBackground = GLMFlowPullBackground()
    weak var headerRule: NSBox?
    var flowBodyGlass: GLMPanelMaterialFace?
    var showingCardSettings = false
    var showingFailureDetails = false
    var resetDetailsExpanded: Bool?
    var inventory = GLMResetInventoryState()
    var returnReadingPosition: GLMPanelReadingPosition?
    var layoutGeneration = 0
    weak var cardSettingsEditor: GLMCardSettingsView?

    // —— 面板增量渲染（2026-11-21 性能加固）——
    // lastPanelSnapshot：当前树内容的快照基准，buildPanel 结束时刷新；
    // panelDirty：面板关闭期间检测到内容将变化（打开路径据此先重建再显示，保证打开即最新）。
    // 计数器仅供离线 GUI 回归（--preview-perf-test）断言注入观察，不影响行为：
    // panelRebuildCount = 整棵重建次数；panelCardRefreshCounts = 各卡内容(重)建次数。
    var lastPanelSnapshot: GLMPanelSnapshot?
    var panelDirty = false
    var panelRebuildCount = 0
    var panelCardRefreshCounts: [GLMPanelCardID: Int] = [:]

    func persistPanelLayout() {
        if !preview { panelLayout.save(key: panelDesign.layoutKey) }
    }

    @objc func onSpeedPeriod(_ sender: NSButton) {
        guard let period = GLMLocalModelStats.Period(rawValue: sender.tag), speedStatsPeriod != period else { return }
        speedStatsPeriod = period
        rebuildPanel(force: true)
    }

    @objc func onCachePeriod(_ sender: NSButton) {
        guard let period = GLMLocalModelStats.Period(rawValue: sender.tag), cacheStatsPeriod != period else { return }
        cacheStatsPeriod = period
        rebuildPanel(force: true)
    }

    private func toggleDetail(_ id: GLMPanelCardID) {
        panelLayout.toggleDetail(id)
        persistPanelLayout()
        rebuildPanel(force: true)
    }

    @objc func toggleSpeed() { toggleDetail(.speed) }
    @objc func toggleCache() { toggleDetail(.cache) }

    /// 纯代码启动的 .accessory 应用没有 MainMenu.nib，系统不会自动装配 Edit 菜单；
    /// 缺少 Edit 菜单会导致「连接设置」等原生弹窗中的输入框无法响应 ⌘V / ⌘C / ⌘X / ⌘A / ⌘Z / ⇧⌘Z。
    /// 此处只注册标准编辑快捷键，不放 ⌘Q，保留 GLMPanelRootView 对面板内 ⌘Q 的精确控制。
    static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu(title: "GlmUsage")
        main.addItem(appItem)

        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()
        if preview {
            panelDesign = GLMPanelDesign.preview(CommandLine.arguments)
            flowDetails = CommandLine.arguments.contains("--preview-flow-details")
            flowPeakExpanded = CommandLine.arguments.contains("--preview-flow-peak")
        } else {
            panelDesign = .load()
            classicLayout = .load()
            flowLayout = .decode(UserDefaults.standard.data(forKey: GLMPanelDesign.flowLayoutKey),
                                 fallback: classicLayout.flowSeed)
        }
        // 预览固定默认开启且不读写生产偏好；生产单独恢复脱敏开关。
        hoverAccountMaskEnabled = preview ? true : GLMHoverPrivacyPreference.load()
        // 恢复上次「结果未知」遗留的幂等 key：跨重启防重复扣卡
        if !preview {
            AnonymousStats.activeAtLaunch()
            pendingResetKeys = GLMPendingResetStore.load(dir: Self.supportDir)
            historyCoordinator = GLMQuotaCycleCoordinator(root: URL(fileURLWithPath: Self.supportDir, isDirectory: true).appendingPathComponent("quota-history", isDirectory: true)) { [weak self] snapshot in
                guard let self = self else { return }
                self.historySnapshot = snapshot
                self.rebuildPanel()
            }
        }
        if preview, let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-background=") }) {
            backgroundStyle = GLMPanelBackgroundStyle.parse(String(argument.dropFirst("--preview-background=".count)))
        }
        if preview && CommandLine.arguments.contains("--preview-update-notes") {
            updateConfirmation = ("v99.0.0", "## 新增\n- 面板背景可自由切换\n\n## 优化\n- 更新前可查看本次变化")
        }
        backgroundObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if GLMFlowMotion.reduced, self.panelConfigured {
                GLMFlowMotion.cancel(in: self.panelController.view)
            }
            self.applyBackgroundStyle()
            if self.panelDisplayed, self.manualRefreshState.showsBusy { self.rebuildPanel() }
        }
        NSLog("[GlmUsage] launched, creating status item")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = false
        // 仅离线 GUI 回归进程：改用 applicationDefined，避免测试期间的真实鼠标点击
        // （用户正在用机）把 transient Popover 关掉造成几何断言误报；生产与普通预览不变
        if GLMPreviewMode.current.testingPopover {
            popover.behavior = .applicationDefined
        }
        // 悬停显示状态面板（Sources/PanelHover.swift）：驻留 0.2s 开、离组 0.30s 收、首次点击 pin。
        // preview 进程仅在 --preview-hover-test 启用，其余 GUI 回归不受真实鼠标驻留干扰
        panelHoverController = PanelHoverController(iconView: statusItem.button)
        if let hover = panelHoverController {
            hover.isPanelShown = { [weak self] in self?.popover.isShown ?? false }
            hover.presentedByHover = { [weak self] in self?.panelPresentedByHover ?? false }
            hover.statusItemFrame = { [weak self] in self?.statusItemButtonScreenFrame() }
            hover.panelFrame = { [weak self] in self?.panelController.view.window?.frame }
            hover.panelView = { [weak self] in self?.panelController.view }
            hover.performShow = { [weak self] in self?.openPanel(byHover: true) }
            hover.performHide = { [weak self] in self?.popover.performClose(nil) }
            let enabled = preview
                ? CommandLine.arguments.contains("--preview-hover-test")
                : GLMPanelHoverPreference.load()
            if enabled { hover.setEnabled(true) }
        }
        if preview {
            if CommandLine.arguments.contains("--preview-dark") {
                NSApp.appearance = NSAppearance(named: .darkAqua)
                // 挂到状态项时，Popover 可能继承锚点所在窗口的浅色外观。
                popover.appearance = NSApp.appearance
            }
            // 几何测试需保留展开模型所需的高度余量；每日图交互由独立测试覆盖。
            installPreviewData()
            // 卡片设置回归的基线必须是默认布局：忽略生产 UserDefaults 里可能存在的自定义顺序
            panelLayout = panelDesign.defaultLayout
            if CommandLine.arguments.contains("--preview-flow-expanded") {
                for id in [GLMPanelCardID.mcp, .speed, .cache] { panelLayout.toggleDetail(id) }
                panelLayout.toggleSection(.history)
            }
            // popover 几何回归的逐项开/收以 7 卡时代的固定高度为前提（每步都保持在非截断区）；
            // 9 卡基线会顶到屏幕高度上限，让窗口高度差恒为 0。该模式隐藏两张新卡保持原有几何
            // 前提，两卡的渲染与显隐/排序由 --preview-card-settings-test 在默认 9 卡基线覆盖。
            if CommandLine.arguments.contains("--preview-popover-test") {
                panelLayout.toggleSection(.daily)
                panelLayout.toggleSection(.history)
                panelLayout.setVisible(false, for: .speed)
                panelLayout.setVisible(false, for: .cache)
            }
            rebuildPanel()
            statusItem.button?.title = "GLM 预览"
            if showcase {
                configureShowcaseWindow()
                localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, event.window === self.previewWindow, event.keyCode == 53 else { return event }
                    if !self.handlePanelEscape() { self.previewWindow?.performClose(nil) }
                    return nil
                }
            }
            if previewPopover && CommandLine.arguments.contains("--preview-popover-ui") {
                let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 60), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.title = "GLM 弹出层测试"
                window.isReleasedWhenClosed = false
                let openButton = NSButton(title: "开合菜单栏预览", target: self, action: #selector(togglePanel))
                openButton.frame = NSRect(x: 60, y: 14, width: 180, height: 32)
                window.contentView?.addSubview(openButton)
                previewWindow = window
                window.makeKeyAndOrderFront(nil)
            }
            if !previewPopover {
                previewWindow?.center()
                previewWindow?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                applyBackgroundStyle(opening: true)
                syncPanelIndicators()
            }
            if GLMPreviewMode.current.autoOpen {
                whenPreviewAnchorReady { [weak self] in
                    guard let self = self else { return }
                    if CommandLine.arguments.contains("--preview-flow-open-test") {
                        self.testPanelOpening()
                        return
                    }
                    self.togglePanel()
                    if CommandLine.arguments.contains("--preview-popover-test") {
                        // 等初始 Popover 布局稳定后再量高，避免把打开时的尺寸校正算成展开明细。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.testPreviewPopover() }
                    }
                    if CommandLine.arguments.contains("--preview-flow-test") {
                        // 用计时器进入测试，使嵌套循环可处理刷新和悬停固定的主队列回调。
                        let timer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in self?.testFlowPanel() }
                        RunLoop.main.add(timer, forMode: .default)
                    }
                    if CommandLine.arguments.contains("--preview-daily-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testDailyInteraction() }
                    }
                    if CommandLine.arguments.contains("--preview-quota-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testQuotaInteraction() }
                    }
                    if CommandLine.arguments.contains("--preview-quota-history-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testHistoryInteraction() }
                    }
                    if CommandLine.arguments.contains("--preview-card-settings-test") {
                        // 让测试里的 RunLoop 能执行 Popover 下一轮布局及阅读位置恢复回调。
                        let cardTimer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
                            self?.testCardSettings()
                        }
                        RunLoop.main.add(cardTimer, forMode: .common)
                    }
                    if CommandLine.arguments.contains("--preview-perf-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testPreviewPanelPerf() }
                    }
                    if CommandLine.arguments.contains("--preview-material-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.testPanelMaterial() }
                    }
                    if CommandLine.arguments.contains("--preview-refresh-test") {
                        // Timer 调度让测试内的嵌套 RunLoop 能服务 asyncAfter 忙碌/回执任务。
                        let refreshTimer = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
                            self?.testRefreshPresentation()
                        }
                        RunLoop.main.add(refreshTimer, forMode: .default)
                    }
                    if CommandLine.arguments.contains("--preview-hover-test") {
                        // 必须用 Timer 而非 dispatch 调度：本块处于 didFinishLaunching 的主队列
                        // drain 链中，测试内的 RunLoop.run(until:) 嵌套运行不会服务被外层
                        // dispatch 块占住（latch）的主队列，asyncAfter 的 show/hide 定时会饿死；
                        // Timer 是 run loop callout，嵌套 run 期间主队列空闲、定时可正常触发
                        let hoverTimer = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
                            self?.testHoverPresentation()
                        }
                        RunLoop.main.add(hoverTimer, forMode: .default)
                    }
                }
            }
            if showcase, CommandLine.arguments.contains("--preview-demo-test") {
                let test = Timer(timeInterval: 0.6, repeats: false) { [weak self] _ in self?.testShowcase() }
                RunLoop.main.add(test, forMode: .default)
            }
            if CommandLine.arguments.contains("--preview-flow-motion-test") {
                let test = Timer(timeInterval: 1, repeats: false) { [weak self] _ in self?.testPanelMotion() }
                RunLoop.main.add(test, forMode: .default)
            }
            if CommandLine.arguments.contains("--preview-flow-continuity-test") {
                let test = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in self?.testFlowContinuity() }
                RunLoop.main.add(test, forMode: .default)
            }
            if CommandLine.arguments.contains("--preview-update-test") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.testUpdatePreview() }
            }
            if CommandLine.arguments.contains("--preview-connection-test") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.testConnectionPresentation() }
            }
            if CommandLine.arguments.contains("--preview-appearance-test") {
                // 外观观察回归：接上与生产一致的按钮 + App 双 KVO，程序化翻转外观验证两个方向
                attachBarAppearanceObserver()
                attachAppAppearanceObserver()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.testAppearanceObservation() }
            }
            if let i = CommandLine.arguments.firstIndex(of: "--preview-screenshot"), CommandLine.arguments.count > i + 1 {
                let shotPath = CommandLine.arguments[i + 1]
                fputs("GLM preview screenshot: scheduled\n", stderr)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    fputs("GLM preview screenshot: fired\n", stderr)
                    guard let view = self?.previewWindow?.contentView else {
                        fputs("GLM preview screenshot: FAIL no preview window\n", stderr); exit(1)
                    }
                    view.layoutSubtreeIfNeeded()
                    if let self, self.panelDesign == .flow {
                        if CommandLine.arguments.contains("--preview-flow-gap") {
                            guard let bar = self.findPanelView(view, identifier: "GLMRole.quota.fiveHour") as? GLMQuotaBar else {
                                fputs("GLM preview screenshot: FAIL missing five-hour bar\n", stderr); exit(1)
                            }
                            bar.setRowHovered(true)
                            bar.stopMotion() // 静态夹具采集悬停终态，避免恰好截到差值线的首帧。
                            view.layoutSubtreeIfNeeded()
                            guard bar.showsDetail else {
                                fputs("GLM preview screenshot: FAIL no five-hour comparison\n", stderr); exit(1)
                            }
                        }
                        guard abs(view.bounds.width - self.panelContentWidth) < 1,
                              self.panelHeaderSlot.frame.height <= 42,
                              self.panelScroll.contentView.bounds.height > 1,
                              self.panelScroll.contentView.bounds.height + 2 >= self.panelRoot.frame.height else {
                            fputs("GLM preview screenshot: FAIL flow layout header=\(self.panelHeaderSlot.frame) clip=\(self.panelScroll.contentView.bounds) root=\(self.panelRoot.frame)\n", stderr)
                            exit(1)
                        }
                    }
                    var region = view.bounds
                    if CommandLine.arguments.contains("--preview-quota-only"),
                       let card = self?.panelCardView(.quota) {
                        region = card.convert(card.bounds, to: view).insetBy(dx: -16, dy: -8).intersection(view.bounds)
                    }
                    if let image = view.bitmapImageRepForCachingDisplay(in: region), image.pixelsWide > 0 {
                        view.cacheDisplay(in: region, to: image)
                        if let data = image.representation(using: .png, properties: [:]), !data.isEmpty {
                            do { try data.write(to: URL(fileURLWithPath: shotPath), options: .atomic); print("GLM preview screenshot: wrote \(shotPath)"); exit(0) }
                            catch { fputs("GLM preview screenshot: FAIL write \(error)\n", stderr); exit(1) }
                        }
                    }
                    fputs("GLM preview screenshot: FAIL render bounds=\(view.bounds)\n", stderr); exit(1)
                }
            }
            return
        }
        // 上次开关切换受控重启 helper 的失败回执：消费一次并提示（不静默），
        // 成功路径不产生回执文件，启动时无额外开销
        if let helperMessage = GLMLaunchAgent.consumeResultLog() {
            setUpdateMessage(helperMessage, dismissAfter: 10)
        }
        // 开机自启默认开启（用户决策 2026-11-22）：仅当用户从未显式选择且无 plist 时
        // 静默写入偏好，不 bootstrap——当前实例已在运行，bootstrap 会拉起第二实例造成
        // 菜单栏图标叠位；下次登录由 launchd 接管，更新时 update.sh 按偏好 bootstrap。
        // 显式关闭过的用户（存在选择标记）永不被静默重新开启。
        if GLMLaunchAgent.shouldAutoEnableOnLaunch(
            preview: preview,
            explicitChoiceRecorded: UserDefaults.standard.object(forKey: GLMLaunchAgent.explicitChoiceDefaultsKey) != nil,
            plistExists: isLoginItemEnabled()) {
            _ = applyLoginPreference(turningOn: true, explicit: false)
        }
        rebuildPanel()
        renderBar()
        // 面板内更新进度：状态翻转时重建面板，进度百分比由进度行自刷；
        // 菜单栏 toolTip 同步更新状态，面板关闭时更新也在后台继续
        updateProgressObserver = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateProgressDidChange() }
        // 状态栏底色变化（全屏进出/深浅模式切换）时立即按新外观重画两行余量，不再等下一次数据刷新；
        // 仅在明暗主题实际变化时执行（setImage 会再次触发 KVO，不去重会形成重画循环）。
        // 菜单栏按钮 + App 级 effectiveAppearance 双 KVO 取代旧 5s 轮询 timer（2026-11-21），
        // 系统深浅色两个方向切换都进入同一套对账路径 reconcileBarAppearance
        attachBarAppearanceObserver()
        attachAppAppearanceObserver()
        // Startup and polling stay non-interactive. Only an explicit repair/settings click
        // may open a Keychain authorization dialog; a locked item must not stall the menu bar.
        refresh(tokens: true)
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.cycle += 1
            self.refresh(tokens: GLMRefreshSchedule.slowItemsDue(cycle: self.cycle,
                every: self.tokenEveryCycles, manual: false))
        }
        // 显式容差让系统合并定时器唤醒（Apple 节能指南建议 ≥间隔 10%；10s → 3s）
        timer?.tolerance = 3
        // 休眠唤醒补偿刷新：取消未触发的旧任务，延迟 2.5s 等网络恢复后触发全量刷新
        // （走既有 RefreshGate 去重，不强置 manualRefreshInFlight）
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleWakeRefresh()
        }
        // 更新检查：启动 20 秒后首查（避开启动网络高峰），此后每 30 分钟；
        // 打开菜单也会触发一次（同一 interval 节流，不增加请求频率）
        updateTimer = Timer.scheduledTimer(withTimeInterval: UpdateCheck.interval, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }
        updateTimer?.tolerance = 60
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkForUpdate() }
    }

    private func scheduleWakeRefresh() {
        wakeRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.wakeRefreshWorkItem = nil
            self.refresh(tokens: true)
        }
        wakeRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // 退出前清理定时器、观察者与唤醒延迟任务，并等 status.json 待写快照排空：
    // 同步写盘时代「最后一次状态落盘」的行为保持不变（有界等待，写盘卡住最多 2s，不拖死退出）
    func applicationWillTerminate(_ notification: Notification) {
        if panelConfigured { GLMFlowMotion.cancel(in: panelController.view) }
        timer?.invalidate(); timer = nil
        updateTimer?.invalidate(); updateTimer = nil
        statusItemAppearanceObs = nil
        appAppearanceObs = nil
        wakeRefreshWorkItem?.cancel()
        wakeRefreshWorkItem = nil
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        if let observer = backgroundObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            backgroundObserver = nil
        }
        if let observer = updateProgressObserver {
            NotificationCenter.default.removeObserver(observer)
            updateProgressObserver = nil
        }
        _ = statusWriter.waitForIdle(timeout: 2)
    }

    /// 菜单栏图标 + 面板的统一渲染入口（每次数据合并后调用）
    func updateUI() {
        renderBar()
        rebuildPanel()
    }

    // 过期判定：距最后成功超过阈值即过期；有数据但 lastOK 为 nil（异常情况）也视为过期。
    // 无数据不算过期——菜单里本就显示"暂无数据"，无需再标注。
    func isStale(_ lastOK: Date?, hasData: Bool, after: TimeInterval) -> Bool {
        GLMFreshness.isStale(lastSuccess: lastOK, hasData: hasData, now: Date(), after: after)
    }
    var fiveHourStale: Bool { isStale(fiveHourLastOK, hasData: usage.fiveHour != nil, after: quotaStaleAfter) }
    var weekStale: Bool { isStale(weekLastOK, hasData: usage.week != nil, after: quotaStaleAfter) }
    // 按自然日统计的窗口在换日后立即待更新，不能把昨日快照当作今日的新数据。
    private func usageStale(_ lastOK: Date?, hasData: Bool) -> Bool {
        GLMFreshness.isUsageStale(lastSuccess: lastOK, hasData: hasData, now: Date(), after: tokensStaleAfter)
    }
    var tokensTodayStale: Bool { usageStale(tokensTodayLastOK, hasData: usage.tokensToday != nil) }
    var tokens7dStale: Bool { usageStale(tokens7dLastOK, hasData: usage.tokens7d != nil) }
    var tokens30dStale: Bool { usageStale(tokens30dLastOK, hasData: usage.tokens30d != nil) }
    var toolsStale: Bool { usageStale(toolsLastOK, hasData: usage.tools30d != nil) }
    var fiveHourCardsStale: Bool {
        isStale(fiveHourCardsLastOK, hasData: usage.resetCards?.fiveHour != nil, after: cardsStaleAfter)
    }
    var weekCardsStale: Bool {
        isStale(weekCardsLastOK, hasData: usage.resetCards?.week != nil, after: cardsStaleAfter)
    }
    var subscriptionStale: Bool {
        isStale(subscriptionLastOK, hasData: usage.subscription != nil, after: cardsStaleAfter)
    }
    // 每日桶与周期用量共用换日和 30 分钟过期规则。
    var dailyStale: Bool {
        usageStale(dailyLastOK, hasData: usage.dailyTokens != nil)
    }

    private func attachBarAppearanceObserver() {
        statusItemAppearanceObs = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.renderBarIfThemeChanged() }
        }
    }

    /// App 级 effectiveAppearance KVO（取代旧 5s 轮询 timer）：系统深浅色切换、App 外观覆盖
    /// 变化都会触发；处理路径与轮询完全一致（reconcileBarAppearance）。
    private func attachAppAppearanceObserver() {
        appAppearanceObs = NSApp.observe(\.effectiveAppearance, options: []) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.reconcileBarAppearance()
                self?.applyBackgroundStyle()
            }
        }
    }

    private func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 外观不一致既可能是按钮粘滞，也可能是深色壁纸或双屏的正常状态。
    /// 因此只重建不缓存的动态颜色图片，让实际菜单栏绘制上下文决定颜色。
    func reconcileBarAppearance() {
        guard let button = statusItem?.button else { return }
        let appDark = isDark(NSApp.effectiveAppearance)
        let buttonDark = isDark(button.effectiveAppearance)
        if buttonDark != appDark {
            renderBar(force: true)
        } else {
            renderBarIfThemeChanged()
        }
    }

    /// 仅当按钮解析出的明暗主题与上次渲染快照不同时才重画（防止 setImage↔KVO 循环）。
    func renderBarIfThemeChanged() {
        guard let button = statusItem?.button else { return }
        let dark = isDark(button.effectiveAppearance)
        guard dark != barThemeDark else { return }
        renderBar()
    }

    // 菜单栏显示：5H / 7D 两行堆叠（显示余额）；峰谷/过期 emoji 作为 badge 向左突出，正文列保持对齐
    // （⚠️ 放在峰谷 emoji 之后，不影响 Peak 判定；token 组无菜单栏行，仅在下拉菜单标注）
    /// 进度行自己更新百分比。安装失败由更新控制器提示一次，面板恢复更新入口。
    private func updateProgressDidChange() {
        let progress = UpdateProgressController.shared
        let active = progress.isActive
        if active != updateProgressWasActive || progress.phase == .failed {
            updateProgressWasActive = active
            rebuildPanel()
        }
        renderBar()
    }

    /// 菜单栏两行的速度档位：与 renderBar 共用 muted 与剩余比例判定，供渲染与预览期望断言复用同一来源。
    func menuBarPaceTiers(now: Date) -> (line1: MenuBarPaceTier?, line2: MenuBarPaceTier?) {
        func liveRemaining(_ entry: LimitEntry?) -> Double? {
            if let reset = entry?.reset, reset <= now { return nil }
            return entry?.usedRemainingRatio
        }
        let mutedFive = fiveHourStale || usage.fiveHourError != nil || usage.fiveHourWarning != nil
        let mutedWeek = weekStale || usage.weekError != nil || usage.weekWarning != nil
        return (
            MenuBarPaceTier.make(remainingRatio: liveRemaining(usage.fiveHour), entry: usage.fiveHour,
                                 kind: .fiveHour, lastOK: fiveHourLastOK, now: now, muted: mutedFive),
            MenuBarPaceTier.make(remainingRatio: liveRemaining(usage.week), entry: usage.week,
                                 kind: .sevenDay, lastOK: weekLastOK, now: now, muted: mutedWeek)
        )
    }

    func renderBar(force: Bool = false) {
        guard !showcase else { return }
        let now = Date()
        let peak = Peak.evaluate(at: now)
        let notice = GLMResetCardPresentation.menuBarNotice(
            cards: usage.resetCardsError == CredStore.newCredentialMessage ? nil : usage.resetCards,
            fiveHourFresh: !fiveHourCardsStale && usage.fiveHourCardsError == nil && !inventory.awaiting.contains(.fiveHour),
            weekFresh: !weekCardsStale && usage.weekCardsError == nil && !inventory.awaiting.contains(.week), now: now)
        func liveRemaining(_ entry: LimitEntry?) -> Double? {
            if let reset = entry?.reset, reset <= now { return nil }
            return entry?.usedRemainingRatio
        }
        let fiveRemaining = liveRemaining(usage.fiveHour)
        let weekRemaining = liveRemaining(usage.week)
        let marks1 = [peak.emoji, fiveHourStale ? "⚠️" : nil].compactMap { $0 }
        let marks2: [String] = weekStale ? ["⚠️"] : []
        let mutedFive = fiveHourStale || usage.fiveHourError != nil || usage.fiveHourWarning != nil
        let mutedWeek = weekStale || usage.weekError != nil || usage.weekWarning != nil
        let pace = menuBarPaceTiers(now: now)
        let line1 = StackImage.Line(badge: marks1.joined(), label: "5H",
                                    value: Fmt.pct(fiveRemaining), remaining: fiveRemaining, muted: mutedFive,
                                    paceTier: pace.line1)
        let line2 = StackImage.Line(badge: marks2.joined(), label: "7D",
                                    value: Fmt.pct(weekRemaining), remaining: weekRemaining, muted: mutedWeek,
                                    paceTier: pace.line2)
        let appearance = statusItem.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        let dark = isDark(appearance)
        barThemeDark = dark
        // toolTip 显示最后成功时间而非渲染时间：断网时能直接看出数据有多旧
        var toolTip = "GLM 余额 · 5H最后成功 \(Fmt.lastOK(fiveHourLastOK))"
            + " · 7D最后成功 \(Fmt.lastOK(weekLastOK))"
            + " · 今日Token最后成功 \(Fmt.lastOK(tokensTodayLastOK))"
            + " · 7天Token最后成功 \(Fmt.lastOK(tokens7dLastOK))"
            + " · 30天Token最后成功 \(Fmt.lastOK(tokens30dLastOK))"
            + " · MCP最后成功 \(Fmt.lastOK(toolsLastOK))"
        if UpdateProgressController.shared.isActive {
            toolTip += " · \(UpdateProgressController.shared.statusLine)"
        }
        if let notice { toolTip = notice + "\n" + toolTip }
        let renderKey = BarRenderKey(line1: line1, line2: line2, dark: dark, toolTip: toolTip)
        if force || statusItem.button?.image == nil || renderKey != lastBarRenderKey {
            statusItem.button?.image = StackImage.make(line1: line1, line2: line2, expiringCard: notice != nil)
            let spokenFive = (mutedFive ? "上次 " : "") + line1.value
            let spokenWeek = (mutedWeek ? "上次 " : "") + line2.value
            statusItem.button?.setAccessibilityLabel("GLM 余额，5 小时 \(spokenFive)，7 天 \(spokenWeek)" + (notice.map { "，" + $0 } ?? ""))
            statusItem.button?.title = ""
            statusItem.button?.toolTip = toolTip
            lastBarRenderKey = renderKey
        }
        writeStatus(line1: (marks1.isEmpty ? "" : marks1.joined() + " ") + "\(line1.label) \(line1.value)",
                    line2: (marks2.isEmpty ? "" : marks2.joined() + " ") + "\(line2.label) \(line2.value)",
                    peakLine: peak.line)
    }

    // status.json 写盘（2026-11-21 加固）：主线程只构造不可变快照提交；原子写、内容去重与
    // ≥60s 心跳、写盘合并都由 GLMStatusWriter 在专用串行队列完成，不再占用主线程。
    // 旧 1s 限频由写盘器去重取代（时间戳字段剔除出比对 payload，更新下载高频 renderBar 不再触发写盘）。
    private lazy var statusWriter: GLMStatusWriter = {
        // 预览/GUI 回归进程与自检同款隔离：不写真实自诊断文件（临时目录，系统自动回收）
        GLMStatusWriter(directory: preview ? GLMPreviewMode.artifactPath("GlmUsage-preview-status") : Self.supportDir)
    }()

    // 自诊断：把渲染内容经 GLMStatusWriter 写到本地，便于排查
    private func writeStatus(line1: String, line2: String, peakLine: String) {
        let now = Date()
        // 重置卡/套餐自诊断（只含到期时间与名称，不含任何密钥）
        var cardsStatus: [String] = []
        if let c = usage.resetCards {
            cardsStatus += GLMFreshness.availableCards(c.fiveHour ?? [], now: Date())
                .map { "5h:" + Fmt.fullTime.string(from: $0) }
            cardsStatus += GLMFreshness.availableCards(c.week ?? [], now: Date())
                .map { "week:" + Fmt.fullTime.string(from: $0) }
        }
        let lastSuccess: [String: String] = [
            "fiveHour": fiveHourLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "week": weekLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tokensToday": tokensTodayLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tokens7d": tokens7dLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tokens30d": tokens30dLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "tools30d": toolsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "daily": dailyLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "fiveHourCards": fiveHourCardsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "weekCards": weekCardsLastOK.map { Fmt.iso8601.string(from: $0) } ?? "",
            "subscription": subscriptionLastOK.map { Fmt.iso8601.string(from: $0) } ?? ""
        ]
        let stale: [String: Bool] = [
            "fiveHour": fiveHourStale, "week": weekStale,
            "tokensToday": tokensTodayStale, "tokens7d": tokens7dStale,
            "tokens30d": tokens30dStale, "tools30d": toolsStale,
            "daily": dailyStale,
            "fiveHourCards": fiveHourCardsStale, "weekCards": weekCardsStale,
            "subscription": subscriptionStale
        ]
        let errors: [String: String] = [
            "fiveHour": usage.fiveHourError ?? "", "week": usage.weekError ?? "",
            "tokensToday": usage.tokensTodayError ?? "", "tokens7d": usage.tokens7dError ?? "",
            "tokens30d": usage.tokens30dError ?? "", "tools30d": usage.toolsError ?? "",
            "localSamples": localModelStatsError ?? "", "daily": usage.dailyTokensError ?? "",
            "fiveHourCards": usage.fiveHourCardsError ?? "", "weekCards": usage.weekCardsError ?? "",
            "subscription": usage.subscriptionError ?? ""
        ]
        var info: [String: Any] = [
            "line1": line1,
            "line2": line2,
            "peak": peakLine,
            "updatedAt": Fmt.iso8601.string(from: now),
            "lastAttemptAt": Fmt.iso8601.string(from: lastAttemptAt),
            "version": BuildInfo.version,
            "updateAvailable": UpdateChecker.shared.available,
            "lastSuccess": lastSuccess,
            "stale": stale,
            "errors": errors,
            "warnings": ["fiveHour": usage.fiveHourWarning ?? "", "week": usage.weekWarning ?? ""],
            "fiveHourRemaining": usage.fiveHour?.usedRemainingRatio ?? -1,
            "weekRemaining": usage.week?.usedRemainingRatio ?? -1,
            "level": usage.level ?? "",
            "quotaError": usage.quotaError ?? "",
            "tokensError": usage.tokensError ?? "",
            "localUsageIncluded": usageScope?.includesLocal == true,
            "localStartCallsToday": usage.tokensToday?.startCalls ?? 0,
            "localStartTokensToday": usage.tokensToday?.startTokens ?? 0,
            "todayCalls": usage.tokensToday?.totalCalls ?? -1,
            "todayTokens": usage.tokensToday?.totalTokens ?? -1,
            "todayModelCount": usage.tokensToday.map { TokenModelList.visible($0.byModel).count } ?? 0,
            "dailyLatestTokens": usage.dailyTokens?.last?.tokens ?? -1,
            "resetCards": cardsStatus,
            "pendingResets": pendingResetKeys.keys.filter { ResetCardType(rawValue: $0) != nil }.sorted(),
            "subscription": usage.subscription?.name ?? "",
            "subscriptionExpire": usage.subscription?.expireDate.map { Fmt.iso8601.string(from: $0) } ?? ""
        ]
        if !preview, let issue = CredStore.savedPlanReadIssue {
            info["savedPlanReadIssue"] = issue    // 仅系统错误码或非交互保护失败，不记录条目或凭据
        }
        statusWriter.submit(GLMStatusWriter.Snapshot(payload: info))
    }

    // 下拉面板
    // 历史上此处还构造过一个 NSMenu（menu delegate 从未接线、从未展示，文案需人肉与面板同步）；
    // 2026-11-08 review 确认死代码后整段切除。面板打开时的刷新与更新检查在 togglePanel 内完成。

    /// 面板显示状态的统一判定：Popover 弹出中，或 preview 预览窗口模式（无 Popover，常显）。
    var panelDisplayed: Bool { popover.isShown || (preview && !previewPopover) }

    /// 数据合并后的统一重建入口。
    /// force=true：结构性变化（显隐/排序/恢复默认/展开收起/设置页进出/确认横幅/进度行/用卡在途），
    /// 无条件整棵重建，不走快照短路。
    /// force=false（数据路径）：
    /// - 面板未显示 → 只标脏，不拆建（打开路径 togglePanel 保证打开即最新）；
    /// - 面板显示中 → 增量刷新，确认横幅由装配层保留，不能冻结账号、有效期或图表。
    func rebuildPanel(force: Bool = false) {
        if force { buildPanel(); return }
        if !panelConfigured { buildPanel(); return }
        guard panelDisplayed else {
            _ = validatedRefreshReceipt(at: Date())
            panelDirty = true
            return
        }
        let snapshot = currentPanelSnapshot()
        guard snapshot != lastPanelSnapshot else {
            panelDirty = false
            return
        }
        applyPanelSnapshot(snapshot)
    }

    @objc func restoreDefaultPanelLayout() {
        panelLayout = panelDesign.defaultLayout
        persistPanelLayout()
        showingCardSettings = false
        rebuildPanel(force: true)
    }

    /// 只让内容短暂退场，避免在已展示的长面板上切换 NSPopover.animates 时延迟收起。
    /// 外部点击、悬停离开和减少动态效果仍走系统即时关闭。
    private func closePanel() {
        guard pendingPanelClose == nil else { return }
        guard panelDesign == .flow, !GLMFlowMotion.solid, !GLMFlowMotion.increasedContrast,
              GLMFlowMotion.allowed(panelController.view),
              let layer = panelController.view.layer else { popover.performClose(nil); return }
        let session = panelSession
        let close = DispatchWorkItem { [weak self] in
            guard let self, self.panelSession == session, self.pendingPanelClose != nil else { return }
            self.pendingPanelClose = nil
            if self.popover.isShown { self.popover.performClose(nil) }
        }
        pendingPanelClose = close
        GLMFlowMotion.animate(layer, "opacity", from: layer.presentation()?.opacity ?? 1,
                              to: 0.25, duration: GLMFlowMotion.quick)
        DispatchQueue.main.asyncAfter(deadline: .now() + GLMFlowMotion.quick, execute: close)
    }

    @discardableResult
    private func interruptPanelClose() -> Bool {
        guard let close = pendingPanelClose else { return false }
        close.cancel()
        pendingPanelClose = nil
        panelController.view.layer?.removeAnimation(forKey: GLMFlowMotion.prefix + "opacity")
        return true
    }

    @objc func togglePanel() {
        if showcase { previewWindow?.makeKeyAndOrderFront(nil); return }
        if popover.isShown {
            if interruptPanelClose() { return }
            // hover 打开且未固定：首次点击转常开（pin，Status Trio 语义，防误关），不关闭
            if panelPresentedByHover {
                pinHoverPanel()
                return
            }
            closePanel()
            return
        }
        openPanel(byHover: false)
    }

    /// pin 只改变展示来源，不改凭据、连接代次、历史归属或用卡状态。
    /// 等当前鼠标事件结束后再替换头部，避免正在处理的按钮视图被同步拆建。
    func pinHoverPanel() {
        interruptPanelClose()
        guard panelPresentedByHover else { return }
        panelPresentedByHover = false
        panelHoverController?.cancelPending()
        let session = panelSession
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panelSession == session, self.popover.isShown, !self.panelPresentedByHover else { return }
            if self.trackingPanelMenu { self.pendingPinReveal = true }
            else { self.rebuildPanel() }
        }
    }

    func capturePanelReadingPosition() -> GLMPanelReadingPosition {
        let cards = Dictionary(uniqueKeysWithValues: GLMPanelCardID.allCases.compactMap { id in
            panelCardView(id).map { (id.rawValue, $0 as NSView) }
        })
        return GLMPanelReadingPosition(stack: panelRoot, cards: cards, clip: panelScroll.contentView)
    }

    /// 打开后按首个可见卡片恢复；hover 始终回顶部。卡片消失时 target 自动回退到旧 Y。
    func restorePanelReadingPosition(_ position: GLMPanelReadingPosition?) {
        let scroll = panelScroll
        scroll.layoutSubtreeIfNeeded()
        let cards = Dictionary(uniqueKeysWithValues: GLMPanelCardID.allCases.compactMap { id in
            panelCardView(id).map { (id.rawValue, $0 as NSView) }
        })
        let requested = position?.target(in: panelRoot, cards: cards) ?? 0
        let maxY = max(0, panelRoot.frame.height - scroll.contentView.bounds.height)
        let y = min(maxY, max(0, requested))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// 打开面板。hover 打开与点击打开共用全路径（打开即最新、门控去重的刷新与更新检查），
    /// 仅来源标记与 panelPresentedByHover 语义不同；`refreshData=false` 用于模态弹窗返回后
    /// 原位恢复面板展示反馈，避免触发额外网络刷新。
    private func openPanel(byHover: Bool, refreshData: Bool = true) {
        panelSession &+= 1
        interruptPanelClose()
        panelPresentedByHover = byHover
        if panelDesign == .flow, refreshData {
            flowDetails = preview && CommandLine.arguments.contains("--preview-flow-details")
            flowPeakExpanded = preview && CommandLine.arguments.contains("--preview-flow-peak")
            savedPanelReadingPosition = nil
        }
        resetDetailsExpanded = nil
        flowDailyDays = 30
        dailySelectedIndex = nil
        dailyBaselineDay = nil
        if !preview && refreshData { refresh(tokens: false); checkForUpdate() }
        // 打开即最新：dailySelectedIndex 重置与关闭期间的数据变化都在此刻落树。
        // 快照一致（含未选中日的干净状态）时沿用现树，秒开；脏（关闭期有变化）则先重建再显示。
        if panelConfigured {
            let snapshot = currentPanelSnapshot()
            if snapshot != lastPanelSnapshot { buildPanel(with: snapshot) }
            panelDirty = false
        } else {
            rebuildPanel()
        }
        if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if popover.isShown {
                // 挂窗后同步落定实际材质，后续相同的外观通知无需重排或淡入。
                applyBackgroundStyle(opening: true)
                syncShownPanelHeight()
                // 打开时避免 AppKit 默认聚焦标题按钮，按 Tab 后再进入控件。
                panelController.view.window?.makeFirstResponder(nil)
                installClickMonitors()
                panelHoverController?.installPanelTrackingIfNeeded()
                // 窗口已出现且关闭期重建不再恢复旧 Y；同步落定本次打开唯一的滚动决策。
                // 不依赖 main queue 的下次调度，避免快速重开时锚点尚未恢复就被读取。
                restorePanelReadingPosition(byHover ? nil : savedPanelReadingPosition)
                syncPanelIndicators()
            }
        }
        tracePopover(byHover ? "hover-open" : "open")
    }

    /// 模态连接设置 / 钥匙串授权弹窗会因 transient behavior 自动收起 popover；
    /// 展示反馈提示后按触发上下文决定恢复策略：
    /// - 同步模态返回（`.modalReturn`）：下一主队列 tick 激活应用并重展为常开面板，避免与
    ///   `NSAlert` / `SecurityAgent` 退场竞争焦点导致 `.transient` popover 闪关或无法 Esc 关闭；
    /// - 异步网络回调（`.asyncCallback`）：仅在应用仍活跃或面板已打开时展示/转常开，用户切走时不抢焦点打断。
    func presentPanelForFeedback(trigger: PanelFeedbackTrigger) {
        switch panelFeedbackPresentationAction(
            isPreview: preview,
            isShown: popover.isShown,
            presentedByHover: panelPresentedByHover,
            trigger: trigger,
            appIsActive: NSApp.isActive
        ) {
        case .none:
            break
        case .pin:
            pinHoverPanel()
        case .reopen:
            panelHoverController?.cancelPending()
            if trigger == .modalReturn {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, !self.preview, !self.popover.isShown else { return }
                    self.panelHoverController?.cancelPending()
                    NSApp.activate(ignoringOtherApps: true)
                    self.openPanel(byHover: false, refreshData: false)
                }
            } else {
                openPanel(byHover: false, refreshData: false)
            }
        }
    }

    /// 状态栏图标的屏幕矩形（悬停几何与点击判定的共用基准）。
    private func statusItemButtonScreenFrame() -> NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    /// 没有活跃比较时，Esc 才交给 Popover 关闭。
    func cancelDailyComparisonForEscape() -> Bool {
        guard dailyBaselineDay != nil else { return false }
        if let canvas = findPanelView(panelController.view, identifier: "GLMRole.daily.canvas") as? GLMDailyChartCanvas,
           canvas.cancelComparison() { return true }
        // 每日卡折叠或正在替换时没有 canvas，仍需清掉会话内基准，避免下一次 Esc 被吞。
        dailyBaselineDay = nil
        lastPanelSnapshot?.daily.baselineDay = nil
        return true
    }

    func handlePanelEscape() -> Bool {
        if showingCardSettings {
            if cardSettingsEditor?.cancelDrag() != true { finishCardSettings() }
            return true
        }
        if updateConfirmation != nil {
            cancelUpdateConfirmation()
            return true
        }
        if showingFailureDetails {
            toggleFailureDetails()
            return true
        }
        func cancel(_ id: GLMPanelCardID) -> Bool {
            switch id {
            case .daily: return cancelDailyComparisonForEscape()
            case .history:
                guard panelDesign == .flow, historyBrowser.comparisonID != nil else { return false }
                if let canvas = historyCanvasForFocus, canvas.window != nil {
                    canvas.onCancelComparison?()
                } else {
                    historyBrowser.comparisonID = nil
                    lastPanelSnapshot?.history.browser.comparisonID = nil
                }
            case .quota:
                guard pinnedFlowReading != nil else { return false }
                pinFlowReading(nil)
            default: return false
            }
            return true
        }
        let comparisons: [GLMPanelCardID] = [.daily, .history, .quota]
        if let focus = panelController.view.window?.firstResponder as? NSView,
           let active = comparisons.first(where: { id in
               panelCardView(id).map { focus.isDescendant(of: $0) } ?? false
           }), cancel(active) { return true }
        return comparisons.contains(where: cancel)
    }

    @objc func toggleFailureDetails() {
        showingFailureDetails.toggle()
        rebuildPanel(force: true)
    }

    func installClickMonitors() {
        removeClickMonitors()
        let session = panelSession
        // 离线交互测试使用 applicationDefined，不让其他应用中的真实点击关闭测试弹层。
        if !GLMPreviewMode.current.testingPopover {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                let location = NSEvent.mouseLocation
                DispatchQueue.main.async {
                    guard let self = self, self.panelSession == session, self.popover.isShown, !self.trackingPanelMenu else { return }
                    if let button = self.statusItem.button, let window = button.window,
                       window.convertToScreen(button.convert(button.bounds, to: nil)).contains(location) { return }
                    self.popover.performClose(nil)
                }
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self, self.popover.isShown else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    if self.handlePanelEscape() { return nil }
                    self.closePanel(); return nil
                }
                return event
            }
            // 合成事件（离线回归）可能没有 event.window，按 windowNumber 解析；
            // 真实用户事件语义不变：点击面板/状态栏窗口内不关，窗外关闭
            let eventWindow = event.window ?? NSApp.window(withWindowNumber: event.windowNumber)
            if eventWindow === self.panelController.view.window || eventWindow === self.statusItem.button?.window {
                // 面板内点击即固定为常开（hover 呈现语义）；图标点击由 togglePanel 分派
                if eventWindow === self.panelController.view.window { self.pinHoverPanel() }
                return event
            }
            self.popover.performClose(nil)
            return event
        }
    }

    private func removeClickMonitors() {
        if let monitor = globalClickMonitor { NSEvent.removeMonitor(monitor); globalClickMonitor = nil }
        if let monitor = localClickMonitor { NSEvent.removeMonitor(monitor); localClickMonitor = nil }
    }

    func popoverWillClose(_ notification: Notification) {
        panelSession &+= 1
        interruptPanelClose()
        pendingPinReveal = false
        if panelDesign == .flow {
            pinFlowReading(nil)
            for kind in [GLMQuotaWindowKind.fiveHour, .sevenDay] { flowBar(kind)?.setRowHovered(false) }
            historyBrowser.comparisonID = nil
        }
        GLMFlowMotion.cancel(in: panelController.view)
        // 只记录卡片 ID 和滚动几何；hover 的临时打开不会丢失此前主动阅读位置。
        if !panelPresentedByHover {
            savedPanelReadingPosition = returnReadingPosition ?? capturePanelReadingPosition()
        }
        layoutGeneration &+= 1
    }

    func popoverDidClose(_ notification: Notification) {
        updateConfirmation = nil
        showingCardSettings = false
        cardSettingsEditor = nil
        showingFailureDetails = false
        returnReadingPosition = nil
        panelPresentedByHover = false
        panelHoverController?.panelDidClose()
        removeClickMonitors()
        if previewPopover && CommandLine.arguments.contains("--preview-trace") {
            print("GLM_POPOVER_TRACE closed")
            fflush(stdout)
        }
    }

    private func toggleSection(_ id: GLMPanelCardID) {
        panelLayout.toggleSection(id)
        persistPanelLayout()
        rebuildPanel(force: true)
    }
    @objc func toggleToken() { toggleSection(.usage) }

    @objc func toggleModels(_ sender: NSButton) {
        let index = sender.tag
        guard (0..<3).contains(index) else { return }
        if expandedModelWindows.contains(index) { expandedModelWindows.remove(index) }
        else { expandedModelWindows.insert(index) }
        rebuildPanel(force: true)
    }
    @objc func toggleMCP() { toggleDetail(.mcp) }
    @objc func toggleDaily() { toggleSection(.daily) }
    @objc func toggleHistory() {
        if historyExpanded { historyBrowser.comparisonID = nil }
        toggleSection(.history)
    }
    // 版本点击等临时状态行；dismissAfter 到点后自动清除（与 CodexUsage 一致）
    func setUpdateMessage(_ message: String?, dismissAfter: TimeInterval? = nil) {
        updateMessageDismissal?.cancel()
        updateMessageDismissal = nil
        updateMessage = message
        rebuildPanel()
        if message != nil, let delay = dismissAfter {
            let dismissal = DispatchWorkItem { [weak self] in self?.setUpdateMessage(nil) }
            updateMessageDismissal = dismissal
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: dismissal)
        }
    }

    @objc func manualUpdate() {
        guard let snapshot = lastPanelSnapshot, snapshot.canCheckVersion else { return }
        if snapshot.updateAvailable { onUpdateApp(); return }
        if preview { setUpdateMessage("预览：当前已是最新版本", dismissAfter: 3); return }
        setUpdateMessage("正在检查更新…")
        UpdateChecker.shared.check(force: true) { [weak self] in
            guard let self = self else { return }
            // 后续操作的结果优先。即使用户已经关闭面板，也不会替他重开。
            guard self.updateMessage == "正在检查更新…" else { self.rebuildPanel(); return }
            if UpdateChecker.shared.available, UpdateChecker.shared.lastError == nil {
                self.setUpdateMessage(nil)
                if self.panelDisplayed, self.lastPanelSnapshot?.canCheckVersion == true { self.onUpdateApp() }
            } else {
                self.setUpdateMessage(UpdateChecker.shared.lastError ?? "当前已是最新版本", dismissAfter: 3)
            }
        }
    }

    // MARK: 开机自启（LaunchAgent）
    //
    // 决策矩阵与受控重启见 Sources/GLMLaunchAgent.swift。需要受控重启的两种结果
    // 先弹三键确认：立即重启并生效（helper 托底重启）/ 仅保存偏好（旧行为，下次
    // 登录或更新生效）/ ESC 取消不动；其余结果直接落盘并提示。

    func isLoginItemEnabled() -> Bool {
        FileManager.default.fileExists(atPath: GLMLaunchAgent.plistPath)
    }

    private func applyLoginPreference(turningOn: Bool, explicit: Bool = true) -> Bool {
        do {
            try GLMLaunchAgent.savePreference(enabled: turningOn, executablePath: Bundle.main.executablePath,
                                              at: URL(fileURLWithPath: GLMLaunchAgent.plistPath))
            if explicit { recordExplicitLoginChoice() }
            return true
        } catch {
            setUpdateMessage("开机自启设置未保存，请检查 LaunchAgents 文件夹权限。", dismissAfter: 8)
            if explicit { presentPanelForFeedback(trigger: .modalReturn) }
            return false
        }
    }

    /// ⚙ 设置菜单入口：item 的 state 表示当前生效状态，点击即翻转
    @objc private func onToggleLoginFromMenu(_ sender: NSMenuItem) {
        toggleLogin(wantEnabled: sender.state != .on)
    }

    /// 开机自启开关主体（唯一入口在 ⚙ 设置菜单）。所有落盘分支都会记录「用户已
    /// 显式选择」，此后启动不再套用默认开启。
    private func toggleLogin(wantEnabled: Bool) {
        if preview { setUpdateMessage("预览模式不会修改开机自启"); return }
        let action = GLMLaunchAgent.decide(
            wantEnabled: wantEnabled,
            state: GLMLaunchAgent.probe(binaryPath: Bundle.main.executablePath ?? ""))
        switch action {
        case .writeAndBootstrap, .removeAndRelaunch:
            presentLoginRestartConfirmation(action)
        case .writeSynced:
            guard applyLoginPreference(turningOn: true) else { return }
            setUpdateMessage("已开启开机自启（当前实例已由 launchd 接管，立即生效）", dismissAfter: 4)
        case .removeOnly:
            guard applyLoginPreference(turningOn: false) else { return }
            setUpdateMessage("已关闭开机自启（当前无受管任务，无需重启）", dismissAfter: 4)
        case .writeForeignConflict, .removeForeignConflict:
            guard applyLoginPreference(turningOn: action == .writeForeignConflict) else { return }
            setUpdateMessage("系统已加载的同名任务指向其他副本，本会话不改动 launchd 状态；偏好已保存",
                             dismissAfter: 8)
        }
    }

    /// 显式选择标记：plist 不存在无法区分「从未开启」与「显式关闭」，
    /// 存在此标记后启动默认开启逻辑永不触发。
    private func recordExplicitLoginChoice() {
        UserDefaults.standard.set(true, forKey: GLMLaunchAgent.explicitChoiceDefaultsKey)
    }

    /// 受控重启方向的三键确认：主键立即重启并生效，副键仅保存偏好（旧行为），ESC 取消不动
    private func presentLoginRestartConfirmation(_ action: GLMLaunchAgent.Action) {
        let turningOn = action == .writeAndBootstrap
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = turningOn ? "开启开机自启？" : "关闭开机自启？"
        alert.informativeText = turningOn
            ? "立即生效需要退出当前实例，由 launchd 接管后重新拉起，菜单栏图标会短暂消失后恢复。\n也可以仅保存偏好，下次登录时生效。"
            : "立即生效需要退出当前实例、解除 launchd 接管后自动重新打开（本次会话继续使用）。\n也可以仅保存偏好，下次登录时生效。"
        alert.alertStyle = turningOn ? .informational : .warning
        alert.addButton(withTitle: "立即重启并生效")
        alert.addButton(withTitle: "仅保存偏好")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            guard applyLoginPreference(turningOn: turningOn) else { return }
            let execName = ((Bundle.main.executablePath ?? "") as NSString).lastPathComponent
            let procName = execName.isEmpty
                ? GLMLaunchAgent.processName(forAppPath: Bundle.main.bundlePath)
                : execName
            let spawned = GLMLaunchAgent.spawnExitHelper(
                direction: turningOn ? .bootstrap : .bootoutThenOpen,
                waitingPID: ProcessInfo.processInfo.processIdentifier,
                appPath: Bundle.main.bundlePath,
                processName: procName)
            guard spawned else {
                setUpdateMessage("无法安排受控重启，已仅保存偏好（下次登录生效）", dismissAfter: 6)
                return
            }
            // helper 会轮询等待本进程消失；让弹窗闭合与状态写盘收尾完成后再正常退出
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
        case .alertSecondButtonReturn:
            guard applyLoginPreference(turningOn: turningOn) else { return }
            setUpdateMessage(turningOn ? "已开启开机自启（下次登录生效）" : "已关闭开机自启（下次登录生效）",
                             dismissAfter: 4)
        default:
            // 取消不动：未写/删 plist，状态未变；菜单 item 状态在下次弹出时重建
            break
        }
    }

    private var connectingPlan = false
    private(set) var keychainInteractionInFlight = false
    var refreshAfterKeychain = false
    private let keychainQueue = DispatchQueue(label: "GlmUsage.keychain-interaction", qos: .userInitiated)

    // 系统弹窗可能等待很久，不能让菜单栏主线程同步等待。授权期间合并重复点击。
    private func performKeychainInteraction<T>(_ operation: @escaping () -> T,
                                                finish: @escaping (AppDelegate, T) -> Void) {
        guard !keychainInteractionInFlight, !preview else { return }
        keychainInteractionInFlight = true
        setUpdateMessage("正在等待钥匙串响应…")
        keychainQueue.async { [weak self] in
            let outcome = operation()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.keychainInteractionInFlight = false
                finish(self, outcome)
                if self.refreshAfterKeychain { self.refreshAfterChange() }
            }
        }
    }

    private func reconcileUnconfirmedPlanChange() {
        // 传输中断后写操作可能已生效。停用旧缓存，下一轮只查询现状，不重发写入。
        CredStore.invalidateUnconfirmedPlan()
        clearPlanDisplay()
        bindHistoryContext(nil)
        setUpdateMessage("钥匙串操作结果待确认，正在重新读取", dismissAfter: 8)
        updateUI()
        refreshAfterChange()
    }

    @objc func onRepairConnection() {
        switch GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError) {
        case .unlock: onUnlockCredentials()
        case .settings: onConnectPlan()
        case .none: if !preview { refresh(tokens: true, manual: true) }
        }
    }

    /// Interactive authorization is restricted to the credential source that is locked.
    @objc private func onUnlockCredentials() {
        if preview { setUpdateMessage("预览模式：解锁凭据，不访问真实钥匙串", dismissAfter: 3); return }
        guard !connectingPlan, !keychainInteractionInFlight else { return }
        NSApp.activate(ignoringOtherApps: true)
        let savedLocked = usage.quotaError == CredStore.keychainUnavailableMessage
        let systemLocked = usage.quotaError == CredStore.v2LockedMessage || usage.resetCardsError == CredStore.v2LockedMessage
        performKeychainInteraction({
            let savedOK = savedLocked && CredStore.unlockSavedKey()
            let systemOK = systemLocked && CredStore.unlockZCodeKey()
            return savedOK || systemOK
        }) { app, unlocked in
            if unlocked {
                app.setUpdateMessage("凭据已解锁，正在恢复自动读取", dismissAfter: 4)
                app.refreshAfterChange()
            } else {
                app.setUpdateMessage("暂时无法解锁钥匙串，可重试或点击「GLM 用量」检查连接", dismissAfter: 8)
            }
            app.presentPanelForFeedback(trigger: .asyncCallback)
        }
    }

    @objc func onConnectPlan() {
        guard !connectingPlan, !keychainInteractionInFlight else { return }
        if showcase { setUpdateMessage("离线预览不连接账号", dismissAfter: 3); return }
        if !preview && CredStore.hasEnvironmentKey {
            setUpdateMessage("当前由 GLM_API_KEY 指定套餐，请先移除该环境变量再连接", dismissAfter: 6)
            presentPanelForFeedback(trigger: .modalReturn)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "连接设置"
        alert.informativeText = "默认自动读取 ZCode。仅在自动读取不可用或需要切换来源时，填写套餐 API Key；验证成功后安全保存在本机钥匙串。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "套餐 API Key"
        alert.accessoryView = field
        alert.addButton(withTitle: "验证并连接")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "获取 API Key")
        // 解锁入口覆盖两类钥匙串条目：本应用的已保存连接、ZCode 新版凭据的系统密钥
        let canUnlock = !preview && GLMConnectionRecovery.action(quotaError: usage.quotaError, resetError: usage.resetCardsError) == .unlock
        if canUnlock { alert.addButton(withTitle: "解锁凭据") }
        if canUnlock {
            alert.informativeText = "粘贴套餐 API Key，或选「解锁凭据」恢复自动读取（首次会弹钥匙串授权，请点「始终允许」）。"
        }
        // 已连接时可放弃手动连接，回退到 ZCode 凭据库自动读取（enc:v2 解密可用后的推荐模式）
        let canDisconnect = !preview && CredStore.isSavedKeyActive
        if canDisconnect { alert.addButton(withTitle: "断开连接，改用自动读取") }
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        if canUnlock && response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 {
            onUnlockCredentials()
            return
        }
        if canDisconnect && response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + (canUnlock ? 4 : 3) {
            performKeychainInteraction({ CredStore.forgetSavedKey() }) { app, outcome in
                switch outcome {
                case .unknown: app.reconcileUnconfirmedPlanChange()
                case .failed:
                    app.setUpdateMessage("未能从钥匙串移除套餐，已保留当前连接。请解锁后重试。", dismissAfter: 8)
                case .confirmed:
                    app.clearPlanDisplay()
                    app.bindHistoryContext(nil)
                    app.updateUI()
                    app.setUpdateMessage("已断开连接，改用 ZCode 凭据自动读取", dismissAfter: 5)
                    app.refreshAfterChange()
                }
                app.presentPanelForFeedback(trigger: .asyncCallback)
            }
            return
        }
        if preview { setUpdateMessage("预览模式：不连接真实套餐", dismissAfter: 3); return }
        if response == .alertThirdButtonReturn {
            if let url = URL(string: "https://bigmodel.cn/coding-plan/personal/overview") { NSWorkspace.shared.open(url) }
            return
        }
        guard response == .alertFirstButtonReturn else { return }
        let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.stringValue = ""
        guard !key.isEmpty else {
            setUpdateMessage("请输入套餐 API Key", dismissAfter: 4)
            presentPanelForFeedback(trigger: .modalReturn)
            return
        }
        guard CredStore.isValidPlanKey(key) else {
            setUpdateMessage("请只粘贴套餐 API Key", dismissAfter: 4)
            presentPanelForFeedback(trigger: .modalReturn)
            return
        }
        connectingPlan = true
        setUpdateMessage("正在验证套餐…")
        presentPanelForFeedback(trigger: .modalReturn)
        Fetcher.fetchQuota(apiKey: key, rawKey: true) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.connectingPlan = false
                self.performKeychainInteraction({
                    GLMPlanConnection.commit(result, key: key, save: GLMPlanKeychain.save)
                }) { app, outcome in
                    switch outcome {
                    case .invalid:
                        app.setUpdateMessage("验证失败，请检查套餐 API Key 和网络后重试", dismissAfter: 8)
                    case .saveFailed:
                        app.setUpdateMessage("无法保存到钥匙串，请解锁或允许访问后重试", dismissAfter: 8)
                    case .unknown: app.reconcileUnconfirmedPlanChange()
                    case .connected:
                        if !CredStore.isSavedKeyActive { app.clearPlanDisplay() }
                        CredStore.useSavedKey(key)
                        app.bindPlanCredential(CredStore.loadPlanCredentialTyped())
                        app.lastAttemptAt = Date()
                        app.applyQuota(result)
                        app.setUpdateMessage("套餐已连接，正在刷新", dismissAfter: 5)
                        app.refreshAfterChange()
                    }
                    app.presentPanelForFeedback(trigger: .asyncCallback)
                }
            }
        }
    }

    @objc func onRefresh() {
        if preview {
            if showcase { simulateShowcaseRefresh(); return }
            if previewPopover {
                // 离线预览走同一状态机：立即禁点，0.3s 完成双通道（不触网、不写生产 UserDefaults）。
                guard let token = beginManualRefresh() else { return }
                setUpdateMessage("正在刷新预览…")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self = self else { return }
                    self.completeManualChannel(.quota, token: token)
                    self.completeManualChannel(.slow, token: token)
                    self.setUpdateMessage("预览数据已刷新")
                }
            } else { setUpdateMessage("预览数据已刷新") }
            return
        }
        refresh(tokens: true, manual: true)
    }

    // 新版本通过面板更新按钮和版本号圆点提示。后台检查失败不会弹窗。
    private func checkForUpdate() {
        UpdateChecker.shared.check { [weak self] in self?.updateUI() }
    }

    static var supportsLiquidGlass: Bool {
        if #available(macOS 26.0, *) { return true }; return false
    }
    func applyBackgroundStyle(opening: Bool = false) {
        let material = currentPanelMaterial()
        panelBackground.isHidden = material.style == .classicMaterial
        panelEffect.isHidden = material.style != .classicMaterial
        let changed = panelMaterialVeil.apply(material)
        if opening, var snapshot = lastPanelSnapshot {
            // 打开前刚同步过数据，只修正实际挂窗后的材质。
            guard snapshot.material != material else { return }
            snapshot.material = material
            applyPanelSnapshot(snapshot, opening: true)
            return
        }
        // 增量更新保留编辑器实例、撤销状态和更新说明的阅读位置。
        if changed, panelConfigured { rebuildPanel() }
    }
    func makePanelSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let labelFont = NSFont.menuFont(ofSize: 0)
        // 为缩进的勾选列预留空间，避免切换悬停开关后菜单边缘和箭头左右跳动。
        menu.minimumWidth = labelFont.pointSize * 20

        func addHeader(_ title: String) {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        }

        func addAction(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }

        if showcase {
            addPreviewScenes(to: menu)
            menu.addItem(.separator())
        }
        addHeader("外观与布局")
        addStyleMenuItems(to: menu, labelFont: labelFont)
        let cards = addAction("卡片显示与排序…", #selector(showCardSettings))
        cards.isEnabled = !showingCardSettings

        menu.addItem(.separator())
        addHeader("通用设置")
        if !preview, let scope = usageScope, let pair = scope.pair {
            let option = addAction("合计本机 ZCode 用量", #selector(toggleLocalUsage(_:)))
            option.representedObject = pair
            option.state = scope.includesLocal ? .on : .off
            option.toolTip = "仅合计当前套餐和已确认同账号的本机 Start Plan，速度与缓存仅统计本机样本。"
        }
        let hoverEnabled = panelHoverEnabled
        let hover = addAction("悬停自动展开", #selector(toggleHoverPanel))
        hover.state = hoverEnabled ? .on : .off

        let privacy = addAction("悬停时隐藏账号信息", #selector(toggleHoverPrivacy))
        privacy.indentationLevel = 1
        privacy.isEnabled = hoverEnabled
        privacy.state = hoverAccountMaskEnabled ? .on : .off
        privacy.toolTip = "仅悬停临时打开时匿名显示；点击固定后恢复真实账号信息"

        let login = addAction("开机自启", #selector(onToggleLoginFromMenu(_:)))
        login.state = isLoginItemEnabled() ? .on : .off
        let repository = addAction("GitHub 仓库", #selector(openGitHubRepository))
        repository.toolTip = UpdateCheck.repositoryURL.absoluteString

        menu.addItem(.separator())
        let quit = addAction("退出 GlmUsage", #selector(onQuit), key: "q")
        quit.keyEquivalentModifierMask = .command
        return menu
    }

    @objc func openGitHubRepository() {
        if !NSWorkspace.shared.open(UpdateCheck.repositoryURL) {
            setUpdateMessage("无法打开 GitHub 仓库", dismissAfter: 3)
        }
    }

    @objc func showPanelSettingsMenu(_ sender: NSButton) {
        presentPanelMenu(makePanelSettingsMenu(), from: sender)
    }

    func presentPanelMenu(_ menu: NSMenu, from sender: NSButton) {
        let session = panelSession
        let wasMasked = panelPresentedByHover
        if wasMasked { pinHoverPanel() }
        trackingPanelMenu = true
        let hadMonitors = !showcase && (localClickMonitor != nil || globalClickMonitor != nil)
        if hadMonitors { removeClickMonitors() }
        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: -6), in: sender)
        trackingPanelMenu = false
        guard session == panelSession, popover.isShown else { return }
        if hadMonitors { installClickMonitors() }
        if pendingPinReveal { pendingPinReveal = false; rebuildPanel() }
    }

    @objc func showCardSettings() {
        showingFailureDetails = false
        showingCardSettings = true
        rebuildPanel(force: true)
        // 打开设置页时接管焦点：否则焦点残留在 ⚙ 设置按钮上，Space 会再次弹出菜单，
        // 菜单跟踪期间 transient Popover 失去 key 被关闭（Cua 真实按键验收发现的缺陷）。
        func scan(_ view: NSView) -> GLMCardSettingsView? {
            if let editor = view as? GLMCardSettingsView { return editor }
            for subview in view.subviews {
                if let found = scan(subview) { return found }
            }
            return nil
        }
        if let editor = scan(panelController.view) {
            panelController.view.window?.makeFirstResponder(editor.initialKeyView)
        }
    }

    @objc func finishCardSettings() {
        showingCardSettings = false
        rebuildPanel(force: true)
    }
    @objc func selectBackgroundStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = GLMPanelBackgroundStyle(rawValue: raw), style != .liquidGlass || Self.supportsLiquidGlass else { return }
        backgroundStyle = style
        if !preview { UserDefaults.standard.set(style.rawValue, forKey: GLMPanelBackgroundStyle.defaultsKey) }
        applyBackgroundStyle()
    }
    var panelHoverEnabled: Bool {
        panelHoverController?.isEnabled ?? (preview ? false : GLMPanelHoverPreference.load())
    }
    @objc func toggleHoverPanel() {
        // 运行时状态以控制器为准翻转；生产同步落盘偏好，preview 不写生产 UserDefaults
        let next = !panelHoverEnabled
        if !preview { UserDefaults.standard.set(next, forKey: GLMPanelHoverPreference.defaultsKey) }
        panelHoverController?.setEnabled(next)
    }
    @objc func toggleHoverPrivacy() {
        guard panelHoverEnabled else { return }
        hoverAccountMaskEnabled.toggle()
        if !preview { UserDefaults.standard.set(hoverAccountMaskEnabled, forKey: GLMHoverPrivacyPreference.defaultsKey) }
        rebuildPanel()
    }
    func makeUpdateConfirmation(tag: String, notes: String, width: CGFloat) -> NSView {
        let content = GLMPanelStack(); content.orientation = .vertical; content.alignment = .leading; content.spacing = 7
        func add(_ view: NSView) { content.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        func textLabel(_ value: String, size: CGFloat, bold: Bool = false) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: value); label.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular); return label
        }
        content.identifier = .init("GLMUpdateConfirmation")
        add(textLabel("发现新版本 \(tag)", size: 13, bold: true))
        let current = textLabel("当前版本 \(BuildInfo.version)", size: 11); current.textColor = .secondaryLabelColor; add(current)
        add(textLabel("本次更新", size: 12, bold: true))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: width - 20, height: 100))
        text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.font = .systemFont(ofSize: 12); text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 3, height: 3); text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.string = UpdateCheck.displayNotes(notes)
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.documentView = text
        scroll.borderType = .bezelBorder
        let measured = (text.string as NSString).boundingRect(with: NSSize(width: width - 28, height: 10000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 12)]).height
        scroll.heightAnchor.constraint(equalToConstant: min(134, max(48, ceil(measured) + 18))).isActive = true; add(scroll)
        let notice = textLabel("安装完成后，应用将自动重启。", size: 11); notice.textColor = .secondaryLabelColor; add(notice)
        let actions = NSStackView(); actions.orientation = .horizontal; actions.alignment = .centerY; actions.spacing = 5
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal); actions.addArrangedSubview(spacer)
        actions.addArrangedSubview(NSButton(title: "取消", target: self, action: #selector(cancelUpdateConfirmation)))
        let install = panelButton("下载并安装", #selector(confirmUpdate), prominent: true)
        install.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(install.attributedTitle.size().width) + 20).isActive = true
        actions.addArrangedSubview(install)
        add(actions)
        return content
    }
    @objc private func cancelUpdateConfirmation() { updateConfirmation = nil; buildPanel() }
    @objc func onUpdateApp() {
        guard lastPanelSnapshot?.updateButtonVisible == true else { return }
        if preview {
            updateConfirmation = ("v99.0.0", "## 新增\n- 面板背景可自由切换\n\n## 优化\n- 更新前可查看本次变化")
            buildPanel(); return
        }
        guard let tag = UpdateChecker.shared.targetTag else { return }
        updateConfirmation = (tag, UpdateChecker.shared.releaseNotes)
        buildPanel()
    }
    @objc private func confirmUpdate() {
        guard let confirmation = updateConfirmation else { return }
        updateConfirmation = nil
        if preview { buildPanel(); return }
        guard confirmation.tag == UpdateChecker.shared.targetTag, confirmation.notes == UpdateChecker.shared.releaseNotes, UpdateChecker.shared.available else {
            setUpdateMessage("版本信息已变化，请重新查看更新说明", dismissAfter: 8); buildPanel(); return
        }
        AnonymousStats.updateConfirmed()
        if Bundle.main.bundleURL.path.contains("/AppTranslocation/") {
            UpdateProgressController.shared.finishError("无法从临时位置更新。请退出应用，将 GlmUsage.app 移到「应用程序」后重新打开。")
            return
        }
        guard let script = Bundle.main.path(forResource: "update", ofType: "sh") else {
            NSWorkspace.shared.open(UpdateCheck.releasesPage); buildPanel(); return
        }
        UpdateProgressController.shared.start(script: script, tag: confirmation.tag, appPath: Bundle.main.bundleURL.path)
        rebuildPanel()
    }

    @objc func onQuit() { NSApp.terminate(nil) }
}
