#!/bin/bash
# 编译并打包 GlmUsage 菜单栏小工具
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/GlmUsage.app"

# 版本注入：tag 即版本（git describe），无 tag 退化短 hash，未提交改动追加 -dirty。
# 打包时写进产物 Info.plist 自定义键（CUBuildVersion），app 运行时读 Bundle——不能生成第二个 .swift：
# 多文件编译下只有 main.swift 允许 top-level 代码，GlmUsage.swift 的命令行入口依赖 top-level
VERSION_DESCRIBE="$(git -C "$DIR" describe --tags --always --dirty 2>/dev/null || echo unknown)"
COMMIT="$(git -C "$DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

echo "== 版本 ${VERSION_DESCRIBE}（commit ${COMMIT}）=="

# 图标：缺失时用脚本生成（macOS 13+ 自带 swift / iconutil / sips）
if [ ! -f "$DIR/AppIcon.icns" ]; then
    echo "== 生成图标 =="
    (cd "$DIR" && swift scripts/icon_gen.swift)
fi

# macOS 26 SDK enables the native popover glass appearance; runtime still supports macOS 13+.
SDK_VERSION="$(xcrun --show-sdk-version 2>/dev/null || true)"
SDK_MAJOR="${SDK_VERSION%%.*}"
if ! [[ "$SDK_MAJOR" =~ ^[0-9]+$ ]] || [ "$SDK_MAJOR" -lt 26 ]; then
    echo "错误: 需要 macOS 26+ SDK 编译" >&2
    exit 1
fi

# 只有可验证双方身份的签名构建才启用凭据服务。无证书的开发环境保留进程内实现。
SIGNER="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"local-codesign"/ {print $2}' || true)"
if [ -n "$SIGNER" ] && ! [[ "$SIGNER" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "错误: local-codesign 签名身份不唯一或不合法" >&2
    exit 1
fi
echo "== 编译 Swift 源码 =="
# 必须显式指定部署目标：本机 CLT 默认 target 是 macosx28.0（比当前系统 macOS 27 新），
# 缺省编译出的二进制 minos=28.0 会被 LaunchServices 拒绝（"不能与此版本 macOS 配合使用"）。
# GlmUsage.swift 保留唯一 top-level 入口；新增文件只能声明类型，不能增加第二个 main。
# 多文件编译下只有名为 main.swift 的文件允许 top-level 代码，因此把 GlmUsage.swift
# 以符号链接为 main.swift 放进临时编译目录，根目录与 Sources/ 的其余 Swift 文件按真实路径参与编译。
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/glm-build.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ln -s "$DIR/GlmUsage.swift" "$STAGE/main.swift"
sources=("$STAGE/main.swift")
while IFS= read -r source; do
    sources+=("$source")
done < <(find "$DIR" -maxdepth 1 -name '*.swift' ! -name 'GlmUsage.swift' -print | sort)
while IFS= read -r source; do
    sources+=("$source")
done < <(find "$DIR/Sources" -maxdepth 1 -name '*.swift' -print | sort)
if [ -n "$SIGNER" ]; then sources+=(-D GLM_KEYCHAIN_XPC); fi
swiftc -O -target arm64-apple-macos13.0 -o "$DIR/GlmUsage-bin" "${sources[@]}"

echo "== 打包 .app =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
cp "$DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
mv "$DIR/GlmUsage-bin" "$APP/Contents/MacOS/GlmUsage"
chmod +x "$APP/Contents/MacOS/GlmUsage"

# 产物版本号取 describe 的数字前缀（v1.0.0 / v1.0.0-3-gx → 1.0.0）；无 tag 时 0.0.0
PLIST_VERSION="0.0.0"
case "$VERSION_DESCRIBE" in
    v[0-9]*)
        PLIST_VERSION="${VERSION_DESCRIBE#v}"
        PLIST_VERSION="${PLIST_VERSION%%-*}"
        ;;
esac
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $PLIST_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $PLIST_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CUBuildVersion string ${VERSION_DESCRIBE}" "$APP/Contents/Info.plist"

# 就地更新脚本随包内置：app 菜单点击更新时由后台作业运行（从 GitHub Releases 下载
# 发布包替换，不依赖 clone 目录），见 GlmUsage.swift onUpdateApp
cp "$DIR/scripts/update.sh" "$APP/Contents/Resources/update.sh"
chmod +x "$APP/Contents/Resources/update.sh"

echo "== 签名 =="
if [ -n "$SIGNER" ]; then
  XPC="$APP/Contents/XPCServices/GlmUsageKeychain.xpc"
  plutil -insert GLMKeychainSigner -string "$SIGNER" "$APP/Contents/Info.plist"
  if [ -n "${GLM_SIGNED_KEYCHAIN_SERVICE:-}" ]; then
    # 允许跨工具链复用上次已核准的签名组件。复用后仍须通过固定指纹与双向签名检查。
    mkdir -p "$(dirname "$XPC")"
    ditto "$GLM_SIGNED_KEYCHAIN_SERVICE" "$XPC"
  else
    "$DIR/scripts/build-keychain-service.sh" "$XPC" "$SIGNER"
  fi
  # 必须由内向外单独签名，外层禁止 --deep 重签已固定的组件。
  codesign --force --options runtime --sign "$SIGNER" "$APP"
  if ! "$DIR/scripts/check-keychain-release.sh" "$APP" "$DIR/KeychainService/Release.cdhash"; then
    if [ -n "${GLM_SIGNED_KEYCHAIN_SERVICE:-}" ]; then exit 1; fi
    echo "   (仅限开发验证。新组件身份未核准，不要覆盖用户已授权的安装版)" >&2
  fi
else
  echo "   (无 local-codesign，仅开发构建，凭据在应用内读取)"
  codesign --force --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "== 完成: ${APP}（版本 ${VERSION_DESCRIBE}）=="
