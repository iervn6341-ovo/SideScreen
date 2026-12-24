#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
python3 - "$root" "$stage/main.swift" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1]);s=(root/'iOSClient/SideScreen/StreamSession.swift').read_text()
helper=s[s.index('enum StreamReceiveBufferStorage'):s.index('final class StreamSession:')]
Path(sys.argv[2]).write_text('import Foundation\n'+helper+(root/'tools/IOSReceiveBufferTests/harness.swift').read_text())
PY
swiftc -O "$stage/main.swift" -o "$stage/test"
/usr/bin/time -l "$stage/test" "${1:-fixed}"
