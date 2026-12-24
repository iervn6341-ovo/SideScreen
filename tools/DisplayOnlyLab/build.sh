#!/bin/bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT_DIR/dist/display-only-lab"
APP="$OUT/DisplayOnlyLab.app"
mkdir -p "$APP/Contents/MacOS"
xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
  -module-cache-path /tmp/sidescreen-display-lab-module-cache \
  -I "$ROOT_DIR/MacHost/Sources" \
  -Xcc "-fmodule-map-file=$ROOT_DIR/MacHost/Sources/module.modulemap" \
  "$ROOT_DIR/tools/DisplayOnlyLab/DisplayOnlyLab.swift" \
  "$ROOT_DIR/MacHost/Sources/VirtualDisplayManager.swift" \
  -framework SwiftUI -framework AppKit -framework CoreGraphics \
  -o "$APP/Contents/MacOS/DisplayOnlyLab"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DisplayOnlyLab</string>
<key>CFBundleIdentifier</key><string>com.sidescreen.displayonlylab</string>
<key>CFBundleName</key><string>虛擬桌面測試</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/DisplayOnlyLab-mac-arm64.zip"
