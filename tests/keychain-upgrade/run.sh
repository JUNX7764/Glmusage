#!/bin/bash
# 本机隔离演练。仅 --migration 流程需要在 A 版手动确认一次系统授权。
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$PWD"
case "${1:-}" in --fresh|--migration) mode="$1";; *) echo 'Usage: tests/keychain-upgrade/run.sh --fresh | --migration'; exit 2;; esac
signer="$(security find-identity -v -p codesigning | awk '/"local-codesign"/ {print $2}')"
[[ "$signer" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo '演练需要唯一的 local-codesign 签名身份'; exit 1; }
mkdir -p .tmp
lab="$(mktemp -d "$root/.tmp/keychain-upgrade.XXXXXX")"
keychain="$lab/GlmUsageLab.keychain"
export TMPDIR="$lab/"
app="$lab/Applications/GlmUsageLab.app"
executable="$app/Contents/MacOS/GlmUsageLab"
service=GlmUsageKeychain.xpc
snapshot() {
    { security list-keychains -d user; security default-keychain -d user; } | shasum -a 256
}
original="$(snapshot)"
finish() {
    local result=$?
    trap - EXIT
    if [ "$original" != "$(snapshot)" ]; then
        echo '默认钥匙串或搜索列表有变化，停止演练。' >&2
        exit 1
    fi
    echo 'Default keychain and search list unchanged.'
    /usr/bin/trash "$lab"
    exit "$result"
}
trap finish EXIT
swiftc -suppress-warnings -O -target arm64-apple-macos13.0 tests/keychain-upgrade/{Fixture.swift,create/main.swift} -o "$lab/CreateFixture"
if [ "$mode" = --fresh ]; then "$lab/CreateFixture" "$keychain"; else "$lab/CreateFixture" "$keychain" --seed; fi
mkdir "$lab/Applications"
cdhash() {
    codesign --display --verbose=4 --arch arm64 "$1" 2>&1 | sed -n 's/^CDHash=//p'
}
pack() {
    local version="$1" bundle="$lab/$1/GlmUsageLab.app"
    local plist="$bundle/Contents/Info.plist"
    mkdir -p "$bundle/Contents/MacOS"
    cp Info.plist "$plist"
    plutil -replace CFBundleIdentifier -string com.local.glm-usage.auth-lab "$plist"
    plutil -replace CFBundleExecutable -string GlmUsageLab "$plist"
    plutil -replace CFBundleName -string GlmUsageLab "$plist"
    plutil -replace CFBundleDisplayName -string 'GlmUsage 授权演练' "$plist"
    plutil -replace CFBundleVersion -string "$version" "$plist"
    plutil -replace CFBundleShortVersionString -string "$version" "$plist"
    plutil -insert GLMKeychainSigner -string "$signer" "$plist"
    swiftc -O -target arm64-apple-macos13.0 -D GLM_KEYCHAIN_XPC -D GLM_KEYCHAIN_LAB \
        -module-name "GlmUsageLab${version%%.*}" Sources/{GLMKeychainProtocol,GLMKeychainClient}.swift \
        tests/keychain-upgrade/client/main.swift -o "$bundle/Contents/MacOS/GlmUsageLab"
    "$root/scripts/build-keychain-service.sh" "$bundle/Contents/XPCServices/$service" "$signer" "$keychain" >"$lab/$version.build" 2>&1 || {
        tail -15 "$lab/$version.build"; return 1;
    }
    codesign --force --options runtime --sign "$signer" "$bundle"
    ditto -c -k --sequesterRsrc --keepParent "$bundle" "$lab/$version.zip"
    (cd "$lab" && shasum -a 256 "$version.zip" >"$version.zip.sha256" && shasum -a 256 -c "$version.zip.sha256")
}
# 每次都重编、重签、打包再解压。只接受不同主程序和完全相同的组件身份。
lastHost=""
fixedService=""
install_version() {
    local version="$1" dest="$lab/$1/unpacked"
    ditto -x -k "$lab/$version.zip" "$dest"
    local new="$dest/GlmUsageLab.app"
    codesign --verify --deep --strict "$new"
    local hostHash serviceHash
    hostHash="$(cdhash "$new")"; serviceHash="$(cdhash "$new/Contents/XPCServices/$service")"
    [[ "$hostHash" =~ ^[0-9a-f]{40}$ && "$serviceHash" =~ ^[0-9a-f]{40}$ ]]
    [[ "$hostHash" != "$lastHost" && ( -z "$fixedService" || "$fixedService" = "$serviceHash" ) ]]
    test "$(plutil -extract CFBundleShortVersionString raw "$new/Contents/Info.plist")" = "$version"
    lastHost="$hostHash"; fixedService="$serviceHash"
    if [ -d "$app" ]; then mv "$app" "$lab/$version/previous.app"; fi
    mv "$new" "$app"
    codesign --verify --deep --strict "$app"
    echo "version=$version host=$hostHash service=$serviceHash"
}
for version in 1.0.0 2.0.0 3.0.0; do pack "$version"; done
install_version 1.0.0
if [ "$mode" = --fresh ]; then
    "$executable" --save
    read_mode=--cold
else
    "$executable" --check-denied
    "$executable" --authorize-migration
    read_mode=--cold-migration
fi
# 一个进程只读一次。强制后续主程序与服务均为新进程，禁止凭借旧连接通过。
lastPID=""
cold_read() {
    local report pid
    report="$("$executable" "$read_mode")" || { echo "$report"; return 1; }
    echo "$report"
    pid="$(printf '%s\n' "$report" | sed -n 's/.* component=\([0-9]*\) .*/\1/p')"
    [[ -n "$pid" && "$pid" != 0 && "$pid" != "$lastPID" ]]
    lastPID="$pid"
}
cold_read
for version in 2.0.0 3.0.0; do
    install_version "$version"
    cold_read
done
# 只做握手。分别用 ad-hoc 证书替换一端，双方都必须拒绝。
for side in host service; do
    bad="$lab/$side/GlmUsageLab.app"
    ditto "$app" "$bad"
    if [ "$side" = host ]; then
        codesign --force --sign - "$bad"
    else
        codesign --force --sign - "$bad/Contents/XPCServices/$service"
        codesign --force --sign "$signer" --options runtime "$bad"
    fi
    codesign --verify --deep --strict "$bad"
    echo "Untrusted $side"
    "$bad/Contents/MacOS/GlmUsageLab" --check-untrusted
done
echo "PASS $mode: one setup, cold A -> B -> C, no interactive operation after setup."
