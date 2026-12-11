#!/usr/bin/env bash
set -euo pipefail

# Galaxy A70 (a70q) forward-port applier for crDroid 17.0.
#
#   ./apply_a70q.sh /path/to/crdroid-17.0
#
# Two things happen:
#   1. device/samsung/sm6150-common (pinned a70q-lineage lineage-22.2) is
#      forward-ported to the Android 17 device-tree API with one patch.
#   2. the crDroid 17 platform patches that are still valid on SM6150/4.14 are
#      applied through patches/apply_patches.sh with PATCH_PROFILE=a70q.
#
# The patch is idempotent: an already patched tree is detected with a reverse
# apply check.

ROOT="${1:-.}"
PDIR="$(cd "$(dirname "$0")" && pwd)"

COMMON_REPO="device/samsung/sm6150-common"
COMMON_PATCH="$PDIR/a70q-sm6150-common-a17-forward-port.patch"

FAILED=()

apply_patch_file() {
  local repo="$1"
  local pf="$2"
  local name
  name="$(basename "$pf")"

  if [ ! -d "$ROOT/$repo/.git" ] && [ ! -f "$ROOT/$repo/.git" ]; then
    echo "[MISS] $repo not synced in $ROOT"
    FAILED+=("$repo (missing)")
    return
  fi
  if git -C "$ROOT/$repo" apply -R --check "$pf" >/dev/null 2>&1; then
    echo "[SKIP] $repo already patched ($name)"
  elif git -C "$ROOT/$repo" apply "$pf" >/dev/null 2>&1; then
    echo "[OK]   $repo ($name)"
  elif git -C "$ROOT/$repo" apply --3way "$pf" >/dev/null 2>&1; then
    echo "[OK3]  $repo (3-way merged $name)"
  else
    echo "[FAIL] $repo did not apply cleanly (review $pf)"
    FAILED+=("$repo:$name")
  fi
}

echo "[*] Forward-porting $COMMON_REPO to the Android 17 device-tree API..."
apply_patch_file "$COMMON_REPO" "$COMMON_PATCH"

echo "[*] Applying compatible crDroid 17 platform patches (profile: a70q)..."
PATCH_PROFILE=a70q "$PDIR/../apply_patches.sh" "$ROOT" "" || FAILED+=("platform (profile a70q)")

if [ "${#FAILED[@]}" -gt 0 ]; then
  echo "[-] Incomplete a70q patch set on: ${FAILED[*]}" >&2
  exit 1
fi

echo "[+] a70q forward-port and compatible Android 17 patches applied cleanly."
