#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
build="${BUILD_DIR:-.build}"
mkdir -p "$build"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcrun swiftc -swift-version 5 -module-cache-path "$build/cache" -target arm64-apple-macos14 -Xlinker -no_adhoc_codesign \
    -parse-as-library Mac/LocalNet.swift Mac/LocalApple.swift Mac/Updates.swift Mac/Models.swift Mac/Accounts.swift Mac/Source.swift Mac/Matcher.swift Mac/Sync.swift Mac/Workspace.swift Mac/MainView.swift Mac/ReviewView.swift NativeTests/*.swift -o "$build/Checks"
tools/sign.sh "$build/Checks"
"$build/Checks" "$@"
