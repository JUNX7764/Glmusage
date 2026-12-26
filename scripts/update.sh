#!/bin/bash
# GlmUsage 就地更新：下载并验证 Release，暂存成功后换包；启动失败恢复旧版本。
set -euo pipefail

REPO="JUNX7764/Glmusage"
API_URL="https://api.github.com/repos/${REPO}/releases?per_page=20"
APP_NAME="GlmUsage.app"
EXECUTABLE="GlmUsage"
LABEL="com.local.glm-usage"
MYUID="$(id -u)"
AGENT_PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"

TMP=""
KEEP_TMP=0
WORK=""
BACKUP=""
INSTALLED=""
AGENT=0
JOB_LOADED=0
PREF_PLIST=0
BOOTSTRAPPED=0
STOPPED=0
SUCCESS=0
NEW_VERSION=""
[ "$#" -eq 2 ] || { echo "!! 需要目标版本和当前应用路径"; exit 1; }
TARGET_TAG="$1"
INSTALLED="$2"
[[ "$TARGET_TAG" =~ ^v?[0-9]+(\.[0-9]+)+$ ]] || { echo "!! 目标版本无效"; exit 1; }
[ -d "$INSTALLED" ] && [ ! -L "$INSTALLED" ] && [ "$(basename "$INSTALLED")" = "$APP_NAME" ] || { echo "!! 应用路径无效"; exit 1; }
INSTALLED="$(cd "$(dirname "$INSTALLED")" && pwd -P)/${APP_NAME}"
BINARY="${INSTALLED}/Contents/MacOS/${EXECUTABLE}"
[ -f "$BINARY" ] && [ -x "$BINARY" ] && [ ! -L "$BINARY" ] || { echo "!! 当前应用缺少可执行文件"; exit 1; }
matches_app() {
    local info="$1/Contents/Info.plist"
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null)" = "$LABEL" ] &&
        [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info" 2>/dev/null)" = "$EXECUTABLE" ]
}
matches_app "$INSTALLED" || { echo "!! 当前应用身份不符，已中止"; exit 1; }
# 从下载目录直接运行的应用会被 Gatekeeper 挂载到只读的 App Translocation 位置，
# 暂存与换包必然失败；在联网下载前就给出可操作的指引。
case "$INSTALLED" in
    *"/AppTranslocation/"*) echo "!! ${APP_NAME} 正在从临时位置运行（App Translocation），无法原地更新。请退出应用，把它拖入「应用程序」文件夹后重新打开再更新"; exit 1 ;;
esac
TMP="$(mktemp -d)" || { echo "!! 无法创建下载临时目录，已中止"; exit 1; }

# 仅匹配实际可执行路径；遇到同名的其他副本时中止，绝不按名称杀进程。
processes() { ps -axo pid=,comm=; }
target_pids() {
    while read -r pid command; do
        case "$command" in "$BINARY") echo "$pid";; esac
    done < <(processes)
}
other_copy_running() {
    while read -r pid command; do
        case "$command" in
          "$BINARY") ;;
          *"/${EXECUTABLE}") return 0;;
        esac
    done < <(processes)
    return 1
}
stop_target() {
    local pid
    while read -r pid; do [ -z "$pid" ] || kill "$pid" 2>/dev/null || true; done < <(target_pids)
}
wait_target_exit() {
    local i=0
    while [ "$i" -lt 25 ]; do
        [ -z "$(target_pids)" ] && return 0
        sleep 0.2
        i=$((i + 1))
    done
    [ -z "$(target_pids)" ]
}
xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}
version_newer() {
    /usr/bin/osascript -l JavaScript - "$1" "$2" <<'JXA'
function run(a) {
  function parts(s) { let m = /^v?(\d+(?:\.\d+)+)(?:-.+)?$/.exec(s); return m ? m[1].split('.').map(Number) : null; }
  let n = parts(a[0]), o = parts(a[1]); if (!n || !o) return 'no';
  for (let i = 0; i < Math.max(n.length, o.length); i++) {
    let x = n[i] || 0, y = o[i] || 0; if (x !== y) return x > y ? 'yes' : 'no';
  }
  return 'no';
}
JXA
}

job_program() {
    awk '/^[[:space:]]*program = / { sub(/^[[:space:]]*program = /, ""); print; exit }' <<< "$1"
}

matches_agent() {
    local program
    [ -f "$AGENT_PLIST" ] && [ ! -L "$AGENT_PLIST" ] || return 1
    [ "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$AGENT_PLIST" 2>/dev/null)" = "$LABEL" ] || return 1
    [ "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$AGENT_PLIST" 2>/dev/null)" = "$BINARY" ] || return 1
    # Program 可覆盖 ProgramArguments 的可执行路径，存在时必须同样匹配。
    if program="$(/usr/libexec/PlistBuddy -c 'Print :Program' "$AGENT_PLIST" 2>/dev/null)"; then
        [ "$program" = "$BINARY" ] || return 1
    fi
    return 0
}

start_and_wait() {
    local previous="" current="" stable=0
    # 启动判定按用户意图：plist 偏好存在或原 job 已加载 → bootstrap 接管拉起
    # （回滚路径同规则）；两者皆无（用户意图无记录）→ open -n 普通启动，不猜测
    if [ "$AGENT" = 1 ] || [ "$PREF_PLIST" = 1 ]; then
        matches_agent || { echo "!! LaunchAgent 配置已变化，停止加载"; return 1; }
        launchctl bootstrap "gui/${MYUID}" "$AGENT_PLIST" || { echo "!! LaunchAgent 加载失败，无法启动应用"; return 1; }
        BOOTSTRAPPED=1
    else
        open -n "$INSTALLED" || { echo "!! 应用启动命令失败"; return 1; }
    fi
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        current="$(target_pids)"
        # 不能把崩溃后换 PID 的反复拉起、或同时存在的多个实例当作稳定驻留。
        if [[ "$current" =~ ^[0-9]+$ ]] && [ "$current" = "$previous" ]; then
            stable=$((stable + 1))
            if [ "$stable" -ge 3 ]; then return 0; fi
        else
            stable=0
        fi
        previous="$current"
        sleep 1
    done
    echo "!! ${EXECUTABLE} 启动后未稳定驻留"
    return 1
}

rollback() {
    echo "==> 更新失败，恢复旧版本"
    set +e
    # 首次更新可能只有 plist、没有旧任务。新版未驻留不代表任务未注册；
    # 回滚时只卸载本次成功注册、且此刻仍指向目标副本的任务，避免重复 bootstrap。
    if [ "$BOOTSTRAPPED" = 1 ] && JOB_INFO="$(launchctl print "gui/${MYUID}/${LABEL}" 2>/dev/null)" \
        && [ "$(job_program "$JOB_INFO")" = "$BINARY" ]; then
        launchctl bootout "gui/${MYUID}/${LABEL}" >/dev/null 2>&1
    fi
    stop_target
    if ! wait_target_exit; then
        echo "!! 目标进程仍未退出，停止回滚以避免重复启动"
        return 1
    fi
    if [ -d "$BACKUP" ]; then
        if [ -d "$INSTALLED" ]; then
            mv "$INSTALLED" "$WORK/failed.app" || { echo "!! 无法移开启动失败的版本，已保留备份"; return 1; }
        fi
        mv "$BACKUP" "$INSTALLED" || {
            echo "!! 旧包恢复失败，备份保留在：${BACKUP}"
            return 1
        }
    fi
    start_and_wait
}

on_exit() {
    local rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ] && [ "$STOPPED" = 1 ] && [ "$SUCCESS" = 0 ]; then
        rollback || rc=$?
    fi
    if [ "$KEEP_TMP" = 0 ]; then
        rm -rf "$TMP"
    fi
    if [ -n "$WORK" ]; then
        if [ -n "$BACKUP" ] && [ -e "$BACKUP" ]; then
            echo "!! 更新备份保留在：${BACKUP}"
        else
            rm -rf "$WORK"
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT

echo "==> 1/5 查找并下载最新可安装 Release"
# 不假设 releases/latest 一定带附件：人工建 Release 或上传中断时会留下空 Release。
# 用 macOS 自带 JXA 解析 GitHub JSON，跳过 draft/prerelease 及 ZIP/SHA256 不完整的条目。
if ! curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 \
    -H 'Accept: application/vnd.github+json' -H 'User-Agent: GlmUsage-Updater' \
    -o "${TMP}/releases.json" "$API_URL"; then
    echo "!! Release 信息获取失败，请检查网络后重试"
    exit 1
fi
if ! SELECTION="$(/usr/bin/osascript -l JavaScript - "${TMP}/releases.json" "$EXECUTABLE" "$TARGET_TAG" <<'JXA'
function run(argv) {
    const text = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
    if (!text) { return ""; }
    const releases = JSON.parse(text.js);
    if (!Array.isArray(releases)) { return ""; }
    const zipName = argv[1] + ".zip";
    for (const release of releases) {
        if (release.tag_name !== argv[2] || release.draft || release.prerelease || !Array.isArray(release.assets)) { continue; }
        const zip = release.assets.filter(asset => asset && asset.name === zipName);
        const checksum = release.assets.filter(asset => asset && asset.name === zipName + ".sha256");
        if (zip.length === 1 && checksum.length === 1 && typeof release.tag_name === "string") {
            return [zip[0].browser_download_url, checksum[0].browser_download_url, release.tag_name].join("\t");
        }
    }
    return "";
}
JXA
)"; then
    echo "!! Release 信息解析失败，已中止"
    exit 1
fi
if [ -z "$SELECTION" ]; then
    echo "!! 没有找到 ZIP 和 SHA256 齐全的 Release，已中止"
    exit 1
fi
IFS=$'\t' read -r ZIP_URL SHA256_URL RELEASE_TAG <<< "$SELECTION"
case "$ZIP_URL" in
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${EXECUTABLE}.zip") ;;
    *) echo "!! Release 返回了非预期的 ZIP 地址，已中止"; exit 1 ;;
esac
case "$SHA256_URL" in
    "https://github.com/${REPO}/releases/download/${TARGET_TAG}/${EXECUTABLE}.zip.sha256") ;;
    *) echo "!! Release 返回了非预期的 SHA256 地址，已中止"; exit 1 ;;
esac
echo "==> 下载 ${RELEASE_TAG}（${ZIP_URL}）"
DOWNLOAD_PROGRESS=--silent
if [ -n "${UPDATE_PROGRESS_FILE:-}" ]; then
    DOWNLOAD_PROGRESS=--progress-bar
fi
if ! curl -fL --proto '=https' --proto-redir '=https' "$DOWNLOAD_PROGRESS" --max-time 180 -o "${TMP}/GlmUsage.zip" "$ZIP_URL" 2>"${UPDATE_PROGRESS_FILE:-/dev/null}"; then
    echo "!! 发布包下载失败，请稍后重试"
    exit 1
fi

echo "==> 2/5 校验发布包"
# SHA256 校验：release.sh 随包上传 GlmUsage.zip.sha256，缺失或不匹配即中止
if ! curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 -o "${TMP}/GlmUsage.zip.sha256" "$SHA256_URL"; then
    echo "!! 校验文件下载失败（Release 缺少 SHA256 或网络异常），已中止"
    exit 1
fi
# 与 release.sh 的单行产物逐字节比对。不能由校验文件选择实际参与校验的文件。
if ! (cd "$TMP" && shasum -a 256 GlmUsage.zip | cmp -s - GlmUsage.zip.sha256); then
    echo "!! 发布包 SHA256 校验失败，已中止"
    exit 1
fi
if ! unzip -q -o "${TMP}/GlmUsage.zip" -d "$TMP"; then
    echo "!! 发布包解压失败，已中止"
    exit 1
fi
NEW_APP="${TMP}/${APP_NAME}"
NEW_BINARY="${NEW_APP}/Contents/MacOS/${EXECUTABLE}"
if [ -L "$NEW_APP" ] || [ -L "$NEW_BINARY" ] || [ ! -f "$NEW_BINARY" ] || [ ! -x "$NEW_BINARY" ]; then
    echo "!! 发布包内容异常（缺可执行文件）"
    exit 1
fi
if ! NEW_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${NEW_APP}/Contents/Info.plist")"; then
    echo "!! 发布包缺少构建版本"
    exit 1
fi
[ "$NEW_VERSION" = "$TARGET_TAG" ] || { echo "!! 发布包构建版本与目标不符"; exit 1; }
OLD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${INSTALLED}/Contents/Info.plist")" || { echo "!! 当前应用缺少构建版本"; exit 1; }
if [ "$(version_newer "$NEW_VERSION" "$OLD_VERSION")" = yes ]; then :; else
    case "$OLD_VERSION" in
        *-dirty|unknown) echo "!! 当前是开发构建（版本 ${OLD_VERSION}），不支持自动更新，请手动安装正式版" ;;
        *) echo "!! 目标版本必须高于当前应用（当前 ${OLD_VERSION}，目标 ${NEW_VERSION}）" ;;
    esac
    exit 1
fi
# 纵深防御：URL 白名单与 SHA256 之外，再复验发布包身份，防止同源包内容错装
matches_app "$NEW_APP" || { echo "!! 发布包 Bundle Identifier 或可执行文件名不符，已中止"; exit 1; }
if ! codesign --verify --deep --strict "$NEW_APP"; then
    echo "!! 新版本签名校验未通过，已中止"
    exit 1
fi
if ! "$NEW_BINARY" --self-test; then
    echo "!! 新版本离线自检未通过，已中止"
    exit 1
fi
if ! "$NEW_BINARY" --peak-test; then
    echo "!! 新版本峰值自检未通过，已中止"
    exit 1
fi

if other_copy_running; then
    echo "!! 检测到另一应用副本正在运行，已中止"
    exit 1
fi
# 只读探测：job 是否已加载（print + program 精确比对）与 plist 偏好是否存在。
# bootout 判定保持「已加载且身份匹配」（AGENT）；替换后的启动判定改为
# plist 偏好存在或原 job 已加载 → bootstrap，两者皆无 → open -n（用户意图无记录不猜测）。
JOB_LOADED=0
PREF_PLIST=0
if JOB_INFO="$(launchctl print "gui/${MYUID}/${LABEL}" 2>/dev/null)"; then
    LOADED_BINARY="$(job_program "$JOB_INFO")"
    [ "$LOADED_BINARY" = "$BINARY" ] || { echo "!! 已加载的 LaunchAgent 指向另一副本或无法确认，已中止"; exit 1; }
    JOB_LOADED=1
fi
if [ -e "$AGENT_PLIST" ] || [ -L "$AGENT_PLIST" ]; then
    matches_agent || { echo "!! LaunchAgent 指向另一副本或配置无效，已中止"; exit 1; }
    PREF_PLIST=1
elif [ "$JOB_LOADED" = 1 ]; then
    # 曾加载但偏好缺失（旧版关闭开关只删 plist、不解除托管的遗留状态）：保守保留托管
    # 语义，按 App 同款定义恢复 plist，保证 bootout 后 bootstrap 能把应用接管拉回；
    # 回滚路径的 bootstrap 同样依赖该文件。
    mkdir -p "$(dirname "$AGENT_PLIST")" || { echo "!! 无法创建 LaunchAgents 目录，已中止"; exit 1; }
    ESCAPED_BINARY="$(xml_escape "$BINARY")"
    cat > "$AGENT_PLIST" <<PLIST || { echo "!! 无法恢复 LaunchAgent 配置，已中止"; exit 1; }
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array><string>${ESCAPED_BINARY}</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
</dict>
</plist>
PLIST
    PREF_PLIST=1
fi
AGENT="$JOB_LOADED"

echo "==> 3/5 在安装位置旁暂存新版本"
WORK="$(mktemp -d "$(dirname "$INSTALLED")/.${APP_NAME}.update.XXXXXX")" || { echo "!! 无法在应用旁创建暂存目录（磁盘空间或位置权限不足），已中止"; exit 1; }
STAGE="${WORK}/new/${APP_NAME}"
BACKUP="${WORK}/old/${APP_NAME}"
mkdir -p "$(dirname "$STAGE")" "$(dirname "$BACKUP")"
if ! cp -R "$NEW_APP" "$STAGE"; then
    echo "!! 暂存新版本失败（磁盘空间或权限不足），已中止"
    exit 1
fi
[ -x "${STAGE}/Contents/MacOS/${EXECUTABLE}" ] || { echo "!! 暂存后的新版本内容异常，已中止"; exit 1; }
if ! matches_app "$STAGE" || [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "$STAGE/Contents/Info.plist")" != "$NEW_VERSION" ] \
    || ! codesign --verify --deep --strict "$STAGE"; then
    echo "!! 暂存后的应用身份、版本或签名校验失败，已中止"
    exit 1
fi
if [ "$PREF_PLIST" = 1 ] && ! matches_agent; then
    echo "!! 暂存时 LaunchAgent 配置已变化，已中止"; exit 1
fi

echo "==> 4/5 停止 ${LABEL} 并切换版本"
if [ "$AGENT" = 1 ]; then
    JOB_INFO="$(launchctl print "gui/${MYUID}/${LABEL}" 2>/dev/null)" && [ "$(job_program "$JOB_INFO")" = "$BINARY" ] \
        || { echo "!! 已加载的 LaunchAgent 身份已变化，已中止"; exit 1; }
    launchctl bootout "gui/${MYUID}/${LABEL}"
fi
STOPPED=1
stop_target
if ! wait_target_exit; then
    echo "!! 旧进程仍未退出，取消换包"
    exit 1
fi
mv "$INSTALLED" "$BACKUP"
if ! mv "$STAGE" "$INSTALLED"; then
    echo "!! 新版本移入安装位置失败，将恢复旧版本"
    exit 1
fi
if [ "$(/usr/libexec/PlistBuddy -c 'Print :CUBuildVersion' "${INSTALLED}/Contents/Info.plist")" != "$NEW_VERSION" ]; then
    echo "!! 安装后的版本校验失败"
    exit 1
fi

echo "==> 5/5 启动并检查新版本"
start_and_wait
# 启动验证通过即锁定成功：随后的清理若失败，退出 trap 不得回滚（避免误杀已验证健康的新版本）
SUCCESS=1
rm -rf "$BACKUP"
BACKUP=""
rm -rf "$WORK"
WORK=""
echo "✅ 更新完成：${INSTALLED}（版本 ${NEW_VERSION}）"
