#!/bin/bash
# Offline fixtures: no real device or network settings are accessed.
set -eu
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SCRIPT_DIR/check-direct-wifi.sh"
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sidescreen-wifi-tests.XXXXXX")
trap 'rm -f "$TEST_DIR/report.txt"; rmdir "$TEST_DIR"' EXIT
REPORT_FILE="$TEST_DIR/report.txt"
COMMAND_TIMEOUT=2

assert_equal() {
    if [ "$1" != "$2" ]; then printf 'FAIL: expected <%s>, got <%s>\n' "$2" "$1" >&2; exit 1; fi
}
assert_contains() {
    if ! grep -Fq "$1" "$REPORT_FILE"; then printf 'FAIL: missing %s\n' "$1" >&2; exit 1; fi
}

assert_equal "$(parse_bool 'true')" true
assert_equal "$(parse_bool $' false\r\n')" false
assert_equal "$(parse_bool 'SecurityException: false')" UNKNOWN
assert_equal "$(parse_bool '')" UNKNOWN
assert_equal "$(feature_state $'feature:android.hardware.wifi\nfeature:android.hardware.wifi.aware' android.hardware.wifi.aware)" DECLARED
assert_equal "$(feature_state 'feature:android.hardware.wifi' android.hardware.wifi.aware)" NOT_DECLARED
assert_equal "$(feature_state 'permission denied' android.hardware.wifi.aware)" UNKNOWN
assert_equal "$(feature_state 'feature:android.hardware.wifi.aware.extra' android.hardware.wifi.aware)" NOT_DECLARED
assert_equal "$(printf '%s\n' 'SSID: PRIVATE_SSID' 'mIsUsageEnabled: true' 'mIsDeviceAttached=false' 'mUsageEnabled=true PRIVATE_SSID' | dump_flags)" $'mIsDeviceAttached=false\nmIsUsageEnabled=true'

find_adb() { ADB_BIN=mock_adb; }
mock_adb() {
    if [ "$1" = devices ]; then
        printf 'List of devices attached\n'
        case "$SCENARIO" in
            no_device) ;;
            unauthorized) printf 'SECRET_SERIAL\tunauthorized\n' ;;
            multiple) printf 'SECRET_SERIAL\tdevice\nOTHER_SERIAL\tdevice\n' ;;
            *) printf 'SECRET_SERIAL\tdevice\n' ;;
        esac
        return 0
    fi
    shift 3 # -s serial shell
    case "$1 $2" in
        'getprop ro.product.model') printf 'SM-T970\n' ;;
        'getprop ro.build.version.sdk') printf '33\n' ;;
        getprop*) printf 'fixture-value\n' ;;
        'pm list') printf 'feature:android.hardware.wifi\nfeature:android.hardware.wifi.aware\n' ;;
        'cmd overlay') printf 'Error: missing resource\n' ;;
        'dumpsys wifiaware') printf 'mIsUsageEnabled: true\nSSID=PRIVATE_SSID\n' ;;
        'dumpsys wifi') printf 'mIsStaApConcurrencySupported=true\npassword=SECRET_PASSWORD\nBSSID=aa:bb:cc:dd:ee:ff\n' ;;
    esac
}

for SCENARIO in no_device unauthorized multiple connected; do
    DEVICE_SERIAL=''
    : > "$REPORT_FILE"
    collect_android >/dev/null
    case "$SCENARIO" in
        no_device) assert_contains 'status=NO_READY_DEVICE' ;;
        unauthorized) assert_contains 'status=UNAUTHORIZED' ;;
        multiple) assert_contains 'status=MULTIPLE_DEVICES' ;;
        connected)
            assert_contains 'status=CONNECTED'
            assert_contains 'ro.product.model=SM-T970'
            assert_contains 'android.hardware.wifi.aware=DECLARED'
            assert_contains 'config_wifiMultiStaLocalOnlyConcurrencyEnabled=UNKNOWN'
            assert_contains 'WifiAwareManager.isAvailable=NOT_TESTED'
            assert_contains 'mIsStaApConcurrencySupported=true' ;;
    esac
    if grep -Eq 'SECRET_|PRIVATE_SSID|aa:bb:cc:dd:ee:ff' "$REPORT_FILE"; then
        printf 'FAIL: sensitive fixture data escaped into report\n' >&2; exit 1
    fi
done

SCENARIO=multiple
DEVICE_SERIAL=SECRET_SERIAL
: > "$REPORT_FILE"
collect_android >/dev/null
assert_contains 'status=CONNECTED'

COMMAND_TIMEOUT=1
if bounded sleep 10; then
    printf 'FAIL: timeout did not stop command\n' >&2; exit 1
fi
printf 'PASS: parsing, privacy filtering, device selection, missing evidence, and timeout fixtures\n'
