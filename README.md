# crDroid 17 (Android 17) Port for Samsung Galaxy J3 (2017) SM-J330F (`j3y17lte`)

- **Architecture**: `arm64-v8a` primary + `armeabi-v7a` secondary (`zygote64_32`, `core_64_bit.mk`)
- **Kernel**: `3.18.140` ([Rightcod/android_kernel_samsung_j3y17lte](https://github.com/Rightcod/android_kernel_samsung_j3y17lte)) with BakaSU + SUSFS v2.4.0 + fixed CPU/GPU DVFS + Android 17 backports
- **64-bit Graphics**: Mesa Panfrost GLES 2.0 via `libdrm-kbase` (`r29p0`) + `gralloc.exynos7570` (`64-bit`) mapper + `mapper@2.0` (`frameworks_native.patch`), paired with stock 32-bit `allocator@2.0` + `composer@2.1`
- **Connectivity**: Samsung SCSC `mx140` Wi-Fi/BT (`wlbtd`, `libwifi-hal-slsi`, `libbt-vendor`) + Shannon 310 RIL
- **Storage / Partitions**: Preserves stock `SM-J330F` partition table (`/vendor` inside `/system/vendor`, no separate `VENDOR` partition)

## Galaxy A70 (`a70q`, SM-A705FN) Target

This repository also carries a crDroid 17 port for the Galaxy A70, based on the
`a70q-lineage` `lineage-22.2` device trees, the `samsung-a70q` `lineage-23.0`
vendor blobs and the `a70q-lineage` `upstream` 4.14.357 kernel. The device trees
are forward-ported to the Android 17 API by
[`patches/a70q/`](patches/a70q/README.md); only the platform patches that remain
valid on SM6150/4.14 are applied (see the compatibility table there).

```bash
DEVICE=a70q WORKDIR=/mnt/storage/crdroid-17.0 ./sync_and_build.sh
```

The build only needs what is committed here: `local_manifests/a70q_crdroid17.xml`
(the five upstream repos plus `hardware/samsung` 17.0) and `patches/a70q/`. No
external staging tree is required; the forward-port patch is byte-identical to
the diff of the tree it was developed in.

## GitHub Actions

Two workflows, both device-parameterised:

- [`ci.yml`](.github/workflows/ci.yml) runs on every push/PR (plus weekly, to
  catch upstream drift): `bash -n` on all scripts, LF check on scripts/patches/
  manifests, executable bits on directly invoked scripts, XML parse +
  `git ls-remote` of every manifest project, and `git apply` of the a70q
  forward port (pinned `6fd8cb6`) and the three a70q-profile platform patches
  against live `17.0` HEAD (sparse/blob-filtered clones, ~20 MB).
- [`build.yml`](.github/workflows/build.yml) is manual only
  (`workflow_dispatch`), with `device` (`a70q`/`j3y17lte`/`both`) and `mode`:
  - `analyze` resolves the product config and generates the Soong/Kati graph
    with `--skip-ninja` (no compile). Fits a hosted runner, catches missing
    repos, patch drift, product inheritance, module/VINTF errors.
  - `full` builds the complete ROM + ZIP. Needs a self-hosted runner
    (`[self-hosted, linux, x64]`): a full crDroid 17 build does not fit
    4 vCPU / 16 GiB / 6 h / ~80 GB.

Artifact, ccache and release names are per device
(`<device>-crdroid17-run-<n>`, `crdroid17-<device>-ci-<n>`, `ccache-<device>.tar.zst`).

## Free Cloud CI (`$0`, No Credit Card — CircleCI Free `large.gen2`)

Included: [.circleci/config.yml](.circleci/config.yml) + [.circleci/build_crdroid17.sh](.circleci/build_crdroid17.sh) configured for `ubuntu-2404:current` (`large.gen2`: 4 vCPU, 16 GiB RAM, 150 GB SSD, 5h limit — supported on CircleCI Free without a card). Set the `device` pipeline parameter to `a70q` (default) or `j3y17lte`.
- Reclaims preinstalled VM caches/Docker bloat before sync (hosted runners only; skipped when `RUNNER_ENVIRONMENT=self-hosted`).
- Shallow syncs `crdroidandroid/android` `17.0`, applies the device patch profile, stages prebuilt vendor blobs (a70q) or extracts SM-J330F + 64-bit Panfrost blobs (j3y17lte), then deletes `.repo`, `.git`, and non-build prebuilt payloads.
- Compiles with `USE_CCACHE=0`, `SKIP_ABI_CHECKS=true`, and `CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0` to fit inside `150 GB` and `< 5h`.
- Uploads `crDroidAndroid-*.zip`, `.sha256sum`, `boot.img`, and `recovery.img` to CircleCI Artifacts (and optionally GitHub Releases if `GH_RELEASE_TOKEN` is set in CircleCI Project Settings -> Environment Variables).
- `DEVICE=a70q|j3y17lte .circleci/build_crdroid17.sh sync|analyze|build|collect` works locally on any Linux box too.

## Free Local Build (`$0`, reuses existing `~/lineage-23.2` objects)

```bash
chmod +x patches/apply_patches.sh sync_and_build.sh
./sync_and_build.sh
```

Ensure `WORKDIR` (defaults to `/mnt/storage/crdroid-17.0`) has sufficient free disk space (`>= 120 GB` recommended for full crDroid 17 `out/` alongside shallow checkout; if building with strict disk budget, set `USE_CCACHE=0` and tune `BUILD_JOBS=4`).

## Free Cloud CI (`$0`, No Credit Card — CircleCI Free `large.gen2`)

Included: [.circleci/config.yml](.circleci/config.yml) + [.circleci/build_crdroid17.sh](.circleci/build_crdroid17.sh) configured for `ubuntu-2404:current` (`large.gen2`: 4 vCPU, 16 GiB RAM, 150 GB SSD, 5h limit — supported on CircleCI Free without a card).
- Reclaims preinstalled VM caches/Docker bloat before sync.
- Shallow syncs `crdroidandroid/android` `17.0`, applies Linux `3.18` patches, extracts SM-J330F + 64-bit Panfrost blobs, then deletes `.repo`, `.git`, and non-Linux prebuilt payloads.
- Compiles with `USE_CCACHE=0`, `SKIP_ABI_CHECKS=true`, and `CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0` to fit inside `150 GB` and `< 5h`.
- Uploads `crDroidAndroid-*.zip`, `.sha256sum`, `boot.img`, and `recovery.img` to CircleCI Artifacts (and optionally GitHub Releases if `GH_RELEASE_TOKEN` is set in CircleCI Project Settings -> Environment Variables).
- Pushes no longer start a ROM build; they only run the fast validation workflow. Use `[skip ci]` to skip even that.

## Credits & Upstream Sources
- `ReQoRB` (`lineage-24.0` Exynos 7870 / `3.18.140` Android 17 framework/eBPF/Gralloc2 patches & common SELinux)
- `manoedinata` (`mesa-kbase-j4lte`, `proprietary_vendor_samsung_j4lte` `stock-arm64` MIT 64-bit Panfrost + `gralloc64` on `kbase r29p0`)
- `obedtech0` (`samsung_j3y17lte_dump` `J330FXWS4CUD4` stock Pie Treble dump)
- `asarr22` (`Phantom_kernel_exynos_7570`) & `BakaSU` + `SUSFS v2.4.0`
