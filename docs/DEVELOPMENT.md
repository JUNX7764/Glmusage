# GlmUsage 开发与维护

> **当前工程事实源**。构建、测试、发布、接口或权限行为变化时，应在同一个提交中更新本文。
> 最后核对为 2026-12-26。

## 文档入口与效力

| 文档 | 用途 |
|---|---|
| `README.md` | 面向用户的功能、安装、更新与隐私说明 |
| `docs/DEVELOPMENT.md` | 当前构建、测试、发布和验证边界 |
| `docs/project/02-architecture.md` | 当前模块、数据流和信任边界 |
| `docs/project/07-standards.md` | 当前维护与测试约定 |
| `docs/project/10-release.md` | 当前发布资产、门禁和回滚边界 |
| `AGENTS.md` | 本机协作约定与已验证的运维经验 |
| [2026-12-26 工程审查](verification/2026-12-26-project-review.md) | 故障复现、修复结果、原生验收及剩余风险 |

判断当前行为时，优先级为：**源码与测试 → 当前工程文档 → README 与历史运维记录**。不得用空模板或历史发布记录证明现状。

## 构建

运行需要 macOS 13 或更新版本及 Apple Silicon；构建需要 macOS 26 或更新的 SDK 和 Xcode Command Line Tools；未安装 CLT 时先执行 `xcode-select --install`。

```bash
./build.sh
```

`build.sh` 重建项目内的 `GlmUsage.app`，优先使用本机 `local-codesign` 身份，缺失时回退 ad-hoc，再验证签名。脚本将入口符号链接到临时 `main.swift`，与根目录和 `Sources/` 中其余 Swift 文件一起编译。脚本负责清理临时目录。

## 原理与数据边界

- **凭据**：优先使用 `GLM_API_KEY`，其次使用用户在 GlmUsage 面板中连接的套餐 API Key，最后回退到 ZCode `~/.zcode/v2/credentials.json` 中支持的凭据（按 `coding-plan` API Key > `oauth:bigmodel:access_token` > `oauth:linked_bigmodel` 顺序，高优先级存在但不可用时绝不静默降级）。`enc:v1` 可使用 `ZCODE_CREDENTIAL_SECRET` 参与密钥派生；`enc:v2:os` 依赖系统钥匙串授权，`enc:v2:env` 不支持。`oauth:linked_bigmodel`（ZCode 4.0 `zai_cn` 关联 BigModel）解密后解析 `accessToken` 与可选 `customerId`（用于周额度历史账号域隔离，不写日志或 `status.json`，也不从 `oauth:zai_cn:user_info` 误读邮箱）。用户主动连接时先查询额度验证，成功后存入 GlmUsage 的 macOS 钥匙串条目；模态连接/解锁弹窗结束后若面板已关闭会自动重展并保持常开，确保底部结果提示可见。重置卡使用 ZCode 双 token（`zcodejwttoken` 与 BigModel `access_token` / 回退 `oauth:linked_bigmodel` 的 `accessToken`）；可读取已授权的 `enc:v2:os` 登录态。API Key 与 OAuth token 不写入仓库、日志或诊断状态。
- **凭据异常**　环境变量去除首尾空白，内部空格或控制字符会阻止连接。ZCode 的非空套餐候选按字段选择，未知封装和损坏内容都阻止降级。ZCode 系统密钥静默查询失败后，5 秒内的重复读取共用失败结果，手动刷新可提前重试，显式解锁优先。
- **连接入口**：底部不再显示「套餐设置」，顶部「GLM 用量」是无边框、可键盘访问的连接设置入口，悬停提供提示。已知凭据缺失/格式不支持、HTTP 401/403 或钥匙串未授权时显示「修复连接」；锁定优先解锁对应来源，其他凭据问题进入备用设置，HTTP 5xx/超时继续自动重试而不引导填 Key。启动不再在1.5秒后主动调用交互式解锁；启动与定时刷新仅non-interactive读取，系统授权仅由用户显式点击触发，既有已保存来源不自动删除或切换。
- **连接切换**：断开手动连接时，钥匙串删除成功或条目已不存在才回退到自动读取。切换连接时清除原连接的用量、额度、卡片和成功时间。暂时读不到凭据时保留既有用量，恢复后再核对归属。同一已确认 OAuth 账号续期可以沿用缓存。周额度刷新失败时，即使已显示「修复连接」，底栏仍标明失败或未更新项数。
- **钥匙串兼容**  后台设置 LAContext 禁止交互。旧文件钥匙串继续使用独立的进程级开关适配器，串行执行。获取或禁用开关失败时停止查询，恢复失败后在下次操作前先恢复。离线测试只注入模拟开关。
- **卡片布局**  MCP 工具、模型速度、缓存命中首次默认收起；用量情况、每日用量、额度周期回顾首次默认展开，六类折叠状态均随布局持久化。旧版已保存布局缺少 expandedDetails 时沿用三张明细卡的展开状态，缺少 expandedSections 时沿用三张内容卡的展开状态，隐藏和排序保持不变。恢复默认时清空三张明细卡的展开偏好并展开三张内容卡；设置页内可撤销一次恢复默认，Esc 可取消尚未落下的拖动排序。整行标题切换展开状态，折叠时显示摘要，周期选择器仅在展开后出现。刷新、折叠及离开卡片设置或刷新详情时，优先恢复原来正在阅读的卡片及卡内位置。
- **额度与用量**：通过智谱监控接口查询 5 小时、7 天额度、模型 Token / 调用数和 MCP 工具次数。
- **菜单栏配色**  `MenuBarPaceTier`（`Sources/GLMDisplayFormatting.swift`）只给正常态的 `5H`/`7D` 百分比上色：`difference = round(剩余比例 × 100) − (pacePermille + 5) / 10`，`>15` 青、`>5` 绿、`0…5` 默认 `labelColor`、`-5…-1` 黄、`-15…-6` 橙、`<-15` 或剩余比例 `<= 0` 红。`pacePermille` 复用 `GLMPanelSnapshot.QuotaCard.Window.pace`（剩余时间占窗口的千分比；重置时间缺失、已过或超出窗口长度时为 nil），观察时刻取该窗口 `lastOK`（缺省 `now`），与读数同一时刻，等待下一次刷新期间参考线不前移。数据过期、刷新失败或带 warning（`muted`）时数值仍为 `secondaryLabelColor` 灰字，badge 与票券列不变；`pace` 算不出时回退 `GLMRemainingColor`（≥80% 绿、≥40% 默认、≥20% 橙、其余红）。面板只用 `GLMRemainingColor`，不受影响。`StackImage.Line.paceTier` 参与 `BarRenderKey` 比较，档位变化即重绘；菜单栏不画进度条。`--self-test` 覆盖档位边界、sRGB 色值、工厂口径（lastOK 对齐、`(permille+5)/10`、耗尽强制红）和浅/深外观像素。
- **请求和错误**　携带凭据的 GET 只允许同源 HTTPS 跳转，用卡 POST 禁止跳转。接口错误只展示受控文案、数字错误码或字段名。额度重置、卡片到期时间按毫秒解释，异常日期不作为历史证据。
- **额度周期回顾**：只采集独立额度刷新通道中无警告、带有效 reset 的新鲜周额度；周期、证据、连接分区和存储边界见 `docs/project/17-quota-cycle-history.md`。
- **已保存连接的自动恢复**  首次读不到时，后续刷新按 10、30、60、300 秒的最短间隔静默重试，之后保持 300 秒间隔。手动刷新可提前重试。仅在读取成功或明确不存在时恢复原连接解析流程，并补刷额度和慢项。已有 Key、已断开、环境变量覆盖和预览不参与重试。读取失败时，诊断字段 `savedPlanReadIssue` 只给出系统错误码或静默访问保护失败标记。交互授权仍须用户点击「修复连接」。
- **更新后重复授权**  同一张本地自签证书无法保证跨版本沿用授权。正式包比对、普通用户影响和验证边界见[钥匙串与更新](verification/2026-12-19-keychain-updates.md)。
- **Start Plan 用量**：只读 `~/.zcode/cli/db/db.sqlite` 的 `model_usage`，按请求时间将国内 Start Plan 的 Token 与调用数补入今天、近 7 天、近 30 天、模型明细和每日趋势。同名模型忽略大小写合并，保留官方显示名。使用 `provider_total_tokens`，缺失时回退 `computed_total_tokens`，缓存输入已计入总数；仅纳入已结束且 Token 大于零的请求，实际重试的额外消耗保留。使用系统 SQLite3，无第三方依赖。
- **身份与去重**　`GLMUsageScope` 以套餐连接和 ZCode 同源账号标识计算配对摘要。可识别的同源 OAuth 自动启用。API Key 默认仅取服务端用量，用户确认后补本机 Start Plan。可从 ⚙ 撤销。已获用户明确确认的本机部署也可单独运行 `--confirm-local-usage`，仅更新该组合的统计偏好，不联网。凭据、邮箱、原始账号标识均不写入偏好。ZCode 账本缺少逐条账号 ID，无法从混用过的历史中自动拆分。该偏好不用于重置卡或周额度归属。
- **统计窗口和刷新**　API、本机 SQL 与每日图按含今天的 1、7、30 个本地自然日取数，起点按日历回溯 0、6、29 天，终点为同一秒。三个窗口共用一个 SQLite 只读事务和一个预载任务。Start Plan 和个人 Coding Plan 的性能样本按用量表模型对齐，缺失显示「—」。命中率只对本机有缓存计量的匹配模型按输入 Token 加权。付费 SQL 记录不再计入用量。缺库或缺表时沿用服务端值，赠送用量读取失败或超时保留旧统计与原成功时间。连接切换清除跨来源缓存并拒收旧回调。
- **换日**　首个跨日刷新会重新拉取自然日窗口。旧日发起的在途模型与工具响应不能更新新日成功时间。统计未更新前保留旧读数并标注过期。重建图表时，手选日期按日期保留，未选择或已滚出范围时跟随最新一天。缓存读数缺失、为负、超过总输入时不计入缓存命中率，独立有效的速度样本保留。
- **面板几何**　流光和经典共用 330pt 内容宽度，窄预览为 280pt。高度上限取弹层实际所在屏幕可用高度的 85%，超出后纵向滚动。重新打开时按当前屏幕校正上限。周期说明优先压缩，完整信息保留在悬停提示和辅助功能中。`--preview-flow-test --preview-quota-history --preview-quota-history-state=normal` 验证长说明、柱间移动、选中后重新展开和切换样式时宽度稳定。
- **流光额度条**　`ExplorerQuotaBarMetrics` 统一概览和明细的尺寸。左右各留 21pt，5 小时与 7 天轨道分别高 7pt 和 6pt，端头为半圆。刻度点直径 3.2pt，与参考线保持 1pt 间距。参考线在 22pt 透明画布内居中，外框为 4×16pt，深色描边 1pt，白色内芯为 2×14pt。悬停或聚焦时，底部 2pt 高的圆头差值线与参考线相隔 1pt。`--self-test` 覆盖端点、描边与经典版隔离，`--preview-flow-test` 核对实际布局。
- **打开面板**　经典和流光在点击、悬停和重开时，首帧直接显示当前读数、完整柱图和静态标志。挂窗后同步校正材质和阅读位置，后续相同的外观通知不再触发淡入。独立预览与弹层都调用 `syncPanelIndicators()` 恢复正在进行的刷新和更新指示。
- **交互动效**　经典与流光使用同一个 `GLMFlowMotion.speed = 0.75`。原时长除以速度，交互、内容、位移、反光分别约 167、247、327、647 ms。仅调整视觉时间，保持悬停意图、刷新忙碌阈值和业务回执时间不变。面板内切换样式、连接或页面时，先落实布局、键盘焦点和命中，再由 `animatePanelSwitch()` 分层显示新内容。排序行、按钮和图表画布固定，统计周期只有下划线移动。切换连接直接展示新数据，只有同一连接、同一额度窗口的有效余额才从当前屏幕值过渡。
- **图表与可访问性**　切换页面、展开图表或更改显示范围时，`GLMPlotReveal` 仅驱动可见画布的局部重绘。选择柱子立即显示最终高度，缺失值始终留空。关闭面板、控件离窗或启用减少动态效果后停止。高对比度下关闭流光光晕，降低透明度使用纯色，二者都保留不透明文字。明细与刷新按钮按字形边界和图标对齐矩形成组居中，忙碌时按进度指示器实际宽度预留。
- **额度与交互隔离**　`GLMFlowQuotaID` 核对套餐连接代次、窗口种类、积分上限、官方重置时刻、官方原始等级（去首尾空白并统一大小写）以及周历史的当前周期 ID。等级展示映射、邮箱和订阅文案只供展示。已归属的周卡持续隔离原窗口，直到历史确认换轮且面板收到对应的新额度。180 秒只限制两次候选采样之间的间隔。5 小时卡独立核对，不影响周额度。仅两端都新鲜、可验证的同一窗口允许衔接进度，过期、缺失和换连接立即替换。固定差值只在本次打开有效。流光手动收起时内容淡出约 167 ms，再次点击、外部关闭或离开当前面板会取消这次延迟操作。同轮自动刷新仅更新读数和进度。切回流光、从卡片设置返回、手动刷新确认 5 小时额度变化或确认换轮时，流光标志可短暂反光。周回顾的比较基准仅在浏览状态中保存，滚出可见页时立即清除，不写入历史。日图的 7 天模式截取原有 30 天日桶的末 7 天，选中位置仍映射回完整序列。换日后超出可见范围的选中日和基准日会清除。
- **订阅**：通过 `/api/biz/subscription/list` 获取有效套餐与到期时间；明确无有效订阅时清除旧套餐数据，普通失败保留旧值并提示。
- **重置卡**：通过 ZCode `/api/v1/coding-plan/reset/status` 查询 5 小时卡和周卡。手动使用走 `/reset/use`，必须由用户点击并二次确认；只有 code 为 0 且 data.used 为 JSON 布尔值 true 才确认成功。卡片列表绑定 ZCode 登录态，确认前后检查账号。发送前加锁并原子保存未决请求，失败即停止。非 HTTP 200、缺失状态或成功数据不完整时保留原请求。同一卡型未决记录满七天、创建时间在未来、原请求标识无效或跨类型重复、缺少归属或账号不符时阻止发送。直接登录和关联账号分别按同源标识做域隔离散列，身份未知时仅允许原进程同会话重试。历史归因单独校验。
- **临期提醒**  两种卡按到期时间合排。只对有效且读取成功的数据提醒。72 小时内到期的卡达到两张时自动展开，手动收起仍显示最早到期的一张。刷新保留本次选择，重开面板重新判断。≤24 小时显示红色倒计时和菜单栏票券，≤1 小时显示整分钟，少于 60 秒明确提示。过期时剔除。确认用卡后暂停这一卡种的提醒和再次使用，等待同会话、用卡后发起的库存读取成功。3 秒后补查额度，通道占用时合并为一次后续查询。旧响应不能恢复提醒。无系统通知或额外网络轮询。
- **Peak**：按 Asia/Shanghai 计算工作日高峰、周末和活动时段。活动日期修改后必须运行 `--peak-test`。
- **GitHub 仓库**　经典和流光共用设置菜单底部的仓库入口，位于退出分隔线上方。点击后用默认浏览器打开 `UpdateCheck.repositoryURL`。
- **开机自启**：偏好记录 = `~/Library/LaunchAgents/com.local.glm-usage.plist` 的存在与否，入口为面板页头 ⚙ 设置菜单（item 状态反映 plist 实况，点击即翻转）。**默认开启**（2026-11-22）：仅当用户从未显式选择（UserDefaults `login.explicitChoiceRecorded` 缺失）且无 plist 时，启动静默写入偏好——不 bootstrap（当前实例已在运行，bootstrap 会拉起第二实例叠位），下次登录由 launchd 接管、更新时由 update.sh 接管；任何显式 toggle 落盘都会记录选择标记，此后启动不再自动写，显式关闭过的用户永不被静默重新开启。切换时 App 只读探测（`launchctl print` + plist 存在性，决策矩阵见 `Sources/GLMLaunchAgent.swift`）；需要立即生效的两种结果弹三键确认（立即重启并生效 / 仅保存偏好 / ESC 取消），受控重启固定为「写/删 plist → 派生 detach helper → App 正常 exit(0) → helper 等进程消失并以 `pgrep -x` 按真实可执行进程名防双实例守卫后 bootstrap（ON）或 bootout+`open -n`（OFF）」，App 内绝不直接 bootstrap/bootout 自己；helper 失败写固定回执文件，下次启动提示一次后清除。已加载任务指向其他副本（身份不匹配）时只落盘偏好并报错，绝不碰别人的 job。
- **自启保存失败**：偏好写入或移除失败时显示提示，不记为已保存，不派生重启助手。
- **更新脚本接管规则**：`scripts/update.sh` 的 bootout 判定保持「已加载且身份匹配」；替换后的启动判定为 plist 偏好存在或原 job 已加载 → bootstrap（回滚同规则），两者皆无 → `open -n`。曾加载但偏好缺失的遗留状态按 App 同款定义恢复 plist 保守保留托管语义；plist 指向其他副本一律中止。若新版已成功注册但未稳定驻留，回滚会重新核对任务路径，只卸载本次注册且仍指向目标副本的任务，再恢复并启动旧包。
- **刷新**：额度每 10 秒，慢项每 5 分钟；系统休眠唤醒后延迟 2.5 秒自动补刷一次全量数据（走既有 `RefreshGate` 去重）；失败保留旧值与原成功时间，并显示错误或过期状态。手动刷新立即禁点，超过 200 ms 才显示忙碌；额度与慢项（含本机统计）双通道完成后才结算，20 秒兜底只解除状态，不伪报成功。回执仅比较同连接、未过期且无错误或警告、带有效重置时间的官方 5H／7D 剩余比例。任一窗口的重置时间、积分上限、已知官方等级或已知周期 ID 变化时仅提示「额度窗口已更新」。一端缺等级或历史身份时只提示「刷新完成」。失败重试后，双窗有效且已无失败才显示「刷新已恢复」，不从失败缓存计算差值。同轮单窗变化显示旧值→新值，无变化与多窗变化分别提示「额度无变化」「额度已更新」，回执最长保留 2 秒，发生变化的百分比同步高亮。窗口身份、未取整余额或有效性发生变化时立即清除回执和高亮。多项失败时，底栏用「N 项未更新」替代原时间，悬停或点击可看脱敏详情，Esc 返回。卡片继续标明旧值及原成功时间。已到重置时间时主百分比显示「—」，上次读数单列。
- **变更后的补刷**　套餐切换后即使本机合计仍不可用，也要重新读取新套餐的统计。用卡结果或连接变化会废弃旧的手动刷新回执，并通过现有通道合并一次补刷。重复点击刷新仍会被拦截。
- **面板样式**　`panel.design.v1` 缺失或未知时使用 `flow`，显式选择 `classic` 会保留。经典布局沿用 `panelCardLayout.v1`，流光布局保存在 `panelCardLayout.flow.v1`。流光明细首次继承经典的自定义排序、显隐和折叠，默认每日图在重置卡之前，周期回顾收起。概览固定显示额度和展开的每日图，峰谷与重置卡按显隐设置显示。只展开明细不会写回布局。关闭后正常重开流光面板显示概览，切回经典时恢复原阅读位置。
- **阅读与悬停隐私**：经典版主动点击关闭时只保存首个可见卡片 ID、卡内距离与滚动 Y；重开优先恢复同卡同距离，卡片消失时回退旧 Y 并钳制。悬停临时打开始终回顶部，不覆盖主动阅读位置；默认仅显示「当前账号」，点击固定后异步恢复真实账号。「悬停时隐藏账号信息」默认开启，独立保存。关闭「悬停自动展开」时，设置菜单将这个子项置灰并保留勾选状态，重新开启后可继续切换。预览不读写生产悬停偏好。

凭据保存在本机，但查询智谱／ZCode 时会作为必要认证信息发送给对应服务；不会上传到开发者自有服务器。更新检查会连接 GitHub。应用只读取 ZCode 凭据，不修改凭据文件。

面板连接和环境变量 `GLM_API_KEY` 均使用[个人或团队编程套餐对应的 API Key](https://docs.bigmodel.cn/cn/coding-plan/extension/coding-tool-helper)。`GLM_API_KEY` 由 GlmUsage 启动进程的环境提供。面板连接使用本机钥匙串，钥匙串要求重新授权时可在面板重新连接。

### 内置钥匙串组件

生产主程序通过 `Sources/GLMKeychainClient.swift` 调用服务。协议和固定可用操作见 `Sources/GLMKeychainProtocol.swift`，系统操作见 `Sources/GLMKeychainBackend.swift`。组件的独立入口和固定版本在 `KeychainService/`，不参与应用的 Swift 文件收集。测试构建有独立标识、临时钥匙串和专用条目，正式包不包含测试路径。真实签名构建可以单独验证，不需要接触真实密钥。

```bash
scripts/check-keychain-release.sh GlmUsage.app KeychainService/Release.cdhash
./GlmUsage.app/Contents/MacOS/GlmUsage --keychain-service-test
tests/keychain-upgrade/run.sh --fresh
# 此项需要用户在 A 版手动确认临时测试条目
tests/keychain-upgrade/run.sh --migration
```

连续升级验证范围、结果和复测步骤见[授权演练记录](verification/2026-12-19-keychain-service.md)。

## 流光面板验证

普通离线预览默认流光。历史测试命令默认使用经典版验证原几何和交互。下列各项也须逐个运行，退出后间隔至少 5 秒。截图使用工作区下已经建好的 `.tmp/` 目录。

```bash
app=./GlmUsage.app/Contents/MacOS/GlmUsage
"$app" --preview-flow-test --preview-email --preview-quota-pace --preview-quota-history --preview-quota-history-state=normal
"$app" --preview-flow-continuity-test --preview-email --preview-quota-history --preview-quota-history-state=normal
"$app" --preview-flow-motion-test --preview-email --preview-quota-history --preview-quota-history-state=normal --preview-flow-value=66
"$app" --preview-flow-open-test --preview-email
"$app" --preview-flow-open-test --preview-classic --preview-quota-history --preview-quota-history-state=normal
"$app" --preview-flow-open-test --preview-dark --preview-narrow --preview-background=liquidGlass
"$app" --preview-flow-open-test --preview-classic --preview-dark --preview-narrow --preview-background=liquidGlass
"$app" --preview-flow-test --preview-dark --preview-narrow --preview-email --preview-email-long --preview-background=liquidGlass
"$app" --preview-flow-value=66 --preview-email --preview-email-zcode --preview-screenshot .tmp/flow.png
"$app" --preview-flow-value=45 --preview-flow-gap --preview-screenshot .tmp/flow-gap.png  # 截图时模拟悬停 5 小时额度条
"$app" --preview-flow-details --preview-flow-value=66 --preview-email --preview-email-zcode --preview-quota-history --preview-quota-history-state=normal --preview-screenshot .tmp/details.png
"$app" --preview-classic --preview-email --preview-quota-pace --preview-screenshot .tmp/classic.png
```

`--preview-flow-continuity-test` 在独立 AppKit 假数据窗口直接驱动控件，覆盖更新确认期间的账号、时效和日期切换，同一截止时间的非枚举等级变化、真实历史协调器的 65 秒和 214 秒延迟回补、回执失效及恢复、混合输入、多处固定与滚出可见页、模型占比、排序命中、连接变化时保留设置撤销及旧编辑器回调隔离。系统键盘路由由取得 key window 的 `--preview-flow-test` 单独验证。

`--preview-flow-motion-test` 用独立假数据窗口依次验证流光与经典。检查按钮像素边界、中文辅助标签和展开状态、连续操作命中与反转角度、日图同列移动和跨列选择、额度填充与高光各自的结束时机、换连接、刷新受理与忙碌、排序、减少动态效果与清理。可追加 `--preview-dark --preview-narrow --preview-background=liquidGlass` 做暗色窄屏验证。

回归通过退出卡片设置和切换样式触发过渡，从 Core Animation 呈现层读取卡片错峰、按压回弹、周期指示线和卡片下沿的中间位置，检查反向操作能否接上当前帧。峰谷卡和每日图同时折叠时，检查第二条光线独立反转，切换账号、来源或材质后两条旧光线均清除。流光在概览与明细间只传递同源图表和标志的起始时刻，实测每日图进度及玻璃珠点的像素变化。加 `--preview-motion-frames` 会在 `$TMPDIR` 中保存带进程号的 AppKit 位图，依次查看 `gather`、`ripple`、`trail`、`glint` 和 `settled`。位图只覆盖原生画布，按钮、卡片光影等合成层请对照测试日志。关闭清理由测试窗口调用实际的 `popoverWillClose` 回调验证，真实弹层和键盘另跑 `--preview-flow-test`。

`--preview-flow-open-test` 用真实状态项依次走点击、悬停控制器的打开回调和点击重开，每次均关闭实际 Popover。在首帧和 120 ms 后检查两条额度与百分比、每日图、可用的周回顾图和流光标志均已到位，整棵面板没有自定义动画或临时装饰层，异步外观通知也未替换额度卡。加 `--preview-dark` 验证深色预览，省略时仅在测试弹层上指定与挂窗前相反的外观。两种情况均可加 `--preview-classic` 验证经典。悬停驻留、移出收起和点击固定的时序另跑 `--preview-hover-test`。

`--preview-flow-value=0…100` 仅改变预览夹具。可追加 `--preview-flow-week-low`、`--preview-flow-peak`、`--preview-flow-expanded`（搭配明细）或既有故障、过期和缺口参数。交互回归必须取得实际键盘焦点。流光测试额外核对两行菜单栏位图、固定与解锁、连续刷新中断、换连接、重置边界、减少动态效果、单项失败重试入口、高光中止、快速开合、调序还原、日图切换和周回顾百分点比较。检查日图原位展开、基准日期保留、刷新按分区替换、重置卡预览禁用、布局隔离、滚动、材质及系统回退。回归还检查明细折叠和隐藏后概览仍可用 Tab 进入每日图、空态和恢复时高度一致，以及明细全部隐藏后能返回概览。

额度紧贴页眉时显示流光标志和深色背景，紧随其后的峰谷行沿用同一背景。排序或前置提示使额度离开页眉时，两个额度窗口改用正文配色，保留积分、重置时间、匀速提示和交互。流光面板按内容定高，经典面板沿用最小高度。卡片折叠箭头向右，展开箭头向下。

`NSClipView` 在滚动文档背后放置与流光页眉下缘同色的底衬。仅当实际首项为深色额度卡时显示。底衬跟随文档上沿，下端向首卡内重叠 1pt，保留原生滚动弹性，不改变文档高度，也不接收点击。`--preview-flow-test` 临时调整裁剪区上边距，在概览和明细的实际弹层中检查静止、下拉 1 个物理像素（2× 屏为 0.5pt）、12pt 和回弹途中及归位时的接缝。测试逐行比较左、中、右三处像素，检查额度条和下拉区域的鼠标命中，并验证经典、调序、隐藏、空态、设置、失败详情、更新提示和连接修复切换时底衬的显隐。

`--self-test` 覆盖 512 种显隐组合、3 种排序下概览和明细的卡片顺序与分隔线。`--preview-flow-test` 检查额度和峰谷一起下移、隐藏前卡后恢复顶部样式、移入正文后悬停查看额度，以及仅留一张卡片时的实际高度。

## 调试与自检

`--preview` 或任意 `--preview-*` 参数均进入离线预览，不能与联网的 `--once` 混用。以下原生 GUI 回归需逐个执行，每次退出后间隔至少 5 秒。键盘回归必须取得窗口焦点。额度、每日图、历史和外观测试的结果文件使用 `$TMPDIR/<PID>-glm_*_test_result.txt`。可为每次测试指定独立的绝对路径，未指定时使用系统临时目录。

若报告 `menu bar anchor unavailable`，表示等待约 3 秒后仍未取得可用的菜单栏窗口，弹层交互尚未验证。先确认已解锁且菜单栏可见。若窗口高度一直为 0，可用 `ditto` 将同一个签名包复制到工作区 `.tmp/` 下的新目录，用 `diff -qr` 对照原包并对副本运行 `codesign --verify --deep --strict`，再依次复测。记录实际运行路径，未取得键盘焦点的用例不能算通过。

执行下列命令前先在仓库内创建临时目录。

```bash
mkdir -p .tmp/glm-checks
export TMPDIR="$PWD/.tmp/glm-checks/"

# 离线自检使用假数据，全程离线
./GlmUsage.app/Contents/MacOS/GlmUsage --self-test

# 峰谷时段与活动日期边界回归
./GlmUsage.app/Contents/MacOS/GlmUsage --peak-test

# 脚本回归：PATH mock，不操作真实 app、LaunchAgent 或 GitHub
python3 -m unittest discover -s tests -p '*_test.py'

# Shell 语法检查
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n

# 连接入口：标题/底部隐藏/异常路由/原生弹窗编辑快捷键与取消结果（控件激活，非硬件鼠标；所有数据为假）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-connection-test
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-connection-test --preview-narrow

# 独立离线演示窗口。⚙ → 预览场景可切换日常、临期、无卡、等待重置和部分失败。
# 模拟刷新使用本地数据。关闭窗口结束演示，间隔至少 5 秒再运行下一条。
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-demo
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-demo --preview-demo-test

# 离线导出菜单栏临期标记
mkdir -p .tmp
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-menubar .tmp/expiry.png --preview-reset-expiring

# 菜单栏外观观察回归：程序化翻转 App/按钮外观（不动系统设置），深浅两个方向都要触发重画
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-appearance-test

# 原生 Popover 假数据交互回归（与其他GUI进程错开至少5秒）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-popover-test

# 每日用量交互回归（悬停/点击/空格基准日/绝对 Token 差/Esc 优先级/Tab/VoiceOver/零日缺失；
# 与上一条错开 ≥5s 逐个跑）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-daily-test --preview-daily-gaps

# 额度圆点、参考线碰撞、差距下划线、悬停/真实 Tab 聚焦详情、VoiceOver 与低余量常驻警告
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-quota-test --preview-quota-pace

# 周额度回顾：隔离假数据预览与事件回归（两次 GUI 运行至少间隔 5 秒）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview --preview-quota-history
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-popover --preview-quota-history --preview-quota-history-test

# 可附加 --preview-dark / --preview-narrow；状态用 --preview-quota-history-state=empty|short|long|unsaved|volatile|protected
# 每日图空态/缺口/基期0/数据不足变体（与 --preview-daily-test 错开 ≥5s 逐个跑；
# 假数据离线预览，可加 --preview-screenshot <path> 渲染后自动退出）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-daily-unavailable --preview-screenshot .tmp/glm-checks/glm_daily_unavailable.png
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-daily-basezero --preview-screenshot .tmp/glm-checks/glm_daily_basezero.png
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-daily-insufficient --preview-screenshot .tmp/glm-checks/glm_daily_insufficient.png

# 卡片显隐/可取消排序/恢复默认撤销/统一菜单/空态/滚动与动态键盘链（其他 GUI 测试错开 ≥5s）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-card-settings-test

# 面板增量渲染回归：无变化刷新不重建、数值变化仅替换目标卡、关闭期标脏打开即最新、
# 阅读锚点重开/卡片移动/隐藏回退、焦点恢复、结构变化立即重排（其他 GUI 测试错开 ≥5s）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-perf-test

# 三种有效材质 × 明暗真实 AppKit 位图、系统回退、逐卡 L2、高度/滚动/焦点稳定
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-material-test

# 手动刷新：立即禁点、200ms 延迟 spinner、双通道结算、与额度卡同精度的回执（区分 <1% 与 0%）、失败汇总与脱敏、旧 token、超时
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-refresh-test

# 用量进度示例（5 小时节余 22 个百分点，7 天超前消耗 18 个百分点）
# 可加 --preview-dark 或 --preview-narrow，--preview-quota-only 只截取用量卡。
# --preview-quota-alignment 可验证 100% 和时间未知。
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-quota-pace --preview-screenshot .tmp/glm-quota-pace.png

# 悬停显示状态面板：驻留打开/桥区保持/延迟收起/点击 pin/顶部复位/账号脱敏与恢复/独立菜单开关。
# 合成事件驱动（测试内断开真实 tracking，不受真实光标扰动）；与其他 GUI 测试错开 ≥5s
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-hover-test

# 两种样式的更新按钮、失败弹窗内容和重试入口、确认页滚动、取消、预览安装与背景切换
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-update-test

# 更新流程预览（进度行原位展示；不执行真实更新）
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-updating
./GlmUsage.app/Contents/MacOS/GlmUsage --preview-updating-install

# 峰谷卡高峰状态视觉回归：配合 --preview-screenshot 截图，强制按高峰时刻渲染
./GlmUsage.app/Contents/MacOS/GlmUsage --preview --preview-peak --preview-screenshot .tmp/glm-checks/glm_peak.png

# 真实自检：读取本机凭据并联网，不属于离线测试
./GlmUsage.app/Contents/MacOS/GlmUsage --once
```

联网验收前需确认没有并发实例，真实凭据不得出现在命令记录、文档或提交里。`--once` 无法获得两项额度中的任何一项、超时或中途切换身份时返回非零。窗口部分失败会单列原因。卡片库存未知显示 `--`，确认无可用卡才显示 `x0`。

诊断文件 `~/Library/Application Support/GlmUsage/status.json` 由串行队列以 0600 权限原子替换。比较时忽略逐轮尝试时间和正常额度成功时间。余额、失败、警告、过期状态或慢项成功时间变化会立即写入。其余情况下，距上次成功写入满 60 秒后的首个快照更新心跳。文件保留真实时间，退出等待上限为 2 秒。

[每日图点击比较示例](images/glm-usage-daily-focus.png)使用离线演示数据。鼠标点击、拖动和退出比较时隐藏焦点框。按 Tab 进入图表或改用方向键、空格时显示键盘焦点，刷新重建后保留原来的显示状态。

每日图悬停、拖动、方向键选日时，日期、Token 和辅助功能目标值同步更新。固定基准日后，差额和「退出比较」在原环比区域展示，避免卡片跳动。日环比与 7 日环比使用正文色等宽数字，在窄版长值下可增高为双行，保留完整文字。点击或空格可固定、替换或取消基准日，方向键与悬停展示带符号的绝对 Token 差；今日和缺失日不可比较，真实零日可以比较，第一次 Esc 优先取消比较。

## 文件说明

| 文件 | 说明 |
|---|---|
| `GlmUsage.swift` | 唯一应用入口、命令行模式分派 |
| `Sources/GLMAppDelegate.swift`、`GLMRefresh*.swift` | 生命周期、状态与刷新调度 |
| `Sources/GLMCredentials.swift`、`GLMKeychainLegacy.swift`、`GLMFetcher.swift` | 凭据、登录钥匙串兼容层与网络请求 |
| `Sources/GLMReset*.swift`、`GLMPendingResetStore.swift` | 用卡确认、账号校验和防重记录 |
| `Sources/GLMPrivateFile.swift`、`GLMStatusWriter.swift` | 私有文件安全读写、诊断去重和心跳 |
| `Sources/GLMSavedPlanCache.swift` | 套餐和 ZCode 系统密钥的进程内缓存与重试 |
| `Sources/GLMTransportRegression.swift` | 请求跳转、受控错误和毫秒时间边界的离线回归 |
| `Sources/GLMPanel*.swift`、`GLMDailyChart.swift` | 面板快照、组装、组件和每日图 |
| `Sources/GLMQuotaGeometry.swift`、`GLMQuotaPresentation.swift` | 额度分段圆点与碰撞几何、可用时长、消耗进度比较和重置阶段文案 |
| `Sources/GLMPanelDesign.swift`、`Sources/GLMFlow*.swift` | 样式偏好、概览与明细、原生玻璃标志、额度区、每日读数、摘要及交互回归 |
| `Sources/GLMDailyComparison.swift` | 每日基准日选择、有效性校验、取消与绝对 Token 差纯逻辑 |
| `Sources/GLMPanelPresentation.swift` | 首个可见卡片阅读锚点、移动恢复与隐藏回退几何 |
| `Sources/GLMRefreshFeedback.swift` | 手动刷新双通道状态机、额度回执与失败汇总脱敏 |
| `Sources/GLMOfflineRegression.swift`、`GLMPreview*.swift` | 离线自检、假数据与原生交互回归 |
| `Sources/GLMUsageModels.swift`、`GLMStartPlan*.swift` | 统计模型、SQLite 只读查询、共享预加载和失败测试 |
| `Sources/GLMPeak.swift`、`GLMUpdates.swift`、`GLMOnceMode.swift` | 峰谷、更新与单次联网模式 |
| `PanelCustomization.swift` | 面板布局与折叠状态（`GLMPanelLayout`）、可取消排序和恢复默认撤销（`GLMCardSettingsView`） |
| `Sources/GLMPanelMaterial.swift` | 纯色／经典毛玻璃／液态玻璃的材质解析、卡片底层与文字对比 |
| `Sources/GLMQuotaCycle*.swift` | 周额度历史的模型、上下文、存储、协调器与原生视图 |
| `Sources/GLMPreviewMode.swift`、`GLMPreviewShowcase.swift` | 识别离线预览、弹出面板测试参数，切换原生演示场景 |
| `Sources/GLMResetCardPresentation.swift`、`GLMResetCardRegression.swift` | 卡片日期排序、临期分级、菜单栏提醒、用卡后等待新数据与边界回归 |
| `Sources/GLMLaunchAgent.swift` | 开机自启开关的决策矩阵、只读探测、偏好保存、受控重启 helper 与失败回执 |
| `Sources/GLMLinkedBigModel.swift` | ZCode 4.0 `oauth:linked_bigmodel` JSON 负载的纯函数解析 |
| `Sources/GLMPanelVisuals.swift`、`Sources/GLMAnimatedTokenValue.swift`、`Sources/GLMDeltaChip.swift` | 绘图几何、每日 Token 数值过渡和正文色比较值布局 |
| `tests/ui_refinements_test.py` | 独立 Swift 视觉几何、阅读锚点、刷新状态/回执、数值过渡与布局离线夹具 |
| `tests/quota_cycle_history_test.py` | 假数据与临时目录中的周额度历史测试 |
| `build.sh` | 多文件编译、打包和签名验证 |
| `Info.plist` | Bundle 身份、最低系统版本和菜单栏常驻配置 |
| `scripts/icon_gen.swift` | 图标生成脚本 |
| `scripts/update.sh` | Release 下载、校验、暂存、换包和失败回滚 |
| `scripts/release.sh` | 标签、构建、自检、Peak 测试、资产校验和 Release 发布 |
| `tests/script_test.py` | 更新、发布和签名故障的离线回归测试 |

## 发布前必须执行

```bash
git status --short
./build.sh
./GlmUsage.app/Contents/MacOS/GlmUsage --self-test
./GlmUsage.app/Contents/MacOS/GlmUsage --peak-test
python3 -m unittest discover -s tests -p '*_test.py'
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n
```

确认工作区干净且 HEAD 已推送后，再运行 `scripts/release.sh v1.2.3`。

`release.sh` 会执行构建、二进制自检、Peak 测试、签名和资产校验，但**不会自动运行 Python 脚本回归，也不代表真实面板更新、回滚或最低系统版本验收已完成**。完整要求见 `docs/project/10-release.md`。

## 验证证据边界

- 离线自检、Peak 测试和 PATH mock 不能替代真实凭据、智谱／ZCode 接口、LaunchAgent 或安装目录权限验证。
- `--once` 会读取真实登录态并联网，只能在明确安排网络验收时执行。
- macOS 13 部署目标不等同于已在 macOS 13、14、15 或干净用户环境完成实机验收。
- 真实更新验收必须记录旧版版本、目标版本、安装路径、是否从面板点击，以及重启和回滚结果。

面板背景从页头「⚙ → 背景样式」进入，默认纯色；液态玻璃需 macOS 26+，旧系统回退经典毛玻璃，系统开启降低透明度时显示纯色。九张内容卡（含额度周期回顾、模型速度与缓存命中）的独立显隐、顺序与折叠状态从「⚙ → 卡片显示与排序…」及卡片标题控制，布局保存在本机，可恢复默认并在本次设置页撤销。`--preview --preview-background=solid|classicMaterial|liquidGlass` 可使用假数据预览；`--preview --preview-update-notes` 预览更新确认，不执行真实更新。版本说明来自所选可安装 Release，确认前不下载。刷新和连接切换期间保留已打开的同版说明、滚动位置和选区，面板其他部分继续更新。

自动发现新版本时，面板显示更新按钮，版本号旁显示圆点。使用 `--preview-update-available` 可离线预览。点按钮或版本号进入说明，Esc 取消。确认后在原位显示进度。用户发起的更新失败时由应用弹窗一次，提供原因和可用的日志路径。进入换包后旧进程已经退出时，脚本负责提示，避免重复弹窗。后台自动检查失败保持静默，保留上次有效结论。

手动套餐连接时，如 ZCode 登录资料可在后台读取且含有效邮箱，标题显示该邮箱，悬停及辅助功能提示其来源。此邮箱可能与套餐 API Key 属于不同账号。读取失败时隐藏，不保留该来源的旧邮箱；不新增网络请求。
