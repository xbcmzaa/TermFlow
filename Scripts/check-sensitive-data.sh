#!/usr/bin/env bash
# 敏感数据检查：gitleaks（密钥/令牌/个人家目录路径等）+ 禁止入库的敏感文件名。
#
# 用法：
#   Scripts/check-sensitive-data.sh                  # 扫描完整历史与已跟踪文件名（本地）
#   Scripts/check-sensitive-data.sh <base> <head>    # 只扫描指定提交范围（CI PR 门禁）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v gitleaks >/dev/null 2>&1; then
  echo "❌ 缺少 gitleaks；请先安装：brew install gitleaks" >&2
  exit 69
fi

if [[ $# -ge 2 ]]; then
  RANGE="$1..$2"
else
  RANGE=""
fi

if [[ -n "$RANGE" ]]; then
  echo "▸ gitleaks 扫描提交范围 $RANGE"
  gitleaks git . --config .gitleaks.toml --redact --no-banner --exit-code 1 --log-opts="$RANGE"
  CHANGED="$(git diff --name-only --diff-filter=ACMR "$RANGE")"
else
  echo "▸ gitleaks 扫描完整提交历史"
  gitleaks git . --config .gitleaks.toml --redact --no-banner --exit-code 1
  CHANGED="$(git ls-files)"
fi

echo "▸ 检查敏感文件名"
FORBIDDEN='(^|/)\.env($|\.)|(^|/)id_(rsa|dsa|ecdsa|ed25519)$|\.(pem|key|p12|pfx|p8|mobileprovision|jks|keystore)$'
BAD=0
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  case "$f" in
    *.env.example|*.env.sample|*.env.template) continue ;;
  esac
  if [[ "$f" =~ $FORBIDDEN ]]; then
    echo "❌ 禁止入库的敏感文件: $f" >&2
    BAD=1
  fi
done <<<"$CHANGED"

if [[ "$BAD" -ne 0 ]]; then
  exit 1
fi

echo "✅ 敏感数据检查通过"
