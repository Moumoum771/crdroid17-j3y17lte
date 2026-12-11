# Galaxy A70 (`a70q`, SM-A705FN) — crDroid 17.0 port

This directory holds everything needed to build the crDroid 17 (Android 17 /
Lineage 24.0) tree in this repository for the Galaxy A70 instead of the J3.

## Sources

`local_manifests/a70q_crdroid17.xml` pins:

| Path | Repository | Branch | Revision cloned while porting |
|---|---|---|---|
| `device/samsung/a70q` | `a70q-lineage/android_device_samsung_a70q` | `lineage-22.2` | `7a03081` (2025-06-28) |
| `device/samsung/sm6150-common` | `a70q-lineage/android_device_samsung_sm6150-common` | `lineage-22.2` | `6fd8cb6` (2025-06-28) |
| `kernel/samsung/sm6150` | `a70q-lineage/android_kernel_samsung_sm6150` | `upstream` | `04d2cc7bf` (2026-07-10), Linux 4.14.357 |
| `vendor/samsung/a70q` | `samsung-a70q/vendor_samsung_a70q` | `lineage-23.0` | `ce61d97` (2024-02-25) |
| `vendor/samsung/sm6150-common` | `samsung-a70q/vendor_samsung_sm6150-common` | `lineage-23.0` | `affd6fd` (2026-06-29) |
| `hardware/samsung` | `crdroidandroid/android_hardware_samsung` | `17.0` | — |

`device/lineage/sepolicy`, `device/qcom/sepolicy_vndr/legacy-um`,
`hardware/qcom-caf/{common,sm8150/*}`, `hardware/lineage/interfaces` and
`vendor/lineage` already come from the crDroid 17.0 manifest/snippets, so they
are intentionally not duplicated here.

## Device-tree forward port

`a70q-sm6150-common-a17-forward-port.patch` is applied to the pinned
`lineage-22.2` `sm6150-common` tree. It is a single patch (applies with
`git apply`, verified clean against `6fd8cb6`) and contains:

**Android 16 baseline (what the upstream `samsung-a70q` `lineage-23.0` trees do)**
- HIDL `vendor.lineage.livedisplay@2.0` / `vendor.lineage.touch@1.0` are
  replaced by the AIDL `vendor.lineage.livedisplay-service.samsung-sm6150` and
  `vendor.lineage.touch-service.sm6150`; the HIDL entries are removed from
  `manifest.xml`. Lineage 24.0 no longer ships the HIDL lineage HALs.
- `soong_config_set` → `soong_config_set_bool` for `samsungCameraVars`,
  `samsungVibratorVars`, `lineage_health`.
- `TARGET_INIT_VENDOR_LIB` → `$(call soong_config_set,libinit,vendor_init_lib,…)`.
- `TARGET_SURFACEFLINGER_UDFPS_LIB` →
  `$(call soong_config_set,surfaceflinger,udfps_lib,…)`.
- `vendor/lineage/config/device_framework_matrix.xml` dropped from
  `DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE` (the file is gone in 24.0).
- New local `interfaces/widevine_keyprov/1.0` HAL (Samsung provisioning).
- `android.is_aosp=1` on the kernel command line so the Samsung kernel enables
  the AOSP FOD/UDFPS brightness path.

**Android 17 additions**
- `TARGET_USES_ION := true` is replaced by
  `include device/lineage/sepolicy/libion/sepolicy.mk` plus
  `$(call soong_config_set_bool,libion,legacy_impl,true)`. This is mandatory:
  the 4.14 kernel has no dma-buf heaps (`CONFIG_ION=y`, no `CONFIG_DMABUF_HEAPS`),
  so libion must keep the `/dev/ion` backend.
- `PRODUCT_OTA_ENFORCE_VINTF_KERNEL_REQUIREMENTS := false` — Android 17's VINTF
  kernel requirements assume 5.x; this device ships 4.14.
- `TARGET_KERNEL_ARCH` / `TARGET_KERNEL_HEADER_ARCH` dropped (derived from
  `TARGET_ARCH` by the Android 17 kernel build).
- `libcrypto_shim.so`, `libprocessgroup.so` (as product copies) and
  `vendor/lib64/libsqlite.so` are the stock A16 vendor libraries. They are
  present in the `lineage-23.0` vendor trees pinned here, and the A16 tree's
  `libcrypto_shim`/`libprocessgroup` product copies are kept unchanged.

`device/samsung/a70q` needs **no** patch: its `lineage-22.2` and `lineage-23.0`
contents are identical.

Not changed on purpose:
- The device manifest keeps `target-level="5"`. Lineage 24.0 does not require a
  bump (e.g. `r8q` has no target-level at all); the `sm7125` bump to 7 is a
  device-specific choice.
- `BOARD_NAME` / `mkbootimg --board` are kept; AOSP mkbootimg still accepts
  `--board` and the SM-A705 bootloader was flashed that way on 22.2.
- The old `Android.mk` mountpoint rules and WLAN symlinks are kept;
  `ALL_DEFAULT_INSTALLED_MODULES` still exists in the Android 17 build system.

## Compatibility of the existing `patches/*.patch` set

The repository still carries the Linux 3.18 patch set for `j3y17lte`. Triage for
SM6150 / 4.14:

| Patch | Included for a70q | Why |
|---|---|---|
| `build_soong.patch` (disable `scs`) | **yes** | `a70q_defconfig` has `CONFIG_SHADOW_CALL_STACK` **not set** (`CONFIG_ARCH_SUPPORTS_SHADOW_CALL_STACK=y` only). Any SCS-compiled module would crash; the patch is a no-op when nothing enables SCS. |
| `frameworks_base.patch` | **yes** | The `Bitmap_createFromParcel` mmap fallback is only used when `mmap()` fails (harmless on ION). The `layout-v36` Expressive action-button fixes are generic Android 17 UI fixes, not 3.18-specific. |
| `vendor_lineage.patch` | **yes** | `ro.debuggable=1` in userdebug; unrelated to the SoC. |
| `frameworks_native.patch` | no | Forces the `gralloc2/gralloc3` mappers and bypasses `requireMapper4()`. A70q uses QCOM gralloc 4 through the crDroid `sm8150` display HAL; applying this would break graphics allocation. |
| `system_bpf.patch` | no | Guarded by `Linux < 4.9 || !CONFIG_BPF_SYSCALL`. Kernel 4.14.357 has `CONFIG_BPF=y`, `CONFIG_BPF_SYSCALL=y`, `CONFIG_BPF_JIT_ALWAYS_ON=y`, so the patch is a dead branch. |
| `packages_modules_UprobeStats.patch` | no | Same `< 4.9` / `!CONFIG_BPF_SYSCALL` guard. |
| `packages_modules_Connectivity.patch` | no | Same guard for `NetBpfLoad` / `BpfNetMaps`, plus `isLegacyPre49Dns()` for the DNS resolver. Dead on 4.14. |
| `packages_modules_DnsResolver.patch` | no | Only removes the `if (ADnsHelper_init()) abort();` debug abort. The 4.14 kernel/4.14-compatible netd already initialises successfully (LineageOS 22.2 boots on this device with the abort in place). |
| `system_netd.patch` | no | Drops `POSIX_SPAWN_CLOEXEC_DEFAULT`; that is a bionic flag, not a kernel feature, and the 3.18 workaround is unnecessary here. |
| `packages_apps_Settings.patch` | no | USB-C port fallback for devices with no `android.hardware.usb` HAL. The a70q manifest ships `android.hardware.usb@1.1-service.wahoo`, so `UsbManager.getPorts()` is not empty and the fallback never triggers. |
| `device_lineage_sepolicy.patch` | no | Grants `updater_app` raw `/dev/ion` ioctls. Android 17's `device/lineage/sepolicy/libion` (now included by the forward-port patch) already gives every app domain `r_file_perms` on `ion_device`, and there is no `allowxperm` restriction on that pair. |
| `patches/optional/0001-blueprint-limit-parallelism.patch` | no | Low-RAM host workaround only. |

`apply_patches.sh` therefore takes a profile: `PATCH_PROFILE=a70q` applies only
`build_soong`, `frameworks_base` and `vendor_lineage`.

## Build

```bash
DEVICE=a70q WORKDIR=/mnt/storage/crdroid-17.0 ./sync_and_build.sh
```

or, after a manual `repo sync` with `local_manifests/a70q_crdroid17.xml`:

```bash
patches/a70q/apply_a70q.sh /mnt/storage/crdroid-17.0
source build/envsetup.sh && breakfast a70q userdebug && mka bacon
```

The `samsung-a70q` `lineage-23.0` vendor repositories are already populated with
blobs, so no `extract-files` step and no stock firmware dump is needed.

## What was verified while porting

- `a70q-sm6150-common-a17-forward-port.patch` applies cleanly to a pristine
  `6fd8cb6` `sm6150-common` checkout with an LF working tree; `apply_a70q.sh`
  prints `[OK]` on the first run and `[SKIP]` on the second.
- `local_manifests/a70q_crdroid17.xml` parses and resolves all six projects.
- `bash -n` passes on `sync_and_build.sh`, `patches/apply_patches.sh` and
  `patches/a70q/apply_a70q.sh`.
- The ION wiring matches the LineageOS 24.0 `sm7125-common` tree exactly:
  `include device/lineage/sepolicy/libion/sepolicy.mk` in
  `BoardConfigCommon.mk` plus
  `$(call soong_config_set_bool,libion,legacy_impl,true)` in `common.mk`.
  crDroid 17.0's `default.xml` already pins `system/memory/libion` to
  `LineageOS/android_system_memory_libion`, so the `ion_legacy.c` /
  `include_legacy` branch is available to select.
- `hardware/samsung` 17.0 provides every module the patched tree requests
  (`android.hardware.health-service.samsung[-recovery]`,
  `android.hardware.sensors-service.samsung-multihal`,
  `android.hardware.vibrator-service.samsung`, the legacy camera provider 2.4,
  fingerprint, `android.hardware.keymaster@4.0-service.samsung`,
  `libudfps_extension.samsung`, `SamsungDAP`, `SamsungDoze`).
- The `lineage_health` soong config keys are consumed by
  `vendor.lineage.health-service.default` in `hardware/lineage/interfaces`
  (also part of the crDroid 17.0 manifest), so charging control stays wired.
- The pinned `samsung-a70q` `lineage-23.0` vendor trees contain
  `libcrypto_shim.so`, `libprocessgroup.so`, `libsqlite.so` (installed by the
  generated vendor makefile), the widevine stack
  (`vendor/lib/libwvhidl.so`, `vendor/lib/mediadrm/libwvdrmengine.so`) and the
  keyprov service declared in `manifest.xml`.

Not verified: any compile. The platform patches in the `a70q` profile
(`build_soong`, `frameworks_base`, `vendor_lineage`) are only triaged here —
they are applied against a real crDroid 17.0 tree for the first time during the
first build.

## Known risks / unverified

This port was assembled **without an Android build environment** (the machine
running the port is Windows; the repository builds on Linux/CI). Nothing below
has been compiled yet:

1. **Kernel vs. Android 17 clang.** `a70q_defconfig` sets
   `TARGET_KERNEL_CLANG_COMPILE := true`; the kernel is 4.14.357 merged in
   July 2026. It is expected to build with the crDroid 17 prebuilt clang, but
   4.14 trees often need small `-Wno-*`/`LLVM=1` fixups. This is the most
   likely first build failure.
2. **Widevine / BoringSSL shim.** The pinned `samsung-a70q` `lineage-23.0`
   vendor trees ship the A16-era widevine stack: `vendor/lib/libwvhidl.so`,
   `vendor/lib/mediadrm/libwvdrmengine.so`, `libcrypto_shim.so` (the BoringSSL
   `CBS_*` shim), and the
   `vendor.samsung.hardware.security.widevine.keyprov@1.0-service` /
   `wvkprov` pair that the device tree declares. If DRM still fails at runtime,
   the remaining fallback is a fresh `extract-files` run against a stock
   `A705FNXXU5DWB4` dump with the forward-port patch applied.
3. **VINTF.** HIDL `android.hardware.*` blobs (camera, audio, GNSS, RIL) are
   still used; crDroid 17 keeps HIDL support, but `checkvintf` may warn about
   legacy HAL versions. Warnings are expected, hard failures would show up in
   the first build.
4. **Camera extras.** The A16 vendor cleanup that produced the `lineage-23.0`
   repositories dropped 18 blobs that the `lineage-22.2` tree still shipped
   (`libarcsoft_stereodistancemeasure`, `libhigh_dynamic_range*`,
   `libBeauty_v4.camera.samsung`, `libcacertclient`, the QCC/QDMA file agents,
   `libantradio`, ...). The A16/A17 device tree does not reference them and the
   `lineage-23.0` repositories are generated from that device tree, so this is
   expected. A missing live-focus/stereo camera feature would point here; the
   `lineage-22.2` vendor trees are a superset for those files.

## Verification checklist for the first build

- `repo sync` completes and `device/samsung/sm6150-common` is at `6fd8cb6`.
- `patches/a70q/apply_a70q.sh` prints `[OK]` for the forward port and for the
  three platform patches, and `breakfast a70q userdebug` accepts the device.
- `out/target/product/a70q/vendor/bin/hw/vendor.lineage.livedisplay-service.samsung-sm6150`
  and `vendor.lineage.touch-service.sm6150` exist (AIDL HALs picked up).
- `out/target/product/a70q/vendor/lib64/libion.so` is the legacy implementation
  (uses `/dev/ion`), not the dmabuf-heap one.
- `boot.img` contains a 4.14.357 kernel built with clang and the
  `android.is_aosp=1` cmdline.
