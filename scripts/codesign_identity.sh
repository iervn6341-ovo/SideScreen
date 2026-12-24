#!/bin/bash
# Prints the identity local builds are signed with: a certificate's SHA-1, or "-" (ad-hoc).
#
#   1. CODESIGN_IDENTITY
#   2. .codesign-identity in the project root (this Mac only, git-ignored)
#   3. asks, when run from a terminal, and remembers the answer
#   4. "-"
#
# An ad-hoc build is a new program to macOS every time, so Screen Recording and
# Accessibility have to be granted again after each rebuild. With a certificate
# (a free "Apple Development" one is enough) they stay granted.
# Choose again with: scripts/codesign_identity.sh --choose
set -euo pipefail

SAVED="$(cd "$(dirname "$0")/.." && pwd)/.codesign-identity"

# "SHA1<TAB>name" per valid certificate.
identities() {
    security find-identity -v -p codesigning 2>/dev/null \
        | sed -nE 's/^ *[0-9]+\) ([0-9A-F]{40}) "(.*)"$/\1	\2/p'
}

if [ "${1:-}" != "--choose" ]; then
    if [ -n "${CODESIGN_IDENTITY:-}" ]; then
        echo "$CODESIGN_IDENTITY"
        exit 0
    fi
    if [ -f "$SAVED" ]; then
        identity="$(tr -d '[:space:]' < "$SAVED")"
        if [ "$identity" = "-" ] || identities | cut -f1 | grep -qx "$identity"; then
            echo "$identity"
            exit 0
        fi
        echo "記住的簽章憑證已不存在或已過期。" >&2
    fi
fi

if [ ! -t 0 ]; then
    echo "未指定簽章憑證，改用 ad-hoc 簽章；重建後需要重新允許螢幕錄製。" >&2
    echo "-"
    exit 0
fi

hashes=()
echo "選擇本機建置用的簽章憑證（會記住；重選請執行 scripts/codesign_identity.sh --choose）：" >&2
echo "  0) 不用憑證（ad-hoc：每次重建後都要重新允許螢幕錄製）" >&2
while IFS=$'\t' read -r hash name; do
    hashes+=("$hash")
    echo "  ${#hashes[@]}) $name" >&2
done < <(identities)
while true; do
    read -r -p "請輸入編號 [0-${#hashes[@]}]：" choice >&2
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -le "${#hashes[@]}" ]; then break; fi
    echo "無效的編號。" >&2
done
if [ "$choice" -eq 0 ]; then identity="-"; else identity="${hashes[$((choice - 1))]}"; fi
echo "$identity" > "$SAVED"
echo "$identity"
