#!/bin/bash
set -euo pipefail

# 仅 GitHub Actions 允许临时签名。即使显式传入 "-"，本机也必须验证开发证书。
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    identity="-"
else
    available="$(security find-identity -v -p codesigning | awk '/"Apple Development:/{print $2}')"
    identity="${SIGN_IDENTITY:-$available}"
    if ! [[ "$identity" =~ ^[a-fA-F0-9]{40}$ ]] || ! grep -Fixq "$identity" <<< "$available"; then
        echo "需要有效的 Apple Development 证书，多个身份时请设置 SIGN_IDENTITY 为对应证书指纹。" >&2
        exit 1
    fi
fi
codesign --force --timestamp=none --sign "$identity" "$1"
codesign --verify --strict "$1"
