#!/usr/bin/env bash
# 构建 ad-hoc 签名的 MacBridge.app。版本取自仓库根目录 versions.json 的 mac 字段。
# 可选参数是目标架构：arm64 或 x86_64。省略时用本机架构。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT_DIR/.." && pwd)"
APP_NAME="MacBridge.app"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/$APP_NAME"
ARCH="${1:-}"

VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["mac"].strip())' "$REPO_ROOT/versions.json")"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]]; then
  echo "versions.json 中的 mac 必须是语义化版本，当前是: ${VERSION:-<empty>}" >&2
  exit 1
fi
# Info.plist 只用数字三段。预发布后缀留在文件名和 git 标签上。
MARKETING="${VERSION%%-*}"

cd "$ROOT_DIR"
build_args=(-c release)
if [[ -n "$ARCH" ]]; then
  build_args+=(--arch "$ARCH")
fi
swift build "${build_args[@]}"
BIN_PATH="$(swift build "${build_args[@]}" --show-bin-path)/MacBridgeAgent"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/MacBridgeAgent"
cp -R "$ROOT_DIR/Sources/MacBridgeCore/Resources/"*.lproj "$APP_DIR/Contents/Resources/"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>MacBridgeAgent</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.iceunlim.macbridge.agent</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MacBridge</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MARKETING}</string>
    <key>CFBundleVersion</key>
    <string>${MARKETING}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSContactsUsageDescription</key>
    <string>Resolve SMS and caller numbers to contact names. 用于将短信与来电号码解析为通讯录联系人姓名。</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Discover and connect to paired MacBridge devices on the local network. 用于在局域网内发现并直连已配对的 MacBridge 设备。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_macbridge._tcp</string>
    </array>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:--}"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
echo "Built and signed ($SIGN_IDENTITY): $APP_DIR ($MARKETING${ARCH:+ $ARCH})"
