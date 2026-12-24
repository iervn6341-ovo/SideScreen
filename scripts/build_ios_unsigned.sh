#!/bin/bash
# Unsigned device IPA for subsequent signing; never a simulator app or renamed .app ZIP.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "${1:-$root/dist/ios-unsigned}"
out="$(cd "${1:-$root/dist/ios-unsigned}" && pwd)"
xcodebuild -project "$root/iOSClient/SideScreen.xcodeproj" -scheme SideScreen \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$out/ios-derived" CODE_SIGNING_ALLOWED=NO build
app="$out/ios-derived/Build/Products/Release-iphoneos/SideScreen.app"
python3 "$root/scripts/bundle_swift_resources.py" "$(dirname "$app")" "$out/ios-derived/SourcePackages/checkouts" "$app"
python3 - "$app" <<'PY'
import plistlib,sys
from pathlib import Path
app=Path(sys.argv[1]);info=plistlib.loads((app/'Info.plist').read_bytes())
assert info['CFBundleSupportedPlatforms']==['iPhoneOS'], 'Must build for device'
assert (app/info['CFBundleExecutable']).is_file()
assert info.get('CFBundleIcons') and info.get('CFBundleIcons~ipad'), 'Missing icons'
assert not (app/'_CodeSignature').exists(), 'Expected unsigned build'
assert not (app/'embedded.mobileprovision').exists(), 'Unexpected provisioning profile'
PY
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Payload"
ditto "$app" "$stage/Payload/SideScreen.app"
(cd "$stage" && /usr/bin/zip -qry "$stage/SideScreen-ios-unsigned.ipa" Payload)
mv -f "$stage/SideScreen-ios-unsigned.ipa" "$out/SideScreen-ios-unsigned.ipa"
python3 - "$out/SideScreen-ios-unsigned.ipa" "$app" <<'PY'
import zipfile,plistlib,sys,hashlib
from pathlib import Path
ipa=Path(sys.argv[1]);app=Path(sys.argv[2])
with zipfile.ZipFile(ipa) as z:
    assert z.testzip() is None
    assert all(n.startswith('Payload/') for n in z.namelist())
    info=plistlib.loads(z.read('Payload/SideScreen.app/Info.plist'))
    for f in app.rglob('*'):
        if f.is_file(): assert z.read('Payload/SideScreen.app/'+str(f.relative_to(app)))==f.read_bytes(),str(f)
print('Verified IPA layout and every bundled file; bundle:',info['CFBundleIdentifier'])
print('SHA256',hashlib.sha256(ipa.read_bytes()).hexdigest())
PY
