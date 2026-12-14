#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
# SwiftUI 宏依赖完整 Xcode。指定当前构建使用的工具链，不改变系统 xcode-select。
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
build="${BUILD_DIR:-.build}"
# 云盘会写入 FinderInfo，签名阶段需要在本地临时目录中组装无附加属性的应用包。
stage="$(mktemp -d "${TMPDIR:-/tmp}/PlaylistBridge.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/歌单桥.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
flags=(-parse-as-library -swift-version 5 -target arm64-apple-macos14 -module-cache-path "$build/cache" -Xlinker -no_adhoc_codesign)
xcrun swiftc "${flags[@]}" -O Mac/*.swift -o "$app/Contents/MacOS/PlaylistBridge"
xcrun swiftc "${flags[@]}" tools/AppIcon.swift -o "$build/AppIcon"
tools/sign.sh "$build/AppIcon"
"$build/AppIcon" "$build/AppIcon.iconset"
iconutil --convert icns "$build/AppIcon.iconset" --output "$app/Contents/Resources/AppIcon.icns"
plutil -lint Mac/Info.plist
cp Mac/Info.plist "$app/Contents/Info.plist"
tools/sign.sh "$app"
codesign --verify --deep --strict "$app"
ditto --norsrc --noextattr "$app" "$build/歌单桥.app"
codesign --verify --deep --strict "$build/歌单桥.app"
echo "$build/歌单桥.app"
