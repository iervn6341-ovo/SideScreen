#!/bin/bash
# Portable macOS Bash 3.2 diagnostic. Run with: bash check-direct-wifi.sh
# Reads capabilities only; does not install apps or change network settings.

usage() {
    printf '%s\n' 'SideScreen direct Wi-Fi preflight' \
        'Usage: bash check-direct-wifi.sh [--adb PATH] [--serial DEVICE] [--output DIR] [--timeout SECONDS]' \
        '' \
        'Connect the tablet by USB, enable USB debugging, and accept its authorization dialog.' \
        'Only Android platform-tools (adb) is required. Xcode is optional.' \
        'ADB is searched in PATH, Android SDK locations, and common Homebrew locations.' \
        'With multiple connected devices, select one using --serial (adb devices lists IDs).' \
        'A new private report directory is created inside DIR (default: current directory).' \
        'Commands time out after 15 seconds by default. Missing data is reported as UNKNOWN.' \
        'The report omits device serials, SSIDs, BSSIDs, IPs, passwords, and full dumpsys output.' \
        'No Wi-Fi switch, hotspot creation, APK install, root, or throughput test is performed.' \
        'ADB may start its local daemon. No downloads are performed.' \
        '' \
        'This is stage 1 evidence, NOT proof of concurrent links or Apple/Android interoperability.'
}

# Exact booleans only: permission errors and vendor text must not become false.
parse_bool() {
    local value
    value=$(printf '%s' "$1" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    case "$value" in true|false) printf '%s' "$value" ;; *) printf UNKNOWN ;; esac
}

feature_state() {
    local data=$1 feature=$2
    if ! printf '%s\n' "$data" | awk '/^feature:/{found=1} END{exit !found}'; then
        printf UNKNOWN
    elif printf '%s\n' "$data" | awk -v f="feature:$feature" '$0==f || index($0,f "=")==1 {found=1} END{exit !found}'; then
        printf DECLARED
    else
        printf NOT_DECLARED
    fi
}

# Emit only named boolean fields, never arbitrary lines from potentially sensitive dumps.
dump_flags() {
    awk '
    {
        line=$0
        sub(/^[[:space:]]*/, "", line)
        split(line, a, /[=:]/)
        key=a[1]; sub(/[[:space:]]*$/, "", key)
        if (key !~ /^(mIsUsageEnabled|mUsageEnabled|mIsDeviceAttached|mIsStaApConcurrencySupported|mIsStaConcurrencyForLocalOnlyConnectionsSupported|mIsStaConcurrencyForMultiInternetSupported|config_wifiMultiStaLocalOnlyConcurrencyEnabled|config_wifiStaWithSoftApConcurrencySupported)$/) next
        value=a[2]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
        if (value=="true" || value=="false") print key "=" value
    }' | sort -u
}

# A separate watchdog bounds adb/xcrun even when the device or daemon hangs.
bounded() {
    "$@" &
    local command_pid=$! watchdog_pid status
    (
        sleep "$COMMAND_TIMEOUT"
        kill -TERM "$command_pid" 2>/dev/null || exit 0
        sleep 1
        kill -KILL "$command_pid" 2>/dev/null || true
    ) >/dev/null 2>&1 &
    watchdog_pid=$!
    wait "$command_pid" 2>/dev/null
    status=$?
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    return "$status"
}

report() { printf '%s\n' "$*" >> "$REPORT_FILE"; }

android_read() {
    bounded "$ADB_BIN" -s "$DEVICE_SERIAL" shell "$@" 2>/dev/null | tr -d '\r'
}

find_adb() {
    local candidate
    if [ -n "$ADB_BIN" ]; then [ -x "$ADB_BIN" ]; return; fi
    candidate=$(command -v adb 2>/dev/null || true)
    if [ -n "$candidate" ]; then ADB_BIN=$candidate; return 0; fi
    for candidate in \
        "${ANDROID_HOME:-/nonexistent}/platform-tools/adb" \
        "${ANDROID_SDK_ROOT:-/nonexistent}/platform-tools/adb" \
        "$HOME/Library/Android/sdk/platform-tools/adb" \
        /opt/homebrew/share/android-commandlinetools/platform-tools/adb \
        /usr/local/share/android-commandlinetools/platform-tools/adb \
        /opt/homebrew/bin/adb /usr/local/bin/adb; do
        if [ -x "$candidate" ]; then ADB_BIN=$candidate; return 0; fi
    done
    return 1
}

collect_mac() {
    local value sdk interface availability
    report '[Mac]'
    for key in ProductVersion BuildVersion; do
        value=$(/usr/bin/sw_vers "-$key" 2>/dev/null || true)
        report "$key=${value:-UNKNOWN}"
    done
    value=$(/usr/sbin/sysctl -n hw.model 2>/dev/null || true)
    report "hardware_model=${value:-UNKNOWN}"
    value=$(bounded xcrun --show-sdk-version 2>/dev/null || true)
    report "selected_macos_sdk=${value:-NOT_INSTALLED}"
    sdk=$(bounded xcrun --show-sdk-path 2>/dev/null || true)
    availability=UNKNOWN
    # Read the actual public declarations; framework existence alone proves nothing.
    for interface in "$sdk"/System/Library/Frameworks/WiFiAware.framework/Modules/WiFiAware.swiftmodule/*-apple-macos.swiftinterface; do
        [ -f "$interface" ] || continue
        value=$(awk '
            /^@available/ {attributes=attributes $0 "\n"; next}
            /public struct WACapabilities / {
                if (attributes ~ /@available\(macOS, unavailable\)/) print "UNAVAILABLE_FOR_NATIVE_MACOS"
                else print "DECLARATION_PRESENT_RUNTIME_UNTESTED"
                exit
            }
            {attributes=""}
        ' "$interface")
        if [ -n "$value" ]; then availability=$value; break; fi
    done
    report "aware_public_api_in_selected_sdk=$availability"
    report 'aware_runtime_support=NOT_TESTED (requires usable public API and an appropriately configured app)'
    report 'softap_while_retaining_existing_wifi=NOT_TESTED'
    report ''
}

collect_android() {
    local devices status count selected_state value features package flags
    report '[Android]'
    if ! find_adb; then
        report 'status=ADB_NOT_FOUND'
        report 'action=Install Android SDK platform-tools, or rerun with --adb /absolute/path/to/adb.'
        return
    fi
    printf 'Checking USB debugging connection...\n'
    devices=$(bounded "$ADB_BIN" devices 2>/dev/null)
    status=$?
    if [ "$status" -ne 0 ]; then
        report 'status=ADB_FAILED_OR_TIMED_OUT'
        report 'action=Run adb devices locally to diagnose daemon/permission issues; no device IDs are saved here.'
        return
    fi
    if [ -n "$DEVICE_SERIAL" ]; then
        selected_state=$(printf '%s\n' "$devices" | awk -v id="$DEVICE_SERIAL" '$1==id {print $2}')
    else
        count=$(printf '%s\n' "$devices" | awk 'NF>=2 && $1!="List" && $1!="*" {n++} END{print n+0}')
        if [ "$count" -gt 1 ]; then
            report 'status=MULTIPLE_DEVICES'
            report 'action=Use --serial to select the intended tablet; no device was queried.'
            return
        fi
        DEVICE_SERIAL=$(printf '%s\n' "$devices" | awk 'NF>=2 && $1!="List" && $1!="*" {print $1; exit}')
        selected_state=$(printf '%s\n' "$devices" | awk 'NF>=2 && $1!="List" && $1!="*" {print $2; exit}')
    fi
    case "$selected_state" in
        device) ;;
        unauthorized) report 'status=UNAUTHORIZED; unlock tablet and accept USB debugging, then rerun.'; return ;;
        offline) report 'status=OFFLINE; reconnect the USB cable, then rerun.'; return ;;
        *) report 'status=NO_READY_DEVICE; connect tablet by USB and enable USB debugging, then rerun.'; return ;;
    esac
    report 'status=CONNECTED'
    for key in ro.product.manufacturer ro.product.model ro.build.version.release ro.build.version.sdk ro.build.version.oneui; do
        value=$(android_read getprop "$key")
        # Only device model/version properties from this fixed allowlist are collected.
        report "$key=${value:-UNKNOWN}"
    done
    features=$(android_read pm list features)
    for value in android.hardware.wifi android.hardware.wifi.aware android.hardware.wifi.direct; do
        report "$value=$(feature_state "$features" "$value")"
    done
    report 'oneui_note=ro.build.version.oneui is a vendor raw value; confirm the displayed version in Settings.'
    report ''
    report '[Android implementation evidence — not public API results]'
    for package in com.android.wifi.resources com.google.android.wifi.resources; do
        value=$(android_read cmd overlay lookup "$package" com.android.wifi.resources:bool/config_wifiMultiStaLocalOnlyConcurrencyEnabled)
        report "$package.config_wifiMultiStaLocalOnlyConcurrencyEnabled=$(parse_bool "$value")"
    done
    flags=$(android_read dumpsys wifiaware | dump_flags)
    report "aware_service_boolean_evidence=${flags:-UNKNOWN}"
    flags=$(android_read dumpsys wifi | dump_flags)
    report "wifi_service_boolean_evidence=${flags:-UNKNOWN}"
    report 'NOTE=Overlay values are vendor configuration evidence only; true does not prove hardware/API support.'
    report 'NOTE=Dump field names vary by vendor; missing fields or permission errors mean UNKNOWN, not unsupported.'
    report ''
    report '[Required Android app checks — NOT executed by this shell script]'
    report 'WifiAwareManager.isAvailable=NOT_TESTED'
    report 'WifiManager.isStaConcurrencyForLocalOnlyConnectionsSupported (API 31+)=NOT_TESTED'
    report 'WifiManager.isStaApConcurrencySupported (API 30+)=NOT_TESTED'
    report 'Aware attach/discovery/secured data path to Mac=NOT_TESTED'
}

main() {
    ADB_BIN=''; DEVICE_SERIAL=''; OUTPUT_DIR=$PWD; COMMAND_TIMEOUT=15
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; return 0 ;;
            --adb|--serial|--output|--timeout)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then printf 'Missing value for %s\n' "$1" >&2; return 2; fi
                case "$1" in
                    --adb) ADB_BIN=$2 ;;
                    --serial) DEVICE_SERIAL=$2 ;;
                    --output) OUTPUT_DIR=$2 ;;
                    --timeout) COMMAND_TIMEOUT=$2 ;;
                esac
                shift 2 ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; return 2 ;;
        esac
    done
    case "$COMMAND_TIMEOUT" in ''|*[!0-9]*) printf 'Timeout must be 1–30 seconds.\n' >&2; return 2 ;; esac
    if [ "$COMMAND_TIMEOUT" -lt 1 ] || [ "$COMMAND_TIMEOUT" -gt 30 ]; then
        printf 'Timeout must be 1–30 seconds.\n' >&2; return 2
    fi
    if [ "$(uname -s)" != Darwin ]; then printf 'Run this script on the target Mac.\n' >&2; return 2; fi
    if [ ! -d "$OUTPUT_DIR" ]; then printf 'Output directory must already exist.\n' >&2; return 2; fi
    OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd) || return 2
    umask 077
    REPORT_DIR=$(mktemp -d "$OUTPUT_DIR/sidescreen-wifi-check.XXXXXX") || return 2
    REPORT_FILE="$REPORT_DIR/report.txt"
    report 'SideScreen direct Wi-Fi preflight — stage 1'
    report "collected_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    report 'Scope: local capability evidence only; no connection or performance test.'
    report ''
    printf 'Collecting Mac capability evidence...\n'
    collect_mac
    collect_android
    report ''
    report '[Decision gates]'
    report '1. If Mac API is unavailable in the selected SDK, native Mac Aware work is blocked in that toolchain.'
    report '   A missing SDK/declaration is UNKNOWN; it is not a runtime hardware verdict.'
    report '2. Aware requires both peers to support compatible discovery, pairing and data-path security.'
    report '3. Dual STA and STA+AP are separate alternatives, not prerequisites or proof of Aware support.'
    report '4. Next: public API checks in an Android app, then a controlled 10-minute coexistence test.'
    report '5. Confirm original Wi-Fi remains connected and online on BOTH devices, and bind test sockets to the direct network.'
    report '6. Only after that, compare throughput/loss/RTT and SideScreen video with the existing LAN baseline.'
    report 'RESULT=NOT_YET_VERIFIED'
    printf '\nReport: %s\n' "$REPORT_FILE"
    printf 'Share report.txt. Missing data is normal until USB debugging and platform-tools are ready.\n'
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
