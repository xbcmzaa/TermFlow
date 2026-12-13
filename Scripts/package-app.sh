#!/bin/bash
# TermFlow 打包：swift build → 组 .app（临时）→ ad-hoc 签名 → 生成 drag-to-Applications DMG
# 用法: Scripts/package-app.sh [release|debug] [all|arm64|x86_64]
# 默认产物: build/TermFlow-<版本>-macOS-arm64.dmg 与 ...-x86_64.dmg；独立 .app 不再作为交付物
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT/build"
mkdir -p "$BUILD_DIR"

# 构建号：每次出包自增（写 build/.build-number，不入库），避免新旧包无法区分。
# 版本号（CFBundleShortVersionString）保持不变，只递增 CFBundleVersion。
BUILD_NUMBER_FILE="$BUILD_DIR/.build-number"
PREV_BUILD="$(cat "$BUILD_NUMBER_FILE" 2>/dev/null || true)"
case "$PREV_BUILD" in ''|*[!0-9]*) PREV_BUILD=232 ;; esac
BUILD_NUMBER=$((PREV_BUILD + 1))
printf '%s\n' "$BUILD_NUMBER" > "$BUILD_NUMBER_FILE"
echo "构建号：${BUILD_NUMBER}（上一包：${PREV_BUILD}）"
# 旧版独立 .app 不再交付；清理历史产物，避免被误当作安装包分发
rm -rf "$BUILD_DIR/TermFlow.app"

# TF-PUBLIC-SOURCE-02：默认使用官方 GitHub 直连；仅在用户显式设置
# TERMFLOW_GIT_MIRROR 时复用 .temp/git-mirror.gitconfig，不强制第三方代理。
if [ -n "${TERMFLOW_GIT_MIRROR:-}" ] && [ -f "$ROOT/.temp/git-mirror.gitconfig" ] \
   && ! git config --global --get url.https://github.com/.insteadof >/dev/null 2>&1; then
    export GIT_CONFIG_GLOBAL="$ROOT/.temp/git-mirror.gitconfig"
fi

# 当前环境 SwiftPM 的 manifest 沙盒无法嵌套启动（sandbox-exec: Operation not
# permitted），显式关闭 SwiftPM 自身沙盒；代码签名/ad-hoc 仍由下方 codesign 完成。
#
# 交付策略：Apple Silicon 与 Intel 各出一个独立安装包（默认两个都出）。
# 第二个参数可限定单个架构：all（默认）| arm64 | x86_64。
ARCH_SELECTION="${2:-all}"
ARCHES=()
case "$ARCH_SELECTION" in
    all) ARCHES=(arm64 x86_64) ;;
    arm64|x86_64) ARCHES=("$ARCH_SELECTION") ;;
    *) echo "用法: Scripts/package-app.sh [release|debug] [all|arm64|x86_64]" >&2; exit 64 ;;
esac

package_arch() {
local arch="$1"
echo "====> 构建架构：$arch"
swift build --disable-sandbox -c "$CONFIG" --product TermFlow --arch "$arch"
BIN="$(swift build --disable-sandbox -c "$CONFIG" --show-bin-path --arch "$arch")/TermFlow"
LIBDIR="$(swift build --disable-sandbox -c "$CONFIG" --show-bin-path --arch "$arch")"

# .app 只在临时目录中组装，用于生成 DMG；不再落到 build/ 作为独立交付物
STAGE="$BUILD_DIR/.dmg-stage-$arch"
rm -rf "$STAGE"
APP="$STAGE/TermFlow.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# v0.11.0：可执行文件统一名 TermFlow（v0.28.90 起 Swift 模块/产品名同步为 TermFlow）
cp "$BIN" "$APP/Contents/MacOS/TermFlow"
chmod +x "$APP/Contents/MacOS/TermFlow"

# v0.27.1：SPM 资源 bundle 必须随包分发（Bundle.module 在 release .app 内只查 main bundle，
# 缺失会在首次访问时 fatalError——v0.27.0 点击连接即崩的根因：命令知识库 CommandSpecs）
for bundle in "$LIBDIR"/*.bundle; do
    [ -d "$bundle" ] || continue
    cp -R "$bundle" "$APP/Contents/Resources/"
done

# v0.26.0：RoyalVNCKit 以动态库形式提供（SPM .dynamic product），须随包分发并补 rpath
mkdir -p "$APP/Contents/Frameworks"
# TF-RDP-IRONRDP-INTEGRATION-03：IronRDP 协议核心为独立 dylib，
# 缺失即打包失败，禁止产出“没有 IronRDP 却仍可启动”的包。
IRON_RDP_LIB="$ROOT/Rust/termflow-rdp/build/libtermflow_rdp.dylib"
if [ ! -f "$IRON_RDP_LIB" ]; then
    echo "错误：缺少 IronRDP 动态库 $IRON_RDP_LIB" >&2
    echo "修复方法：先执行 Scripts/build-ironrdp.sh release" >&2
    exit 1
fi
for dylib in "$LIBDIR"/libRoyalVNCKit.dylib "$IRON_RDP_LIB"; do
    [ -f "$dylib" ] || continue
    name="$(basename "$dylib")"
    # 单架构包只带本架构切片：通用 dylib 用 lipo 瘦身，避免体积翻倍
    if [[ "$(lipo -info "$dylib" 2>&1)" == Non-fat* ]]; then
        cp "$dylib" "$APP/Contents/Frameworks/$name"
    else
        lipo -thin "$arch" "$dylib" -output "$APP/Contents/Frameworks/$name"
    fi
    install_name_tool -id "@rpath/$name" "$APP/Contents/Frameworks/$name"
done
if ! otool -l "$APP/Contents/MacOS/TermFlow" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/TermFlow"
fi

# 分发体积：release 产物默认保留完整的本地符号表（TermFlow 的 __LINKEDIT 约 40MB），
# 这些符号仅用于源码级调试，对运行与崩溃符号化（dSYM 另行保存）无影响。
# 统一剥离本地符号（strip -x 保留外部/动态符号），显著缩小安装包。
strip -x "$APP/Contents/MacOS/TermFlow"
for dylib in "$APP/Contents/Frameworks/"*.dylib; do
    [ -f "$dylib" ] || continue
    strip -x "$dylib"
done

# 交付前架构校验：主程序与随包 dylib 必须只包含本包对应的架构，
# 防止把错误架构的产物发给用户。
for binary in "$APP/Contents/MacOS/TermFlow" "$APP/Contents/Frameworks/"*.dylib; do
    [ -f "$binary" ] || continue
    archs="$(lipo -archs "$binary" 2>&1)"
    if [[ "$archs" != "$arch" ]]; then
        echo "错误：$binary 架构为「$archs」，期望「$arch」" >&2
        exit 1
    fi
done

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>TermFlow</string>
	<key>CFBundleDisplayName</key>
	<string>TermFlow</string>
	<key>CFBundleIdentifier</key>
	<string>com.termflow.mac</string>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleLocalizations</key>
	<array>
		<string>zh-Hans</string>
		<string>en</string>
	</array>
	<key>CFBundleAllowMixedLocalizations</key>
	<true/>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleExecutable</key>
	<string>TermFlow</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleVersion</key>
	<string>305</string>
	<key>CFBundleShortVersionString</key>
	<string>0.41.1</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSLocalNetworkUsageDescription</key>
	<string>TermFlow 需要连接你指定的服务器地址（SSH 终端/SFTP/监控采集均基于 SSH 通道）。</string>
	<key>UTExportedTypeDeclarations</key>
	<array>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>com.termflow.remote-entry</string>
			<key>UTTypeDescription</key>
			<string>TermFlow Remote Entry</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.data</string>
			</array>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>com.termflow.theme</string>
			<key>UTTypeDescription</key>
			<string>TermFlow Theme</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.json</string>
			</array>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>termflowtheme</string>
				</array>
				<key>public.mime-type</key>
				<string>application/vnd.termflow.theme+json</string>
			</dict>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>com.termflow.itermcolors</string>
			<key>UTTypeDescription</key>
			<string>iTerm2 Color Preset</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.xml</string>
				<string>public.data</string>
			</array>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>itermcolors</string>
				</array>
				<key>public.mime-type</key>
				<string>application/xml</string>
			</dict>
		</dict>
	</array>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
</dict>
</plist>
EOF
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist" >/dev/null

# v0.28.6：应用图标（Scripts/AppIcon.png = 1024 透明角源图；用系统自带
# sips+iconutil 生成 icns，无额外依赖）。品牌：深炭底 + ">_" 提示符 + TermFlow 字标
ICONSET="$ROOT/.temp/icon-work/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for spec in "16 16" "32 16x16@2x" "32 32" "64 32x32@2x" "128 128" "256 128x128@2x" "256 256" "512 256x256@2x" "512 512" "1024 512x512@2x"; do
	size="${spec%% *}"; name="${spec##* }"
	sips -z "$size" "$size" "$ROOT/Scripts/AppIcon.png" --out "$ICONSET/icon_${name}.png" >/dev/null
done
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" "$ICONSET"

# v0.23.0：中文界面资源占位（声明 zh-Hans 本地化，系统菜单/对话框随之汉化）
mkdir -p "$APP/Contents/Resources/zh-Hans.lproj"
# v0.23.0：第三方许可证全文随包分发（设置 › 关于 › 查看完整许可证文本）
if [ -f "$ROOT/THIRD_PARTY_NOTICES.md" ]; then
    cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
fi

# TF-PUBLIC-SOURCE-02：随包附带自有许可证、商业授权说明、NOTICE 与第三方许可证全文目录（如存在）
for f in LICENSE COMMERCIAL-LICENSING.md NOTICE; do
    if [ -f "$ROOT/$f" ]; then
        cp "$ROOT/$f" "$APP/Contents/Resources/$f"
    fi
done
if [ -d "$ROOT/THIRD_PARTY_LICENSES" ]; then
    cp -R "$ROOT/THIRD_PARTY_LICENSES" "$APP/Contents/Resources/THIRD_PARTY_LICENSES"
fi

# TF-PUBLIC-SOURCE-02：生成随包依赖清单，作为分发审计证据（不改变链接关系）
DEPS_MANIFEST="$APP/Contents/Resources/BUILD_DEPENDENCIES.txt"
{
    echo "# TermFlow build dependencies"
    echo "# generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "# git HEAD: $(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo
    echo "## Swift packages (Package.resolved)"
    if [ -f "$ROOT/Package.resolved" ]; then
        python3 - "$ROOT/Package.resolved" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
for pin in data.get("pins", []):
    state = pin.get("state", {})
    version = state.get("version") or ("branch:" + str(state.get("branch")))
    print(f"{pin.get('identity')} {version} {state.get('revision', '')}")
PY
    fi
} > "$DEPS_MANIFEST"

codesign --force --deep -s - "$APP" >/dev/null 2>&1

# v0.27.1：分发完整性校验——知识库资源随包（缺失会让 release 首次点击连接即崩）。
# 两种构建后端的 bundle 内部结构不同：Xcode 后端扁平（Contents/Resources/core.json），
# SPM 原生后端带子目录（Contents/Resources/CommandSpecs/core.json）；Repository 的
# url(forResource:) 不带子目录，两者皆可定位，校验同样兼容。
PKG_RESOURCES="$APP/Contents/Resources/TermFlow_TermFlow.bundle/Contents/Resources"
if [ ! -f "$PKG_RESOURCES/CommandSpecs/core.json" ] && [ ! -f "$PKG_RESOURCES/core.json" ]; then
    echo "❌ 校验失败：缺少 SPM 资源 bundle（TermFlow_TermFlow.bundle），禁止分发"
    exit 1
fi
# 交付物统一为 DMG：根目录放 TermFlow.app + Applications 软链，打开后直接拖入即可覆盖安装
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$BUILD_DIR/TermFlow-${VERSION:-0.0.0}-macOS-${arch}.dmg"
cat > "$STAGE/INSTALL.txt" <<INSTALLTXT
TermFlow ${VERSION}（build ${BUILD_NUMBER}，${arch}）

首次打开
1. 把 TermFlow.app 拖入 Applications，可覆盖旧版本。
2. 本构建为 ad-hoc 签名、未通过 Apple 公证，Gatekeeper 会拦截首次启动：
   - 在「应用程序」中右键 TermFlow →「打开」，在确认框里再点「打开」；
   - 若提示「已损坏」或仍被拦截，在终端执行：
     xattr -dr com.apple.quarantine /Applications/TermFlow.app
3. 覆盖安装同样会被拦截：隔离标记来自本次下载的 DMG，与本机旧版本无关。

校验下载文件
shasum -a 256 TermFlow-${VERSION}-macOS-${arch}.dmg
与发布页（Releases / 官网下载页）公布的 SHA-256 比对。

版本 ${VERSION}（build ${BUILD_NUMBER}）
INSTALLTXT
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "TermFlow" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "✅ 打包完成（${arch}）: $DMG"
echo "   打开 DMG，将 TermFlow.app 拖入 Applications 即可覆盖安装"
}

for arch in "${ARCHES[@]}"; do
    package_arch "$arch"
done
echo "更新日志：请在 CHANGELOG.md 增加「build ${BUILD_NUMBER}」条目，记录本包的实际改动"
