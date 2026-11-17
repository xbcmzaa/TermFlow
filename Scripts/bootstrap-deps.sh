#!/bin/bash
# TermFlow 依赖解析（GitHub 直连不通时走镜像）
# 用法: Scripts/bootstrap-deps.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CFG="$ROOT/.temp/git-mirror.gitconfig"
mkdir -p "$ROOT/.temp"
if ! git config --global --get url.https://github.com/.insteadof >/dev/null 2>&1; then
    printf '[url "https://gh-proxy.com/https://github.com/"]\n\tinsteadOf = https://github.com/\n' > "$CFG"
    export GIT_CONFIG_GLOBAL="$CFG"
fi
swift package resolve
echo "依赖解析完成。"
