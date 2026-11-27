#!/bin/bash
# TermFlow 打包：swift build → 组 .app（临时）→ ad-hoc 签名 → 生成 drag-to-Applications DMG
# 用法: Scripts/package-app.sh [release|debug]
# 默认产物: build/TermFlow-<版本>-macOS.dmg；独立 .app 不再作为交付物
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT/build"
mkdir -p "$BUILD_DIR"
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
swift build --disable-sandbox -c "$CONFIG" --product TermFlow
BIN="$(swift build --disable-sandbox -c "$CONFIG" --show-bin-path)/TermFlow"
LIBDIR="$(swift build --disable-sandbox -c "$CONFIG" --show-bin-path)"

# .app 只在临时目录中组装，用于生成 DMG；不再落到 build/ 作为独立交付物
STAGE="$BUILD_DIR/.dmg-stage"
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
for dylib in "$LIBDIR"/libRoyalVNCKit.dylib; do
    [ -f "$dylib" ] || continue
    cp "$dylib" "$APP/Contents/Frameworks/"
    install_name_tool -id "@rpath/$(basename "$dylib")" "$APP/Contents/Frameworks/$(basename "$dylib")"
done
if ! otool -l "$APP/Contents/MacOS/TermFlow" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/TermFlow"
fi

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
	<string>232</string>
	<key>CFBundleShortVersionString</key>
	<string>0.40.1</string>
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
	</array>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
</dict>
</plist>
EOF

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
    echo
    echo "## Bundled FreeRDP runtime dylibs"
    if [ -d "$APP/Contents/Resources/freerdp/lib" ]; then
        find "$APP/Contents/Resources/freerdp/lib" -name '*.dylib' -exec basename {} \; | sort
    fi
} > "$DEPS_MANIFEST"

# v0.26.0：内置 FreeRDP 运行时（sdl-freerdp + 精简 dylib 闭包，Apache-2.0）
# 由 Scripts/prepare-freerdp.py 生成，路径已重写为 @loader_path
if [ -x "$ROOT/Vendor/FreeRDP/sdl-freerdp" ]; then
    mkdir -p "$APP/Contents/Resources/freerdp"
    cp -R "$ROOT/Vendor/FreeRDP/." "$APP/Contents/Resources/freerdp/"
    chmod +x "$APP/Contents/Resources/freerdp/sdl-freerdp"
    # v0.28.18（Phase 2 原生 RDP）：主二进制链接了 freerdp3/libfreerdp-client3/libwinpr3
    #（进程内原生引擎）——dylib 安装名为 @loader_path 形态（相对加载者目录），
    # 主二进制在 Contents/MacOS/ 会找错位置；重写为 @executable_path/../Resources/freerdp/lib/…
    # （sdl-freerdp 探针路径不受影响——其自身引用 @loader_path/lib 正确）
    MAIN_BIN="$APP/Contents/MacOS/TermFlow"
    FREERDP_LIB="@executable_path/../Resources/freerdp/lib"
    for name in libfreerdp3.3 libfreerdp-client3.3 libwinpr3.3; do
        install_name_tool -change "@loader_path/${name}.dylib" \
            "${FREERDP_LIB}/${name}.dylib" "$MAIN_BIN" 2>/dev/null || true
    done
    for lib in "$APP/Contents/Resources/freerdp/lib/"*.dylib; do
        codesign --force -s - "$lib" >/dev/null 2>&1 || true
    done
    codesign --force -s - "$APP/Contents/Resources/freerdp/sdl-freerdp" >/dev/null 2>&1 || true
    cp "$ROOT/Vendor/FreeRDP/LICENSE" "$APP/Contents/Resources/freerdp/LICENSE" 2>/dev/null || true
else
    echo "错误：未找到 Vendor/FreeRDP，无法打包含 RDP 支持的应用。" >&2
    echo "修复方法：执行 Scripts/bootstrap-deps.sh（会自动准备 FreeRDP），" >&2
    echo "        或手动执行 python3 Scripts/prepare-freerdp.py（需要 Homebrew）。" >&2
    exit 1
fi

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
DMG="$BUILD_DIR/TermFlow-${VERSION:-0.0.0}-macOS.dmg"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "TermFlow" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "✅ 打包完成: $DMG"
echo "   打开 DMG，将 TermFlow.app 拖入 Applications 即可覆盖安装"
