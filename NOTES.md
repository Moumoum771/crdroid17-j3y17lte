# Handoff / working notes — crDroid 17 for a70q (and j3y17lte)

Updated: 2026-12-12. Observations are stated as facts; open questions are marked
as such. Keep this file current when stopping mid-work.

## Goal

Build crDroid 17.0 (Android 17 / LineageOS 24.0) for the Galaxy A70
(`a70q`, SM-A705FN) from this repo only, and keep the legacy SM-J330F
(`j3y17lte`) target working. Everything must run from a fresh clone: no
external staging tree, no local blobs.

## What is here

| Path | Purpose |
| --- | --- |
| `local_manifests/a70q_crdroid17.xml` | a70q: `a70q-lineage` device trees (`lineage-22.2`), `a70q-lineage` kernel (`upstream`, 4.14.357), `samsung-a70q` vendor blobs (`lineage-23.0`), `crdroidandroid/android_hardware_samsung` (`17.0`) |
| `local_manifests/j3y17lte_crdroid17.xml` | j3y17lte: existing target, unchanged |
| `patches/a70q/a70q-sm6150-common-a17-forward-port.patch` | forward-ports `sm6150-common` from the A15 device-tree API to A17 |
| `patches/a70q/apply_a70q.sh` | idempotent applier (reverse-check → apply → 3-way) + `PATCH_PROFILE=a70q` |
| `patches/a70q/README.md` | source table, compatibility table, risks, first-build checklist |
| `patches/apply_patches.sh` | `PATCH_PROFILE=a70q|j3y17lte` |
| `.circleci/build_crdroid17.sh` | CI/local driver: `prep`, `sync`, `analyze`, `build`, `collect`; `DEVICE=a70q|j3y17lte` |
| `.circleci/select_volume.sh` | picks `/mnt` vs runner temp, exports `WORKDIR`/`ARTIFACTS_DIR`/ccache/swap |
| `.circleci/config.yml` | CircleCI pipeline, `device` parameter |
| `.github/workflows/ci.yml` | fast validation (push/PR + weekly) |
| `.github/workflows/build.yml` | `workflow_dispatch` only: `analyze` (hosted) / `full` (self-hosted) |
| `sync_and_build.sh` | local orchestrator, `DEVICE`-aware |

## Verified (facts)

- `patches/a70q/*` forward-port is byte-identical to the diff of the tree it was
  developed in; applies cleanly to `sm6150-common` `6fd8cb6` (lineage-22.2 tip).
- The three a70q-profile platform patches (`build_soong.patch`,
  `frameworks_base.patch`, `vendor_lineage.patch`) `git apply --check` cleanly
  against live crDroid `17.0` HEAD of `android_build_soong`,
  `android_frameworks_base`, `android_vendor_crdroid`.
- All manifest projects/revisions resolve (`git ls-remote`) for both manifests.
- a70q device tree content is identical between `lineage-22.2` and
  `lineage-23.0`; only `.git` metadata differs.
- `bash -n` and `shellcheck -S error` clean on all scripts; `actionlint` clean
  on both workflows.
- GitHub Actions runs: `48960300368` and `48960517394` (Validate) green.

## GitHub Actions behaviour

- Push/PR runs `ci.yml` only: script syntax, LF endings, executable bits, patch
  parse, manifest XML + `git ls-remote`, forward port vs pinned commit, three
  platform patches vs live HEAD (sparse clones, ~18 MB, <30 s).
- `build.yml` never runs on push. `mode=analyze` runs on `ubuntu-24.04`
  (prep → sync → `mka --skip-ninja bacon`), `mode=full` defaults to
  `[self-hosted, linux, x64]`; no self-hosted runner is registered yet, so a
  `full` dispatch would queue indefinitely until one is.
- `prep` skips host-VM reclaim, zram/swap configuration and `swapoff` when
  `RUNNER_ENVIRONMENT=self-hosted` (avoids destroying a real machine).

## Outstanding

- First hosted `analyze` run for a70q: dispatched 48960626155. Open question:
  does the ~60 GiB sync + `--skip-ninja` fit 4 vCPU / 6 h and the hosted disk?
  Dual-ABI means 32-bit arm VNDK/WebView prebuilts are *not* truncated for
  a70q (they are for j3y17lte).
- No full ROM build has ever been run for either device on CI. That needs a
  self-hosted runner (disk >= 200 GiB, 8+ threads).
- `j3y17lte` still uses the older 3.18 patch set; its patches were not
  re-verified against live HEAD in `ci.yml` (only a70q-profile patches are).

## Notes from the previous phase (kept for reference)

- Vendor blobs moved from `samsung-a70q` `lineage-22.2` to `lineage-23.0`
  because the 22.2 set predates the A16 cleanup and lacks
  `libcrypto_shim.so`, `libprocessgroup.so` and `vendor/lib64/libsqlite.so`.
- `hardware/samsung` must be crDroid `17.0`; the `lineage-22.2` copy lacks the
  Soong config namespaces the A17 trees use.
- A17 migration items applied by the forward port: `TARGET_USES_ION` →
  `include device/lineage/sepolicy/libion/sepolicy.mk` +
  `soong_config_set_bool,libion,legacy_impl,true` (kernel only has ION, no
  dma-buf heaps), `PRODUCT_OTA_ENFORCE_VINTF_KERNEL_REQUIREMENTS := false`,
  drop `TARGET_KERNEL_ARCH`/`TARGET_KERNEL_HEADER_ARCH`.
- Skipped deliberately: `frameworks_native` gralloc2/3, the 3.18 BPF patches,
  `DnsResolver`, `system_netd`, `Settings` USB port, `device_lineage_sepolicy`
  ion (redundant with libion sepolicy).
