#!/bin/bash
# Build a reviewable Universal app without stopping or replacing the running app.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/dist/review-build}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
cd "$root"
# Swift 6.3+ defaults to swiftbuild, whose output path differs from native
# SwiftPM. Ask the tool, isolate architectures, and never read legacy .build paths.
for arch in arm64 x86_64; do
    scratch="$out/build-$arch"
    swift build --package-path MacHost --scratch-path "$scratch" -c release --arch "$arch"
    bin_dir="$(swift build --package-path MacHost --scratch-path "$scratch" -c release --arch "$arch" --show-bin-path)"
    test "$(lipo -archs "$bin_dir/SideScreen")" = "$arch"
    cp "$bin_dir/SideScreen" "$out/SideScreen-$arch"
    # Product checks: reject an unrelated/stale binary even when compilation succeeds.
    strings "$out/SideScreen-$arch" > "$out/binary-strings-$arch.txt"
    for marker in 'Virtual Displays' 'Display Connections' 'Auto bitrate for connected tablets' 'FrostedGroupBox' 'ADB auto-start:'; do
        grep -Fq "$marker" "$out/binary-strings-$arch.txt"
    done
    shasum -a 256 "$bin_dir/SideScreen" "$out/SideScreen-$arch" > "$out/build-origin-$arch.sha256"
done
app="$out/SideScreen.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "$out/SideScreen-arm64" "$out/SideScreen-x86_64" -output "$app/Contents/MacOS/SideScreen"
python3 "$root/scripts/bundle_swift_resources.py" "$bin_dir" "$scratch/checkouts" "$app"
cp MacHost/Info.plist "$app/Contents/Info.plist"
# Source Info.plist is partial; complete the distribution bundle metadata.
python3 - "$app/Contents/Info.plist" "$root/VERSION" <<'PYPLIST'
import plistlib, sys
from pathlib import Path
path = Path(sys.argv[1])
info = plistlib.loads(path.read_bytes())
version = Path(sys.argv[2]).read_text().strip()
info.update({
    "CFBundleExecutable": "SideScreen",
    "CFBundleIconFile": "AppIcon",
    "CFBundleDisplayName": "Side Screen",
    "CFBundleVersion": version,
    "CFBundleShortVersionString": version,
    "LSUIElement": False,
    "NSSupportsAutomaticGraphicsSwitching": True,
    "NSScreenCaptureUsageDescription": "Side Screen needs screen recording access to capture your virtual display and stream it to your tablet.",
    "NSLocalNetworkUsageDescription": "Side Screen needs Local Network access so your tablet can connect to the Mac for streaming.",
    "NSBonjourServices": ["_sidescreen._tcp", "_sidescreen-lan._tcp"],
})
path.write_bytes(plistlib.dumps(info))
PYPLIST
cp MacHost/Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --sign - --entitlements MacHost/SideScreen.entitlements "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$out/SideScreen-mac-universal.zip"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/SideScreen.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname 'SideScreen' -srcfolder "$stage" -ov -format UDZO "$out/SideScreen-mac-universal.dmg"
