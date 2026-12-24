#!/bin/bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT_DIR/dist/capture-isolation-lab"
APP="$OUT/CaptureIsolationLab.app"
mkdir -p "$APP/Contents/MacOS"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  -module-cache-path /tmp/sidescreen-display-lab-module-cache \
  -I "$ROOT_DIR/MacHost/Sources" \
  -Xcc "-fmodule-map-file=$ROOT_DIR/MacHost/Sources/module.modulemap" \
  "$ROOT_DIR/tools/CaptureIsolationLab/CaptureIsolationLab.swift" \
  "$ROOT_DIR/MacHost/Sources/VirtualDisplayManager.swift" \
  -framework SwiftUI -framework AppKit -framework CoreGraphics -framework ScreenCaptureKit \
  -o "$APP/Contents/MacOS/CaptureIsolationLab"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CaptureIsolationLab</string>
<key>CFBundleIdentifier</key><string>com.sidescreen.captureisolationlab</string>
<key>CFBundleName</key><string>擷取原因對照</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSScreenCaptureUsageDescription</key><string>比較不同畫面擷取設定對 Mission Control 的影響。</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/CaptureIsolationLab-mac-arm64.zip"
