#!/bin/bash
# Report upstream changes without checking out, merging, or editing app files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"

case "${1:-}" in
    "") git fetch --no-tags upstream refs/heads/main:refs/remotes/upstream/main ;;
    --cached) ;;
    *) echo "Usage: bash scripts/check-upstream.sh [--cached]" >&2; exit 2 ;;
esac

REVIEWED_REVISION="$(cat resources/diagnostics/upstream-reviewed-revision.txt)"
git rev-parse --verify upstream/main >/dev/null
git rev-parse --verify "${REVIEWED_REVISION}^{commit}" >/dev/null

echo "Upstream main:"
git log -1 --date=iso-strict --format='%h %ad %s' upstream/main
echo "Commits exclusive to current HEAD / upstream main (excludes uncommitted work):"
git rev-list --left-right --count HEAD...upstream/main
echo "Upstream commits not in current HEAD:"
git log --date=short --format='%h %ad %s' HEAD..upstream/main
echo "New upstream commits since the 2026-10-24 review:"
if git merge-base --is-ancestor "$REVIEWED_REVISION" upstream/main; then
    git log --date=short --format='%h %ad %s' "$REVIEWED_REVISION"..upstream/main
else
    echo "Upstream history diverged from the reviewed revision; manual review required."
    exit 1
fi

echo "Report only. No merge, checkout, installation, or scheduled monitoring performed."
