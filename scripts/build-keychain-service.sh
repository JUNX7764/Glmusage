#!/bin/bash
# 组件不引入 Git 版本、主程序资源或主程序源码。第三个参数只用于编译独立测试域。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
target="$1"
signer="$2"
[[ "$signer" =~ ^[0-9A-Fa-f]{40}$ ]] || exit 1
[[ "$target" = /*/GlmUsageKeychain.xpc && ! -e "$target" ]] || exit 1
plist="$target/Contents/Info.plist"
mkdir -p "$target/Contents/MacOS"
cp KeychainService/Info.plist "$plist"
plutil -insert GLMKeychainSigner -string "$signer" "$plist"
sources=(Sources/GLMKeychainProtocol.swift Sources/GLMKeychainLegacy.swift Sources/GLMKeychainBackend.swift KeychainService/main.swift)
if [[ "$#" = 3 ]]; then
    [[ "$3" = /*/GlmUsageLab.keychain ]] || exit 1
    sources+=(-D GLM_KEYCHAIN_LAB tests/keychain-upgrade/Fixture.swift)
    plutil -replace CFBundleIdentifier -string com.local.glm-usage.auth-lab.keychain "$plist"
    plutil -replace CFBundleDisplayName -string "GlmUsage 授权演练" "$plist"
    plutil -insert GLMKeychainLabPath -string "$3" "$plist"
fi
swiftc -O -whole-module-optimization -target arm64-apple-macos13.0 \
    -module-name GlmUsageKeychain -D GLM_KEYCHAIN_XPC -D GLM_KEYCHAIN_SERVICE \
    -o "$target/Contents/MacOS/GlmUsageKeychain" "${sources[@]}"
codesign --force --sign "$signer" --options runtime --timestamp=none "$target"
codesign --verify --strict "$target"
