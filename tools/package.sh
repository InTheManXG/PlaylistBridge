#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# 以应用声明的版本号为准，避免把旧构建放进新版本安装包。
build="${BUILD_DIR:-.build}"
app="$build/歌单桥.app"
version="$(plutil -extract CFBundleShortVersionString raw -o - Mac/Info.plist)"
if ! [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "Info.plist 需要三段数字的稳定版本号。" >&2
    exit 1
fi
if [[ ! -d "$app" || "$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")" != "$version" ]]; then
    echo "请先运行 tools/build.sh 构建当前版本。" >&2
    exit 1
fi
verify_app() {
    codesign --verify --deep --strict "$1"
    [[ "$(lipo -archs "$1/Contents/MacOS/PlaylistBridge")" == "arm64" ]] || {
        echo "应用程序的架构与安装包名称不符。" >&2
        return 1
    }
}
verify_app "$app"

filename="PlaylistBridge-${version}-arm64.dmg"
stage="$(mktemp -d "${TMPDIR:-/tmp}/PlaylistBridgePackage.XXXXXXXX")"
mount="$stage/volume"
mounted=false
cleanup_package() {
    # 卸载失败时保留挂载点，绝不在仍挂载的卷上做递归清理。
    if [[ "$mounted" == "true" ]]; then
        hdiutil detach "$mount" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup_package EXIT
mkdir "$stage/content" "$mount"
ditto --norsrc --noextattr "$app" "$stage/content/歌单桥.app"
ln -s /Applications "$stage/content/Applications"

# 用独立暂存目录制作只读压缩镜像，避免将构建缓存或开发者机器上的其他文件打入包内。
hdiutil create -volname "歌单桥 $version" -fs HFS+ -format UDZO -srcfolder "$stage/content" "$stage/$filename"
hdiutil verify "$stage/$filename"
hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$stage/$filename"
mounted=true
verify_app "$mount/歌单桥.app"
[[ "$(readlink "$mount/Applications")" == /Applications ]]
hdiutil detach "$mount"
mounted=false

# 校验清单中只保存文件名，让下载到任意目录的用户都能在本地复核。
(
    cd "$stage"
    shasum -a 256 "$filename" > "$filename.sha256"
    shasum -a 256 -c "$filename.sha256"
)
mv "$stage/$filename" "$stage/$filename.sha256" "$build/"
printf '%s\n' "$build/$filename" "$build/$filename.sha256"
