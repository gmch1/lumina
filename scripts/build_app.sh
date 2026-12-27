#!/usr/bin/env bash
set -euo pipefail

if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CONFIG="${1:-release}"
echo "==> Building Lumina ($CONFIG, arm64)..."
swift build -c "$CONFIG" --arch arm64

# Generate macOS AppIcon.icns once if missing
if [ ! -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
    echo "==> Generating AppIcon.icns..."
    swift "$ROOT_DIR/scripts/generate_icon.swift" "$ROOT_DIR"
    iconutil -c icns "$ROOT_DIR/Resources/AppIcon.iconset" -o "$ROOT_DIR/Resources/AppIcon.icns"
fi

BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
BIN_PATH="$BIN_DIR/Lumina"
APP_DIR="$ROOT_DIR/build/Lumina.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/Lumina"
chmod +x "$MACOS_DIR/Lumina"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
cp -R "$ROOT_DIR/Sources/Lumina/Resources/Web" "$RESOURCES_DIR/Web"
if [ -d "$BIN_DIR/Lumina_Lumina.bundle" ]; then
    cp -R "$BIN_DIR/Lumina_Lumina.bundle" "$RESOURCES_DIR/"
fi

cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>Lumina</string>
    <key>CFBundleIdentifier</key>
    <string>com.lumina.videoplayer</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Lumina</string>
    <key>CFBundleDisplayName</key>
    <string>Lumina</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.6.0</string>
    <key>CFBundleVersion</key>
    <string>6</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Lumina 需要访问局域网以连接您的 SMB / WebDAV / FTP(S) / NFS 媒体库，以及发现 DLNA 设备并投屏。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_smb._tcp</string>
        <string>_lumina._tcp</string>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

# Sign with a stable local Apple Development identity if available so macOS TCC
# remembers Local Network permission across rebuilds (instead of prompting every build).
SIGN_HASH="${LUMINA_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development|Lumina Local/{print $2; exit}')}"
if [ -n "$SIGN_HASH" ]; then
    echo "==> Signing Lumina.app with persistent identity ($SIGN_HASH)..."
    codesign --force --sign "$SIGN_HASH" --identifier "com.lumina.videoplayer" --timestamp=none "$APP_DIR"
else
    echo "==> Signing Lumina.app with ad-hoc identity (tip: create an Apple Development cert to persist Local Network permission)..."
    codesign --force --sign - --identifier "com.lumina.videoplayer" "$APP_DIR"
fi

echo "==> App bundle created at: $APP_DIR"
