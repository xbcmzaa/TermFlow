#!/bin/bash
# TermFlow 依赖解析（GitHub 直连不通时走镜像）
# 用法: Scripts/bootstrap-deps.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# TF-PUBLIC-SOURCE-02：默认使用官方 GitHub 直连，不强制第三方代理。
# 如所在网络确需镜像，请显式设置 TERMFLOW_GIT_MIRROR，例如：
#   TERMFLOW_GIT_MIRROR="https://gh-proxy.com/https://github.com/" Scripts/bootstrap-deps.sh
if [ -n "${TERMFLOW_GIT_MIRROR:-}" ]; then
    CFG="$ROOT/.temp/git-mirror.gitconfig"
    mkdir -p "$ROOT/.temp"
    if ! git config --global --get url.https://github.com/.insteadof >/dev/null 2>&1; then
        printf '[url "%s"]\n\tinsteadOf = https://github.com/\n' "$TERMFLOW_GIT_MIRROR" > "$CFG"
        export GIT_CONFIG_GLOBAL="$CFG"
        echo "已启用用户指定的 Git 镜像：$TERMFLOW_GIT_MIRROR"
    fi
fi
# 本环境 SwiftPM manifest 沙盒无法嵌套启动（sandbox-exec: Operation not
# permitted），与 package-app.sh 一致显式关闭 SwiftPM 自身沙盒。
swift package resolve --disable-sandbox
echo "Swift 依赖解析完成。"
