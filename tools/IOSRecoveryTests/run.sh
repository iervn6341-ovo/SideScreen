#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
python3 - "$root" "$stage/main.swift" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
s=(root/'iOSClient/SideScreen/StreamSession.swift').read_text()
method=s.split('    private func requestRecovery(on conn: NWConnection) {')[1].split('    private func acceptUDPFrame')[0]
h=(root/'tools/IOSRecoveryTests/harness.swift').read_text()
Path(sys.argv[2]).write_text(h.replace('// RECOVERY_METHOD','func requestRecovery(on conn: NWConnection) {'+method))
PY
swiftc "$stage/main.swift" -o "$stage/test"
"$stage/test"
