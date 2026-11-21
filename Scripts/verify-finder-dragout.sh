#!/usr/bin/env bash
# P8-F Finder 拖出验收：源树 ↔ Finder 落点逐项比对
#
# 用途：真机拖动结束后，用一条命令给出「交付是否完整」的客观结论，
#       而不是靠肉眼看 Finder 里多了几个文件。
#
# 用法：
#   scripts/verify-finder-dragout.sh --src /远端/目录 [--ssh user@host] --dst ~/Desktop/落点
#   scripts/verify-finder-dragout.sh --src /本地/目录 --dst ~/Desktop/落点
#
# 判定：相对路径集合一致、目录（含空目录）齐全、每个文件大小与 SHA-256 一致、
#       落点无 .termflow-part-* / .termflow-drag-* 残片。
# 退出码：0 = 完全一致；1 = 有差异（逐项列出）；2 = 参数错误。

set -uo pipefail

SRC=""
SSH_HOST=""
DST=""
SKIP_HASH=0

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --src)    SRC="$2"; shift 2 ;;
    --ssh)    SSH_HOST="$2"; shift 2 ;;
    --dst)    DST="$2"; shift 2 ;;
    --no-hash) SKIP_HASH=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage; exit 2 ;;
  esac
done

if [ -z "$SRC" ] || [ -z "$DST" ]; then
  usage
  exit 2
fi
if [ ! -d "$DST" ]; then
  echo "落点目录不存在：$DST" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/p8f-verify.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# —— 远/近端统一的清单格式：<类型>\t<相对路径>\t<大小>\t<sha256> ——
# 目录没有大小与 hash，用 - 占位；路径不转义（含制表符/换行的文件名会被跳过并提示）。

collect_local() {
  local root="$1" out="$2"
  ( cd "$root" || exit 1
    find . -mindepth 1 \( -name '.DS_Store' -o -name '.localized' \) -prune -o -type d -print0 \
      | while IFS= read -r -d '' p; do printf 'D\t%s\t-\t-\n' "${p#./}"; done
    find . -mindepth 1 \( -name '.DS_Store' -o -name '.localized' \) -prune -o -type f -print0 \
      | while IFS= read -r -d '' p; do
          local rel="${p#./}" size
          size=$(stat -f '%z' "$p" 2>/dev/null || echo 0)
          if [ "$SKIP_HASH" = "1" ]; then
            printf 'F\t%s\t%s\t-\n' "$rel" "$size"
          else
            printf 'F\t%s\t%s\t%s\n' "$rel" "$size" "$(shasum -a 256 "$p" | cut -d' ' -f1)"
          fi
        done
  ) | LC_ALL=C sort > "$out"
}

collect_remote() {
  local host="$1" root="$2" out="$3"
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "ROOT='$root' SKIP_HASH='$SKIP_HASH' sh -s" > "$out" <<'REMOTE'
set -u
cd "$ROOT" || { echo "无法进入远端目录：$ROOT" >&2; exit 1; }
hashcmd=""
if [ "$SKIP_HASH" != "1" ]; then
  if command -v shasum >/dev/null 2>&1; then hashcmd="shasum -a 256"
  elif command -v sha256sum >/dev/null 2>&1; then hashcmd="sha256sum"
  else echo "远端缺少 shasum/sha256sum，改用 --no-hash" >&2; exit 3; fi
fi
find . -mindepth 1 \( -name '.DS_Store' -o -name '.localized' \) -prune -o -type d -print \
  | while IFS= read -r p; do printf 'D\t%s\t-\t-\n' "${p#./}"; done
find . -mindepth 1 \( -name '.DS_Store' -o -name '.localized' \) -prune -o -type f -print \
  | while IFS= read -r p; do
      rel="${p#./}"
      size=$(wc -c < "$p" 2>/dev/null | tr -d ' ')
      if [ -n "$hashcmd" ]; then
        h=$($hashcmd "$p" | cut -d' ' -f1)
      else
        h="-"
      fi
      printf 'F\t%s\t%s\t%s\n' "$rel" "$size" "$h"
    done
REMOTE
  LC_ALL=C sort "$out" -o "$out"
}

echo "## P8-F Finder 拖出比对"
echo
if [ -n "$SSH_HOST" ]; then
  echo "- 源：\`$SSH_HOST:$SRC\`"
else
  echo "- 源：\`$SRC\`"
fi
echo "- 落点：\`$DST\`"
echo

if [ -n "$SSH_HOST" ]; then
  if ! collect_remote "$SSH_HOST" "$SRC" "$WORK/src.txt"; then
    echo "远端清单采集失败（检查 ssh 免密与路径）" >&2
    exit 2
  fi
else
  if [ ! -d "$SRC" ]; then echo "源目录不存在：$SRC" >&2; exit 2; fi
  collect_local "$SRC" "$WORK/src.txt"
fi
collect_local "$DST" "$WORK/dst.txt"

src_dirs=$(grep -c '^D' "$WORK/src.txt" || true)
src_files=$(grep -c '^F' "$WORK/src.txt" || true)
dst_dirs=$(grep -c '^D' "$WORK/dst.txt" || true)
dst_files=$(grep -c '^F' "$WORK/dst.txt" || true)

echo "| 项 | 源 | 落点 |"
echo "|---|---|---|"
echo "| 目录 | $src_dirs | $dst_dirs |"
echo "| 文件 | $src_files | $dst_files |"
echo

# 相对路径集合比对（类型也参与：同名但一个是文件一个是目录也算差异）
cut -f1-2 "$WORK/src.txt" > "$WORK/src.paths"
cut -f1-2 "$WORK/dst.txt" > "$WORK/dst.paths"

missing=$(LC_ALL=C comm -23 "$WORK/src.paths" "$WORK/dst.paths" || true)
extra=$(LC_ALL=C comm -13 "$WORK/src.paths" "$WORK/dst.paths" || true)

# 同名同类型但内容/大小不一致
mismatch=""
if [ "$SKIP_HASH" != "1" ]; then
  mismatch=$(awk -F'\t' '
    FNR==NR { if ($1=="F") { size[$2]=$3; hash[$2]=$4 } ; next }
    $1=="F" && ($2 in size) {
      if (size[$2]!=$3 || hash[$2]!=$4) {
        printf "%s\t源:%sB/%s\t落点:%sB/%s\n", $2, size[$2], substr(hash[$2],1,12), $3, substr($4,1,12)
      }
    }
  ' "$WORK/src.txt" "$WORK/dst.txt")
fi

status=0
if [ -n "$missing" ]; then
  echo "### 缺失（源有、落点没有）"
  echo '```'
  echo "$missing"
  echo '```'
  status=1
fi
if [ -n "$extra" ]; then
  echo "### 多出（落点有、源没有）"
  echo '```'
  echo "$extra"
  echo '```'
  status=1
fi
if [ -n "$mismatch" ]; then
  echo "### 内容不一致（相对路径 / 源 / 落点）"
  echo '```'
  echo "$mismatch"
  echo '```'
  status=1
fi

# 落点残片：拖出过程不应把中间态文件留在 Finder 目录里
residue=$(find "$DST" -name '*.termflow-part-*' -o -name '.termflow-drag-*' 2>/dev/null || true)
if [ -n "$residue" ]; then
  echo "### 落点残留临时文件"
  echo '```'
  echo "$residue"
  echo '```'
  status=1
fi

# 应用暂存：正常交付后 drag-out 下不应新增容器
STAGING="$HOME/Library/Caches/TermFlow/drag-out"
staging_count=$(ls -1 "$STAGING" 2>/dev/null | wc -l | tr -d ' ')

echo "### 应用暂存"
echo "- \`$STAGING\` 现有容器数：${staging_count}（正常交付后应为 0；>0 说明有未清理的暂存）"
echo

if [ "$status" = "0" ]; then
  echo "**结论：一致 —— 目录结构、空目录、文件名、大小与 SHA-256 全部匹配。**"
else
  echo "**结论：不一致 —— 见上方差异项。**"
fi
exit "$status"
