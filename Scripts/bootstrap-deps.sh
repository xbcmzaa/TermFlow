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

# FreeRDP 运行时准备：Package.swift 的 TermFlowFreeRDP target 通过 .unsafeFlags
# 链接 Vendor/FreeRDP/lib/ 下 3 个核心 dylib。干净 clone 后该目录不存在，
# 若不准备，swift build 会因链接路径缺失而失败。已存在则跳过，不改变现有环境。
FREERDP_LIBDIR="$ROOT/Vendor/FreeRDP/lib"
if [ ! -f "$FREERDP_LIBDIR/libfreerdp3.3.dylib" ] || \
   [ ! -f "$FREERDP_LIBDIR/libfreerdp-client3.3.dylib" ] || \
   [ ! -f "$FREERDP_LIBDIR/libwinpr3.3.dylib" ]; then
    echo "检测到 FreeRDP 运行时缺失，开始准备（需要 Homebrew）..."
    python3 "$ROOT/Scripts/prepare-freerdp.py"
fi

# 校验：缺失任一核心库即中止并给出修复方法，不静默跳过。
for lib in libfreerdp3.3 libfreerdp-client3.3 libwinpr3.3; do
    if [ ! -f "$FREERDP_LIBDIR/${lib}.dylib" ]; then
        echo "错误：FreeRDP 依赖准备失败，缺少 ${lib}.dylib" >&2
        echo "修复方法：确认已安装 Homebrew，然后执行 python3 Scripts/prepare-freerdp.py" >&2
        exit 1
    fi
done
echo "FreeRDP 运行时校验通过。"
