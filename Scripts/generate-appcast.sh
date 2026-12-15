#!/bin/bash
# TF-AUTO-UPDATE-01：用 Sparkle 官方工具生成/刷新 Appcast（EdDSA 签名）
#
# 输入：build/updates/TermFlow-<版本>-macOS-<arch>.zip 与同名 .md 更新说明
# 输出：build/updates/appcast.xml（Sparkle 2 RSS，含 sparkle:edSignature / length）
#
# 私钥只存在于开发者登录 Keychain（account = com.termflow.mac），
# 本脚本不读取、不打印、不落盘私钥；CI 中由临时 Keychain 注入后再调用。
#
# 用法：Scripts/generate-appcast.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UPDATES_DIR="${SPARKLE_UPDATES_DIR:-$ROOT/build/updates}"
SPARKLE_ACCOUNT="${SPARKLE_KEY_ACCOUNT:-com.termflow.mac}"
SPARKLE_DOWNLOAD_PREFIX="${SPARKLE_DOWNLOAD_URL_PREFIX:-https://github.com/xbcmzaa/TermFlow/releases/latest/download/}"
PROJECT_URL="https://github.com/xbcmzaa/TermFlow"

TOOLS_DIR="$ROOT/.build/artifacts/sparkle/Sparkle/bin"
GENERATE_APPCAST="$TOOLS_DIR/generate_appcast"
GENERATE_KEYS="$TOOLS_DIR/generate_keys"

if [ ! -x "$GENERATE_APPCAST" ] || [ ! -x "$GENERATE_KEYS" ]; then
    echo "错误：缺少 Sparkle 官方工具（$TOOLS_DIR）" >&2
    echo "修复方法：在仓库根目录执行 swift package resolve 后再构建一次" >&2
    exit 1
fi

if [ ! -d "$UPDATES_DIR" ] || ! ls "$UPDATES_DIR"/*.zip >/dev/null 2>&1; then
    echo "错误：$UPDATES_DIR 中没有更新 ZIP；请先执行 Scripts/package-app.sh release all" >&2
    exit 1
fi

# 公钥一致性检查：签名私钥对应的公钥必须与包内 SUPublicEDKey 完全一致，
# 否则签出的 Appcast 会被所有已安装版本拒绝。
# 本机开发：私钥在 Keychain（--account）；CI：用 --ed-key-file 从临时文件读取，
# 此时通过 SPARKLE_EXPECTED_PUBLIC_KEY 传入已知公钥做校验，避免触碰 Keychain。
SIGN_ARGS=()
if [ -n "${SPARKLE_ED_KEY_FILE:-}" ]; then
    if [ ! -f "$SPARKLE_ED_KEY_FILE" ]; then
        echo "错误：SPARKLE_ED_KEY_FILE 不存在" >&2
        exit 1
    fi
    PUBLIC_KEY="${SPARKLE_EXPECTED_PUBLIC_KEY:-}"
    SIGN_ARGS=(--ed-key-file "$SPARKLE_ED_KEY_FILE")
else
    PUBLIC_KEY="$("$GENERATE_KEYS" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null | tr -d '[:space:]')"
    SIGN_ARGS=(--account "$SPARKLE_ACCOUNT")
fi
if [ -z "$PUBLIC_KEY" ]; then
    echo "错误：Keychain 中找不到 EdDSA 私钥（account: ${SPARKLE_ACCOUNT}）" >&2
    echo "修复方法：见 docs/audit/TF_AUTO_UPDATE_01_KEY_MANAGEMENT.md" >&2
    exit 1
fi

APP_PLIST=""
for candidate in "$ROOT"/build/.app-*/Contents/Info.plist "$ROOT"/build/.app-*/TermFlow.app/Contents/Info.plist; do
    [ -f "$candidate" ] && APP_PLIST="$candidate" && break
done
if [ -n "$APP_PLIST" ]; then
    PLIST_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP_PLIST" 2>/dev/null || true)"
    if [ "$PLIST_KEY" != "$PUBLIC_KEY" ]; then
        echo "错误：包内 SUPublicEDKey 与 Keychain 公钥不一致" >&2
        echo "  Info.plist: $PLIST_KEY" >&2
        echo "  Keychain  : $PUBLIC_KEY" >&2
        exit 1
    fi
fi

echo "▸ 生成 Appcast（account: ${SPARKLE_ACCOUNT}）"
"$GENERATE_APPCAST" \
    "${SIGN_ARGS[@]}" \
    --download-url-prefix "$SPARKLE_DOWNLOAD_PREFIX" \
    --link "$PROJECT_URL" \
    --embed-release-notes \
    --maximum-deltas 0 \
    -o "$UPDATES_DIR/appcast.xml" \
    "$UPDATES_DIR"

APPCAST="$UPDATES_DIR/appcast.xml"
if [ ! -f "$APPCAST" ]; then
    echo "错误：Appcast 未生成" >&2
    exit 1
fi

# 结构校验：版本、构建号、下载地址、长度、EdDSA 签名缺一不可
# 注意：Sparkle 生成的 Appcast 根节点不带默认命名空间（只有 sparkle 前缀），
# 因此 channel/item 必须按无命名空间路径查找。
python3 - "$APPCAST" <<'PY'
import sys
import xml.etree.ElementTree as ET

path = sys.argv[1]
tree = ET.parse(path)
root = tree.getroot()
ns = {
    "sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle",
}
items = root.findall("./channel/item")
if not items:
    raise SystemExit("Appcast 校验失败：没有 item")
for index, item in enumerate(items, start=1):
    version = item.findtext("sparkle:version", default="", namespaces=ns)
    short = item.findtext("sparkle:shortVersionString", default="", namespaces=ns)
    enclosure = item.find("enclosure")
    if not version:
        raise SystemExit(f"Appcast 校验失败：第 {index} 个 item 缺少 sparkle:version")
    if enclosure is None:
        raise SystemExit(f"Appcast 校验失败：第 {index} 个 item 缺少 enclosure")
    url = enclosure.get("url", "")
    length = enclosure.get("length", "")
    signature = enclosure.get("{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature", "")
    if not url.startswith("https://"):
        raise SystemExit(f"Appcast 校验失败：enclosure URL 非 HTTPS（{url}）")
    if not length.isdigit():
        raise SystemExit(f"Appcast 校验失败：enclosure 缺少合法 length")
    if not signature:
        raise SystemExit(f"Appcast 校验失败：enclosure 缺少 EdDSA 签名")
    print(f"  item {index}: version={version} short={short or '-'} length={length}")
print("✅ Appcast 结构校验通过")
PY

echo "✅ Appcast: $APPCAST"
echo "   发布时需把 Appcast 内的 ZIP（及 appcast.xml 自身）上传到同一个 GitHub Release，"
echo "   并把 appcast.xml 作为 Release 资产命名为 appcast.xml（latest/download 才能命中）。"
