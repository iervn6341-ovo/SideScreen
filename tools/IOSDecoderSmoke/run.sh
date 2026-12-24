#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
python3 - "$root" "$stage/main.swift" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
source=(root/'iOSClient/SideScreen/VideoDecoder.swift').read_text().split('final class FrameRenderer {')[0]
source=source.replace('import SwiftUI','import Foundation')
Path(sys.argv[2]).write_text(source+'\n'+(root/'tools/IOSDecoderSmoke/harness.swift').read_text())
PY
swiftc "$stage/main.swift" -o "$stage/decoder-smoke"
"$stage/decoder-smoke"
