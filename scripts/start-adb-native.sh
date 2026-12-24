#!/usr/bin/env bash
set -euo pipefail

# macOS can crash in ADB's libusb device reopen path after a USB disconnect.
# Keep SideScreen's existing smart-socket bridge; only change the ADB backend.
adb_bin=${ADB_BIN:-$(command -v adb)}

# server-status starts the daemon if it is absent. The environment variable is
# inherited by that daemon, so a cold start also uses the native USB backend.
status=$(ADB_LIBUSB=0 "$adb_bin" server-status)
if [[ "$status" != *"usb_backend: NATIVE"* ]]; then
    "$adb_bin" kill-server
    ADB_LIBUSB=0 "$adb_bin" start-server
    status=$("$adb_bin" server-status)
fi

if [[ "$status" != *"usb_backend: NATIVE"* ]]; then
    printf 'ADB did not switch to the native USB backend:\n%s\n' "$status" >&2
    exit 1
fi

printf 'ADB is using the native USB backend.\n'
"$adb_bin" devices -l
