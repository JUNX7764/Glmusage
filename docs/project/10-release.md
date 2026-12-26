# GlmUsage 发布与回滚说明

> 发布清单最后核对于 2026-12-26。
> 本文区分脚本自动检查与仍需人工完成的验收。

## 1. 发布资产

每个正式版本必须包含：

- `GlmUsage.dmg`：人工下载与安装；
- `GlmUsage.zip`：应用内自动更新；
- `GlmUsage.zip.sha256`：ZIP 完整性校验。

仓库、Bundle、LaunchAgent、更新器与发布目标必须保持既有身份，不得与其他 Usage 应用混用。

## 2. 发布前本地门禁

```bash
git status --short
./build.sh
./GlmUsage.app/Contents/MacOS/GlmUsage --self-test
./GlmUsage.app/Contents/MacOS/GlmUsage --peak-test
python3 -m unittest discover -s tests -p '*_test.py'
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n
codesign --verify --deep --strict GlmUsage.app
scripts/check-keychain-release.sh GlmUsage.app KeychainService/Release.cdhash
./GlmUsage.app/Contents/MacOS/GlmUsage --keychain-service-test
```

准备 `release-notes/vX.Y.Z.md`，以用户可感知的语言说明本次变化；空文件或已有 Release 说明不一致会阻止发布。确认工作区干净、HEAD 已推送且版本号符合变更类型后，执行 `scripts/release.sh vX.Y.Z`。

脚本先核对 `origin` 的拉取和实际推送地址。两者均须唯一，且指向本仓库。确认 HEAD 与 `origin/main` 一致后，再创建标签、构建、运行自检和峰谷测试、检查签名、制作 DMG 和 ZIP 及校验文件。推送使用完整标签引用，关闭自动附带其他标签。已有 Release 的资产处理以脚本检查结果为准。

**脚本不会自动执行 Python 回归、真实面板更新、崩溃回滚或最低系统版本验收。**

### 钥匙串组件检查

发布需要本地签名身份和与 `KeychainService/Release.cdhash` 一致的组件。构建顺序为先签 XPC，再单独签主程序，最后递归验证。禁止对外层包使用递归重签。当前的发布脚本在推送前检查双方证书、签名标识和组件指纹。缺失组件、临时签名或组件意外变化会阻止发布。

工具链升级导致重新编译的指纹发生变化时，先确认服务源码和安全边界没有变化。需要复用时，可将 `GLM_SIGNED_KEYCHAIN_SERVICE` 设为已核验旧包中的 `Contents/XPCServices/GlmUsageKeychain.xpc` 绝对路径，构建仍会复核组件。若服务必须进行安全更新，应单独审查变化，重新演练、更新基准指纹，在版本说明里告知可能需要重新授权。不可为通过检查直接覆盖基准。

## 3. 更新链路验收

面板与脚本均要求标签下各有唯一的 ZIP 和 SHA256 文件，下载地址必须与仓库、标签和文件名完全一致。下载仅走 HTTPS。脚本固定计算 `GlmUsage.zip` 的摘要，并与发布脚本生成的单行文件逐字节比较。

下载包和暂存副本都会核对身份、版本和签名。换包前重新检查启动项的标签和实际程序路径。新版需要同一个目标进程连续驻留约 3 秒，最长观察约 10 秒。回滚先等目标进程退出，无法安全恢复时保留旧包备份。

更新器或更新控制器变化后，还需在获准的真实安装副本上验收以下项目。

1. 安装上一个正式 Release；
2. 确认发现新版时显示更新按钮和版本号圆点，点开说明并确认安装，观察下载、安装和重启。下载或安装失败时应只弹窗一次，后台检查失败不弹窗。
3. 核对新版版本、额度加载、重置卡、Popover 交互和自启状态；
4. 注入启动失败，确认旧包恢复并能重新运行；
5. 覆盖 LaunchAgent 正常、关闭自启和路径含空格等状态；
6. 记录版本、路径、日期和结果，不把 mock 通过写成真实验收。

## 4. 发布后检查

- 重新下载 ZIP，核对 SHA256、压缩包完整性和 `CUBuildVersion`；
- 核对 Bundle Identifier、签名状态，并从发布包运行离线自检与 Peak 测试；
- 确认 Release 非 draft、非 prerelease 且三个资产完整；
- 确认更新列表选择目标版本，不选择资产不完整的更高版本。

## 5. 回滚与事故处理

更新脚本在停止旧进程后失败时，应恢复旧包并尝试重启。进程存在不等于应用健康，发布者仍需保留上一个已知可用的 Release 和安装包。

更新器拒绝降级。出现严重问题时，应撤回或预发布化受影响 Release，并发布版本号更高的修复版，而不是依赖自动降级。

## 6. 当前公开分发限制

- 当前构建优先使用本机稳定自签身份，缺失时回退ad-hoc；两者均非Developer ID公证。
- ZIP 与 SHA256 来自同一 Release，尚无独立发布者签名验证。
- [GitHub Actions](../../.github/workflows/ci.yml) 在 macOS 26 上执行构建、离线自检、峰谷、Python、Shell 和签名校验。它没有覆盖 macOS 13 / 14 / 15 的完整兼容性矩阵或真实升级。
- 完整面板点击升级与崩溃回滚应成为更新链路变化的固定验收，而非默认假设已完成。

发布说明应区分脚本模拟、隔离签名包演练和真实安装验收。参见[工程审查记录](../verification/2026-12-26-project-review.md)。
