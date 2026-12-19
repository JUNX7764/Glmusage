#!/bin/bash
# 正式包必须复用已核准的钥匙串组件。更改基准指纹前须重新验证跨版本授权。
set -euo pipefail
export LC_ALL=C

fail() { echo "!! $*" >&2; exit 1; }
[ "$#" -eq 2 ] || fail "用法：$0 GlmUsage.app KeychainService/Release.cdhash"
APP="$1"
PIN="$2"
XPC="$APP/Contents/XPCServices/GlmUsageKeychain.xpc"
[ -d "$XPC" ] && [ ! -L "$XPC" ] || fail "缺少内置钥匙串组件"
[ -f "$PIN" ] && [ ! -L "$PIN" ] || fail "缺少钥匙串组件基准指纹"
EXPECTED="$(awk 'NR != 1 || length != 40 || /[^0-9a-f]/ {exit 1} {print} END {if (NR != 1) exit 1}' "$PIN")" \
    || fail "钥匙串组件基准指纹须为单行 40 位小写十六进制"

codesign --verify --deep --strict "$APP" || fail "发布包签名或嵌套代码校验失败"
read_signer() {
    local signer
    signer="$(/usr/libexec/PlistBuddy -c 'Print :GLMKeychainSigner' "$1/Contents/Info.plist")" \
        || fail "无法读取钥匙串组件签名标识"
    [[ "$signer" =~ ^[[:xdigit:]]{40}$ ]] || fail "钥匙串组件签名标识格式错误"
    printf '%s' "$signer" | tr 'A-F' 'a-f'
}
SIGNER="$(read_signer "$XPC")"
[ "$(read_signer "$APP")" = "$SIGNER" ] || fail "主程序与钥匙串组件声明的签名身份不一致"

# 同时核对 plist 和签名中的标识。指定实际叶证书，拒绝同名证书和 ad-hoc 签名。
verify_peer() {
    local bundle="$1" identifier="$2"
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")" = "$identifier" ] \
        || fail "$identifier 的 Bundle ID 不匹配"
    codesign --verify --strict -R "=identifier \"$identifier\" and certificate leaf = H\"$SIGNER\"" "$bundle" \
        || fail "$identifier 的签名身份与钥匙串组件不匹配"
}
verify_peer "$APP" com.local.glm-usage
verify_peer "$XPC" com.local.glm-usage.keychain

ACTUAL="$(codesign --display --verbose=4 --architecture arm64 "$XPC" 2>&1 | sed -n 's/^CDHash=//p')" \
    || fail "无法读取钥匙串组件指纹"
[[ "$ACTUAL" =~ ^[0-9a-f]{40}$ ]] || fail "钥匙串组件签名未提供有效的 CDHash"
[ "$ACTUAL" = "$EXPECTED" ] \
    || fail "钥匙串组件指纹已改变，可能导致用户重新授权。已停止发布，请检查组件构建和签名。"
echo "钥匙串组件身份与基准指纹一致 ($ACTUAL)"
