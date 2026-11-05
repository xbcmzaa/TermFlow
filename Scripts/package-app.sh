#!/bin/bash
# XTerm 打包：swift build → 组 .app → ad-hoc 签名
# 用法: Scripts/package-app.sh [release|debug]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-release}"

# GitHub 直连不通时注入镜像重写（已 resolve 过则不产生网络请求）
if [ -f "$ROOT/.temp/git-mirror.gitconfig" ] && ! git config --global --get url.https://github.com/.insteadof >/dev/null 2>&1; then
    export GIT_CONFIG_GLOBAL="$ROOT/.temp/git-mirror.gitconfig"
fi

swift build -c "$CONFIG" --product XTerm
BIN="$(swift build -c "$CONFIG" --show-bin-path)/XTerm"

APP="$ROOT/build/TermFlow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# v0.11.0：可执行文件统一名 TermFlow（Swift 模块/产品名仍为 XTerm，仅打包层改名）
cp "$BIN" "$APP/Contents/MacOS/TermFlow"
chmod +x "$APP/Contents/MacOS/TermFlow"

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
	<string>com.xterm.mac</string>
	<key>CFBundleExecutable</key>
	<string>TermFlow</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleVersion</key>
	<string>38</string>
	<key>CFBundleShortVersionString</key>
	<string>0.22.0</string>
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
			<string>com.xterm.remote-entry</string>
			<key>UTTypeDescription</key>
			<string>TermFlow Remote Entry</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.data</string>
			</array>
		</dict>
	</array>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
</dict>
</plist>
EOF

codesign --force --deep -s - "$APP" >/dev/null 2>&1
echo "✅ 打包完成: $APP"
echo "   双击运行或: open $APP"
