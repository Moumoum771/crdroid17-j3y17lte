#!/usr/bin/env bash
set -euo pipefail

ROOT="${1:-.}"
OPT="${2:-}"
PDIR="$(cd "$(dirname "$0")" && pwd)"

# Device profile. "j3y17lte" is the full Linux 3.18 compatibility set; "a70q"
# only keeps the patches that still make sense on the SM6150/4.14 platform
# (the 3.18-only eBPF, gralloc2/3 and USB-port workarounds are skipped).
PROFILE="${PATCH_PROFILE:-j3y17lte}"

if [ "$PROFILE" = "a70q" ]; then
  PAIRS=(
    "build/soong|build_soong.patch"
    "frameworks/base|frameworks_base.patch"
    "vendor/lineage|vendor_lineage.patch"
  )
else
  PAIRS=(
    "build/soong|build_soong.patch"
    "device/lineage/sepolicy|device_lineage_sepolicy.patch"
    "frameworks/base|frameworks_base.patch"
    "frameworks/native|frameworks_native.patch"
    "packages/apps/Settings|packages_apps_Settings.patch"
    "packages/modules/Connectivity|packages_modules_Connectivity.patch"
    "packages/modules/DnsResolver|packages_modules_DnsResolver.patch"
    "packages/modules/UprobeStats|packages_modules_UprobeStats.patch"
    "system/bpf|system_bpf.patch"
    "system/netd|system_netd.patch"
    "vendor/lineage|vendor_lineage.patch"
  )
fi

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

for item in "${PAIRS[@]}"; do
  repo="${item%%|*}"
  pf="$PDIR/${item##*|}"
  [ -s "$pf" ] || continue
  apply_patch_file "$repo" "$pf"
done

if [ "$OPT" = "--with-lowram-host" ] && [ -d "$PDIR/optional" ]; then
  for p in "$PDIR"/optional/*.patch; do
    [ -s "$p" ] || continue
    apply_patch_file "build/blueprint" "$p"
  done
fi

if [ "${#FAILED[@]}" -gt 0 ]; then
  echo "[-] Incomplete patch set on: ${FAILED[*]}" >&2
  exit 1
fi

echo "[+] All Android 17 / crDroid 17 compatibility patches (${PROFILE}) applied cleanly."
