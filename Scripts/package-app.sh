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

# 版本号单一来源：仓库根目录 VERSION（入库），不再在脚本里硬编码。
# 构建号仍每次自增（build/.build-number），二者组合写入 Info.plist。
VERSION_FILE="$ROOT/VERSION"
if [ ! -f "$VERSION_FILE" ]; then
    echo "错误：缺少版本号文件 $VERSION_FILE" >&2
    exit 1
fi
VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
    echo "错误：VERSION 内容「$VERSION」不是 x.xx 两段式（如 0.44、1.10），不再使用第三位" >&2
    exit 1
fi
echo "版本号：${VERSION}"

# 构建号：每次出包自增（写 build/.build-number，不入库），避免新旧包无法区分。
# 版本号（CFBundleShortVersionString）保持不变，只递增 CFBundleVersion。
BUILD_NUMBER_FILE="$BUILD_DIR/.build-number"
PREV_BUILD="$(cat "$BUILD_NUMBER_FILE" 2>/dev/null || true)"
case "$PREV_BUILD" in ''|*[!0-9]*) PREV_BUILD=232 ;; esac
# CI / 发布流水线可显式指定构建号（构建号是 Sparkle 判定新版本的唯一依据）
if [ -n "${TERMFLOW_BUILD_NUMBER:-}" ]; then
    case "$TERMFLOW_BUILD_NUMBER" in
        ''|*[!0-9]*) echo "错误：TERMFLOW_BUILD_NUMBER 必须是正整数" >&2; exit 64 ;;
    esac
    BUILD_NUMBER="$TERMFLOW_BUILD_NUMBER"
else
    BUILD_NUMBER=$((PREV_BUILD + 1))
fi
printf '%s\n' "$BUILD_NUMBER" > "$BUILD_NUMBER_FILE"
echo "构建号：${BUILD_NUMBER}（上一包：${PREV_BUILD}）"
# 旧版独立 .app 不再交付；清理历史产物，避免被误当作安装包分发
rm -rf "$BUILD_DIR/TermFlow.app"

# TF-AUTO-UPDATE-01：Sparkle 2 更新框架（SwiftPM binaryTarget 解包后的官方产物）。
# 必须随 .app 嵌入 Contents/Frameworks，包含内置 XPC 服务与 Updater；缺失则直接失败。
SPARKLE_FRAMEWORK="$(find "$ROOT/.build/artifacts" -type d \
    -path "*/Sparkle.xcframework/macos-*/Sparkle.framework" 2>/dev/null | head -1)"
if [ -z "$SPARKLE_FRAMEWORK" ] || [ ! -d "$SPARKLE_FRAMEWORK" ]; then
    echo "错误：缺少 Sparkle.framework（SwiftPM 尚未解析 Sparkle 2）" >&2
    echo "修复方法：先在仓库根目录执行 swift package resolve" >&2
    exit 1
fi

# EdDSA 更新包签名公钥（私钥只在开发者 Keychain 中，绝不入库/入包）
SPARKLE_PUBLIC_ED_KEY="C/NjjuZzGsKYN6ROCwNSAVqVKTtp6w5HPQF1UwtginM="
# 更新源：GitHub Releases 最新正式版的 appcast.xml（零成本、无需自建更新服务器）
SPARKLE_FEED_URL="https://github.com/xbcmzaa/TermFlow/releases/latest/download/appcast.xml"

# 按由内到外的顺序 ad-hoc 签名，确保 Sparkle 内置 XPC/Updater 与宿主签名一致。
# 本项目的正式分发为 ad-hoc 签名（无 Developer ID）；Sparkle 更新包的可信性由
# EdDSA 签名保证，二者不可互相替代。
sign_app_bundle() {
    local app="$1"
    local framework="$app/Contents/Frameworks/Sparkle.framework"
    if [ -d "$framework" ]; then
        for xpc in "$framework/Versions/B/XPCServices/"*.xpc; do
            [ -d "$xpc" ] && codesign --force --sign - "$xpc"
        done
        if [ -d "$framework/Versions/B/Updater.app" ]; then
            codesign --force --sign - "$framework/Versions/B/Updater.app"
        fi
        if [ -f "$framework/Versions/B/Autoupdate" ]; then
            codesign --force --sign - "$framework/Versions/B/Autoupdate"
        fi
        codesign --force --sign - "$framework"
    fi
    codesign --force --deep -s - "$app"
}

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

# TF-RDP-IRONRDP-INTEGRATION-03：IronRDP 的 Rust 产物不在 SwiftPM 构建图内。
# 每次出包都重建，避免把旧 dylib 打进新包（0.41.x 曾出现复用历史产物）。
echo "====> 构建 IronRDP 协议核心（release）"
"$ROOT/Scripts/build-ironrdp.sh" release

# 交付前符号校验：关键功能必须真的链接进主程序，避免「源码存在但包里没有」。
# 必须在 `strip -x` 之前执行——剥离后内部 Swift 符号不再出现在符号表中。
assert_binary_symbols() {
    local bin="$1"
    local sym
    local missing=()
    # 先落盘再逐项匹配：`nm | grep -q` 会让 grep 提前退出、nm 收到 SIGPIPE，
    # 在 `set -o pipefail` 下被误判为「符号缺失」。
    local dump demangled
    dump="$(mktemp)"
    demangled="$(mktemp)"
    nm "$bin" > "$dump" 2>/dev/null || true
    # Swift 符号会被 mangling 压缩（如 TermFlowSlider → 0rS6Slider），
    # 必须 demangle 后再按可读类型名匹配。
    xcrun swift-demangle < "$dump" > "$demangled" 2>/dev/null || cp "$dump" "$demangled"
    for sym in TermFlowSlider OpticalSegmentedLens SessionToolsPopover \
               MonitorPanelWorkspaceView ITermColorsCodec TerminalThemeLivePreview \
               RemoteDesktopToolbarIcon DynamicRelayHandler SSHAgentClient; do
        if ! grep -q "$sym" "$demangled"; then
            missing+=("$sym")
        fi
    done
    rm -f "$dump" "$demangled"
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "错误：主程序缺少关键符号：${missing[*]}" >&2
        exit 1
    fi
    echo "   符号校验通过"
}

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

# TF-AUTO-UPDATE-01：嵌入 Sparkle.framework（ditto 保留框架内的符号链接与 XPC 组件）
rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$APP/Contents/MacOS/TermFlow" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/TermFlow"
fi

# 分发体积：release 产物默认保留完整的本地符号表（TermFlow 的 __LINKEDIT 约 40MB），
# 这些符号仅用于源码级调试，对运行与崩溃符号化（dSYM 另行保存）无影响。
# 统一剥离本地符号（strip -x 保留外部/动态符号），显著缩小安装包。
assert_binary_symbols "$APP/Contents/MacOS/TermFlow"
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
	<string>__BUILD_NUMBER__</string>
	<key>CFBundleShortVersionString</key>
	<string>__VERSION__</string>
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
	<!-- TF-AUTO-UPDATE-01：Sparkle 2 应用内更新 -->
	<key>SUFeedURL</key>
	<string>__SPARKLE_FEED_URL__</string>
	<key>SUPublicEDKey</key>
	<string>__SPARKLE_PUBLIC_ED_KEY__</string>
	<key>SUEnableAutomaticChecks</key>
	<true/>
	<key>SUScheduledCheckInterval</key>
	<integer>86400</integer>
	<key>SUAllowsAutomaticUpdates</key>
	<true/>
	<key>SUAutomaticallyUpdate</key>
	<false/>
	<key>SUVerifyUpdateBeforeExtraction</key>
	<true/>
</dict>
</plist>
EOF
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist" >/dev/null
# 版本号同样由 VERSION 注入，避免 plist 模板与仓库版本漂移
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist" >/dev/null
# 发布流水线可用 TERMFLOW_VERSION 覆盖版本号（不传时保持 Info.plist 中的当前版本）
if [ -n "${TERMFLOW_VERSION:-}" ]; then
    if [[ ! "$TERMFLOW_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
        echo "错误：TERMFLOW_VERSION「$TERMFLOW_VERSION」不是 x.xx 两段式（如 0.44、1.10）" >&2
        exit 1
    fi
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TERMFLOW_VERSION" "$APP/Contents/Info.plist" >/dev/null
fi
# 更新源与公钥由脚本变量注入，避免多处手写漂移
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $SPARKLE_FEED_URL" "$APP/Contents/Info.plist" >/dev/null
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $SPARKLE_PUBLIC_ED_KEY" "$APP/Contents/Info.plist" >/dev/null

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
# Sparkle 2（MIT）随包分发，保留上游许可证全文
SPARKLE_LICENSE="$(dirname "$(dirname "$(dirname "$SPARKLE_FRAMEWORK")")")/LICENSE"
if [ -f "$SPARKLE_LICENSE" ]; then
    cp "$SPARKLE_LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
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

sign_app_bundle "$APP"

# v0.27.1：分发完整性校验——知识库资源随包（缺失会让 release 首次点击连接即崩）。
# 两种构建后端的 bundle 内部结构不同：Xcode 后端扁平（Contents/Resources/core.json），
# SPM 原生后端带子目录（Contents/Resources/CommandSpecs/core.json）；Repository 的
# url(forResource:) 不带子目录，两者皆可定位，校验同样兼容。
PKG_RESOURCES="$APP/Contents/Resources/TermFlow_TermFlow.bundle/Contents/Resources"
if [ ! -f "$PKG_RESOURCES/CommandSpecs/core.json" ] && [ ! -f "$PKG_RESOURCES/core.json" ]; then
    echo "❌ 校验失败：缺少 SPM 资源 bundle（TermFlow_TermFlow.bundle），禁止分发"
    exit 1
fi
# 命令补全知识库（arguments.json）与 Liquid Glass 的 Metal 着色器（default.metallib）
# 也必须随包：缺失时功能静默退化，用户无法从界面发现。
if ! find "$APP/Contents/Resources" -name arguments.json -print -quit | grep -q .; then
    echo "❌ 校验失败：缺少命令补全知识库 arguments.json，禁止分发"
    exit 1
fi
if ! find "$APP/Contents/Resources" -name default.metallib -print -quit | grep -q .; then
    echo "❌ 校验失败：缺少 Liquid Glass 金属着色器 default.metallib，禁止分发"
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

应用内更新
本版本起支持应用内检查、下载、校验与安装更新（Sparkle 2 + EdDSA）。
自动更新不会在你未确认时强制重启；正在使用的 SSH/SFTP/RDP/VNC 会话会随应用重启而断开。

版本 ${VERSION}（build ${BUILD_NUMBER}）
INSTALLTXT
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "TermFlow" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
# 保留本架构 .app，供下方组装 Sparkle 通用更新包（不进入交付目录）
rm -rf "$BUILD_DIR/.app-$arch"
mkdir -p "$BUILD_DIR/.app-$arch"
ditto "$APP" "$BUILD_DIR/.app-$arch/TermFlow.app"
PACKAGED_VERSION="$VERSION"
rm -rf "$STAGE"
echo "✅ 打包完成（${arch}）: $DMG"
echo "   打开 DMG，将 TermFlow.app 拖入 Applications 即可覆盖安装"
}

# TF-AUTO-UPDATE-01：生成 Sparkle 更新 ZIP。
#  - 同时构建 arm64 + x86_64 时，用 lipo 合成 universal 包，让一份 Appcast 条目
#    同时覆盖 Apple Silicon 与 Intel（避免同一版本号出现两个相互覆盖的条目）；
#  - 仅构建单架构时，退化为该架构的 ZIP（Appcast 会带上 arm64 硬件要求）。
build_update_zip() {
    local version="$1"
    local updates_dir="$BUILD_DIR/updates"
    mkdir -p "$updates_dir"
    rm -f "$updates_dir"/*.zip "$updates_dir"/*.md "$updates_dir"/appcast.xml

    local zip_path notes_path zip_name
    if [ -d "$BUILD_DIR/.app-arm64" ] && [ -d "$BUILD_DIR/.app-x86_64" ]; then
        local universal_root="$BUILD_DIR/.app-universal"
        local universal_app="$universal_root/TermFlow.app"
        local arm_app="$BUILD_DIR/.app-arm64/TermFlow.app"
        local intel_app="$BUILD_DIR/.app-x86_64/TermFlow.app"
        rm -rf "$universal_root"
        mkdir -p "$universal_root"
        ditto "$arm_app" "$universal_app"
        lipo -create "$arm_app/Contents/MacOS/TermFlow" \
            "$intel_app/Contents/MacOS/TermFlow" \
            -output "$universal_app/Contents/MacOS/TermFlow"
        chmod +x "$universal_app/Contents/MacOS/TermFlow"
        for dylib in "$arm_app/Contents/Frameworks/"*.dylib; do
            [ -f "$dylib" ] || continue
            local name
            name="$(basename "$dylib")"
            lipo -create "$arm_app/Contents/Frameworks/$name" \
                "$intel_app/Contents/Frameworks/$name" \
                -output "$universal_app/Contents/Frameworks/$name"
        done
        for binary in "$universal_app/Contents/MacOS/TermFlow" \
                      "$universal_app/Contents/Frameworks/"*.dylib; do
            [ -f "$binary" ] || continue
            if [[ "$(lipo -archs "$binary" 2>&1)" != *arm64* || "$(lipo -archs "$binary" 2>&1)" != *x86_64* ]]; then
                echo "错误：通用包内 $binary 缺少双架构切片（$(lipo -archs "$binary" 2>&1)）" >&2
                exit 1
            fi
        done
        sign_app_bundle "$universal_app"
        zip_name="TermFlow-${version}-macOS-universal.zip"
        zip_path="$updates_dir/$zip_name"
        ditto -c -k --sequesterRsrc --keepParent "$universal_app" "$zip_path"
        notes_path="${zip_path%.zip}.md"
        BUILD_ARCH_LABEL="universal"
    else
        local only_arch="${ARCHES[0]}"
        local single_app="$BUILD_DIR/.app-$only_arch/TermFlow.app"
        zip_name="TermFlow-${version}-macOS-${only_arch}.zip"
        zip_path="$updates_dir/$zip_name"
        ditto -c -k --sequesterRsrc --keepParent "$single_app" "$zip_path"
        notes_path="${zip_path%.zip}.md"
        BUILD_ARCH_LABEL="$only_arch"
    fi

    # 更新说明：取 CHANGELOG.md 中当前版本的小节（Markdown，Sparkle 2.9+ 可直接渲染）
    python3 - "$ROOT/CHANGELOG.md" "$version" "$notes_path" <<'PY'
import sys
from pathlib import Path
changelog = Path(sys.argv[1])
version = sys.argv[2]
out = Path(sys.argv[3])
text = changelog.read_text(encoding="utf-8") if changelog.exists() else ""
section = ""
lines = text.splitlines()
start = None
for index, line in enumerate(lines):
    if line.startswith("## ") and version in line:
        start = index
        break
if start is not None:
    collected = [lines[start]]
    for line in lines[start + 1:]:
        if line.startswith("## "):
            break
        collected.append(line)
    section = "\n".join(collected).strip() + "\n"
if not section:
    section = f"## TermFlow {version}\n\n- 应用内更新版本。\n"
out.write_text(section, encoding="utf-8")
PY
    rm -rf "$BUILD_DIR/.app-arm64" "$BUILD_DIR/.app-x86_64" "$BUILD_DIR/.app-universal"
    echo "✅ Sparkle 更新包（${BUILD_ARCH_LABEL}）: $zip_path"
    echo "   更新说明: $notes_path"
}

for arch in "${ARCHES[@]}"; do
    package_arch "$arch"
done

if [ -n "${PACKAGED_VERSION:-}" ]; then
    build_update_zip "$PACKAGED_VERSION"
    echo "下一步：Scripts/generate-appcast.sh 生成/刷新 Appcast（EdDSA 签名由 Keychain 私钥完成）"
fi
echo "更新日志：请在 CHANGELOG.md 增加「build ${BUILD_NUMBER}」条目，记录本包的实际改动"
