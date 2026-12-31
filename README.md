<div align="center">
  <h1 align="center">GlmUsage</h1>
  <p align="center"><strong>Mac 菜单栏里的 GLM Coding Plan 余量助手</strong> — 看清 5H / 7D 余量、快慢趋势、峰谷与重置卡</p>
  <p align="center">
    <a href="https://github.com/JUNX7764/Glmusage/releases/latest"><img src="https://img.shields.io/github/v/release/JUNX7764/Glmusage?style=flat-square&label=Release&color=8C5A2B" alt="Release"></a>
    <a href="https://github.com/JUNX7764/Glmusage/releases/latest"><img src="https://img.shields.io/badge/macOS-13%2B-555555?style=flat-square" alt="macOS 13+"></a>
    <img src="https://img.shields.io/badge/芯片-Apple%20Silicon-777777?style=flat-square" alt="Apple Silicon">
  </p>
  <p align="center">
    <strong><a href="https://github.com/JUNX7764/Glmusage/releases/latest/download/GlmUsage.dmg">下载 GlmUsage.dmg</a></strong> ·
    <a href="https://github.com/JUNX7764/Glmusage/releases/latest">版本说明</a> ·
    <a href="https://github.com/JUNX7764/Codexusage">CodexUsage</a> ·
    <a href="https://github.com/JUNX7764/kimi-usage-menubar">KimiUsage</a>
  </p>
</div>

## 交给 Agent 安装

复制下面整段，直接发给你的 Agent（Claude Code / Codex / Kimi Code 等）即可自动安装：

```text
请帮我在本机 Mac 安装 GlmUsage 最新正式版（只装官方 Release，不要从源码编译）：用 curl 从 https://github.com/JUNX7764/Glmusage/releases/latest/download/GlmUsage.dmg 下载到临时目录并挂载 DMG，把 GlmUsage.app 连同内置的 GlmUsageKeychain.xpc 一起完整拷入「应用程序」（若本机已装在 ~/Applications/GlmUsage.app 则原位替换已有副本，保持原名 GlmUsage.app 不改名，确保同一位置只有一份；移动整个 .app，不要拆出内部组件）。拷入前如有旧版在跑，只结束该 App 对应路径的进程；完成后卸载 DMG，用 codesign --verify --deep --strict 校验签名并核对 Bundle ID 为 com.local.glm-usage，再用 open 启动。
此安装包为本机稳定自签（local-codesign）身份、非 Developer ID 公证，钥匙串读取通过内置 XPC 完成：不要执行关闭 SIP 或全局关闭 Gatekeeper 的命令，也不要改钥匙串 ACL。若出现 macOS 安全提示、连接授权或钥匙串授权弹窗，请停下交给我本人核对条目后点击确认（可选「始终允许」让同一组件后续免重复询问），不要替我输密码。启动后确认它是菜单栏常驻工具（Dock 无图标）、进程在运行、菜单栏图标已出现，并告诉我如何连接套餐或填写 API Key、在哪里检查更新。全程不要打印或上传任何 API Key、token 或密钥内容。
```

> 安装包说明：默认开启匿名装机统计（不含账号与用量），关闭方法见文末「[隐私与统计](#隐私与统计)」。

<p align="center">
  <img src="docs/images/flow-overview.png" width="360" alt="流光概览：5 小时与 7 天余量、今日用量与趋势">
  <br>
  <sub>默认打开「流光 · 探索版」，<strong>⚙ → 面板样式 → 经典</strong> 可切回经典卡片布局（演示数据）</sub>
</p>

## 手动安装与连接套餐

1. **安装**：打开 DMG，把 **GlmUsage** 拖入「应用程序」并启动（从 DMG 临时位置运行会触发 App Translocation，无法原地更新）。图标只在菜单栏出现。
2. **二选一连接账号**：
   - **自动读取（推荐）**：已在 **ZCode** 连接编程套餐时，打开应用会自动读取，看到 `5H`、`7D` 两行即已连接，无需填 Key。
   - **套餐 API Key**：点面板左上角「GLMUsage」（经典版「GLM 用量」）→ 连接设置，粘贴 Key 点「验证并连接」。Key 获取入口：[个人版套餐概览](https://bigmodel.cn/apikey/coding-plan-per) / [团队版我的套餐](https://bigmodel.cn/apikey/coding-plan-team)。**仅凭 Key 不能使用重置卡。**
3. **手动优先与切回**：手动 Key、`GLM_API_KEY` 环境变量优先级高于自动读取；切回自动读取在「连接设置」选「断开连接，改用自动读取」（若设了 `GLM_API_KEY` 需先移除该变量并重启）。

> 后台读取默认静默、不主动弹钥匙串框；若出现「修复连接」或系统授权提示，点击后按提示由你本人确认即可。遇到「重新授权」提示时，核对条目后选「始终允许」可让同一签名组件后续继续免确认读取。

## 菜单栏怎么看：颜色看快慢，灰字看新旧

正常读数的百分比按「比匀速参考慢还是快」分六档变色（`d = 实际剩余% − 匀速应有剩余%`，整数百分点）：

<p align="center">
  <img src="docs/images/menubar-color-scale.png" width="980" alt="菜单栏六档速度配色">
</p>

| 菜单栏元素 | 代表什么 |
| --- | --- |
| `5H` / `7D` | 5 小时与 7 天剩余积分比例，两行数字左对齐，无底部细条。 |
| 颜色规则 | 上表六档按采样时刻（`lastOK`）匀速参考计算，两次刷新之间不漂移；剩余真耗尽（≤0）强制红；算不出参考回退按剩余比例取色。 |
| 灰色数字（muted） | 数据过期、刷新失败或接口预警时，**仍沿用灰字**，与原有标记一起说明数据未更新，不按速度上色。 |
| `badge` 与票券列 | 行首左侧：`🔥` 高峰时段标记、`⚠️` 过期提示；有已核实临期重置卡时最左侧另出现橙色票券图标。 |
| 面板竖线 | 进度条竖线是匀速参考：彩条超过竖线说明用得比匀速慢，没到竖线说明偏快。悬停或按 `Tab` 可看差值与折合时长。 |
| 峰谷折扣 | 周一至周五北京时间 14:00–18:00 高峰，其余时间（含周末）按基础积分 5 折抵扣；面板显示智谱已折算后的余额，**无需再打折**（[智谱说明](https://docs.bigmodel.cn/cn/coding-plan/overview)）。 |

- **刷新时机**：额度约每 10 秒刷新，套餐、用量与重置卡约每 5 分钟刷新；右下角刷新按钮或 `⌘R` 立即刷新全部。底栏时间对应 7 天额度最后成功时间。

## 核心功能速查

| 想做什么 | 怎么做 |
| --- | --- |
| 看用量与模型 | 点左下「查看明细」→「用量情况」切换今日 / 近 7 天 / 近 30 天看模型 Token 与占比；下方还有周额度回顾、MCP、模型速度与缓存命中。 |
| 比较两天或两轮 | 趋势图点一天固定基准再移到另一天看 Token 差；「额度周期回顾」里点一根柱再悬停其他柱比较已用比例差（百分点）。 |
| 看套餐与 Start Plan | 点套餐名看有效期，点峰谷行看时段；本机同源可核实的 ZCode 赠送请求可在 ⚙ 选择「合计本机 ZCode 用量」。 |
| 调整布局与背景 | **⚙ → 卡片显示与排序…** 调整明细卡片；**⚙ → 背景样式** 切纯色 / 经典毛玻璃 / 液态玻璃（macOS 26+）。 |
| 临时查看与隐私 | 悬停约 0.2 秒展开、点击固定。悬停默认隐藏邮箱为「当前账号」，点击固定后显示真实邮箱。 |
| 检查更新 | 点版本号（流光顶部、经典底栏）或「新版本可用」按钮看说明，选「下载并安装」后才更新；关面板不中断，完成后自动重启。 |

<details>
<summary>更多面板细节：对照截图与用量口径</summary>

<p align="center">
  <img src="docs/images/flow-details.png" width="330" alt="流光明细">
  <img src="docs/images/glm-usage-preview.png" width="330" alt="经典面板">
</p>

- **概览固定内容**：流光概览固定保留 5H/7D 余量、今日用量与趋势图，即使明细里隐藏了对应卡片；明细卡片可自由显隐与排序。
- **周期回顾**：从首次读到有效周额度开始记录，不补历史；历史按套餐连接隔离，更换 API Key 不自动合并。旧周每页 6 轮可翻页。
- **每日比较**：近 7 天含今天与前 6 天；日环比比较今天截至目前与昨天全天；零用量已结束日可比较，缺失日显示「数据不足」。

</details>

## 使用重置卡

可用卡在到期前 **72 小时**变橙（多张自动展开），最后 **24 小时**变红并倒计时，菜单栏左侧出现橙色票券。

> [!WARNING]
> **先核对「实际使用 ZCode 账号」，用卡不可撤销。** 重置卡属于当前登录 ZCode 的账号，可能与手动 Key 套餐账号不同。查看不扣卡，确认「使用」才扣卡。若提示「使用结果待确认」，**不要重复发送**：先到 ZCode「[设置 → 使用统计](https://zcode.z.ai/cn/docs/usage-stats)」核对余量（7 天内同账号同卡种重试会复用原请求）。

1. 展开「重置卡」→「使用重置卡」，有多种卡先选卡种，核对账号与到期时间后确认。
2. 成功后立即查卡数并在 3 秒后再查额度；「卡数待更新」时该卡种暂停重发。

## 常见问题

- **提示「无法验证开发者」或「无法从临时位置更新」？** 安装包为自签、非 Developer ID 公证。先核对来自[官方发布页](https://github.com/JUNX7764/Glmusage/releases/latest)，再按 [Apple 官方说明](https://support.apple.com/zh-cn/102445) 在「隐私与安全性」点「仍要打开」。若提示无法从临时位置更新，退出后把 App 拖进「应用程序」再打开。
- **找不到「查看明细」？** 到 **⚙ → 卡片显示与排序…** 勾选「每日用量」「用量情况」等任意明细卡即可恢复入口。
- **看得到积分、看不到重置卡？** 确认 ZCode 当前账号已连接编程套餐后按 `⌘R` 刷新；卡数读取失败或数据过期时对应卡种会暂停临期提醒。
- **提示「历史文件受保护」？** 可能同时开了多个 GlmUsage 副本，请保留原文件并关闭多余实例再重新打开。

## 隐私与统计

- **本地处理与钥匙串**：用量在本机处理，不上传开发者服务器。只读 ZCode 凭据与本机记录；手动验证的套餐 API Key 保存在 **macOS 钥匙串**，通过内置签名 XPC 读取。查询连接智谱/ZCode，更新连接 GitHub。
- **匿名装机统计**：默认开启。按 UTC 每天最多尝试一次启动上报，确认「下载并安装」时另报一次确认。字段仅有随机安装 ID、应用标识、事件与版本号（[统计代码](Sources/AnonymousStats.swift)）。
- **关闭匿名统计**：退出应用后执行以下命令并重新启动（恢复改为 `true`）：

```sh
defaults write com.local.glm-usage anonStatsEnabled -bool false
```

---

[更新记录](CHANGELOG.md) · [开发者说明](docs/DEVELOPMENT.md) · [MIT License](LICENSE) · 同系列工具：[CodexUsage](https://github.com/JUNX7764/Codexusage) · [KimiUsage](https://github.com/JUNX7764/kimi-usage-menubar)
