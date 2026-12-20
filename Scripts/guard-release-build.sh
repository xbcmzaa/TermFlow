#!/bin/bash
# TermFlow Release 构建门禁（B4 引入）
#
# 背景：B4 视觉核对通道把 `TerminalSettings.debugAppearanceOverride` 放在
# `#if DEBUG` 里，而 `colorScheme` 无条件引用它 —— **Debug 构建通过、Release 构建失败**。
# 任务书原先只要求「Debug 构建」验收，这条缺陷正是从那个缺口漏出来的。
#
# 本门禁强制 Release 也能编译通过，防止「本地 Debug 绿 → 发版炸」再次发生。
# 用法: Scripts/guard-release-build.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "▸ Release 构建门禁（swift build -c release）"
set +e
swift build --disable-sandbox -c release --product TermFlow > /tmp/termflow-release-build.log 2>&1
BUILD_STATUS=$?
set -e
if [ "$BUILD_STATUS" -eq 0 ] && grep -qE "Build (of product 'TermFlow' )?complete!" /tmp/termflow-release-build.log; then
    echo "✅ Release 构建通过"
else
    echo "❌ Release 构建失败，详见 /tmp/termflow-release-build.log"
    grep -E "error:" /tmp/termflow-release-build.log | head -20 || true
    tail -n 30 /tmp/termflow-release-build.log
    exit 1
fi
