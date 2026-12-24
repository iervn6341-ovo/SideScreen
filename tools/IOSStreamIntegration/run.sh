#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
python3 - "$root" "$stage/main.swift" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
decoder=(root/'iOSClient/SideScreen/VideoDecoder.swift').read_text().split('final class FrameRenderer {')[0].replace('import SwiftUI','import Foundation')
session=(root/'iOSClient/SideScreen/StreamSession.swift').read_text().replace('import UIKit','import Foundation')
pairing=(root/'iOSClient/SideScreen/Pairing.swift').read_text().split('enum PairingStore')[0]
Path(sys.argv[2]).write_text((root/'iOSClient/SideScreen/DatagramVideo.swift').read_text()+'\n'+decoder+'\n'+pairing+'\n'+(root/'iOSClient/SideScreen/AWDLLink.swift').read_text()+'\n'+session+'\n'+(root/'tools/IOSStreamIntegration/harness.swift').read_text())
PY
swiftc "$stage/main.swift" -o "$stage/stream-integration"
"$stage/stream-integration"
