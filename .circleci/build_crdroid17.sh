#!/usr/bin/env bash
set -euo pipefail

# CI builder for crDroid 17.0 (Android 17 / Lineage 24.0).
# Targets GitHub Actions ubuntu-24.04 (4 vCPU, 16 GiB, 6h limit) and CircleCI.
#
#   DEVICE=a70q     .circleci/build_crdroid17.sh sync|analyze|build|collect
#   DEVICE=j3y17lte .circleci/build_crdroid17.sh sync|build|collect
#
# a70q (default) is the Galaxy A70: dual-ABI, 4.14 kernel built with clang,
# prebuilt vendor blobs from samsung-a70q lineage-23.0.
# j3y17lte is the legacy SM-J330F target: arm64-only, GCC 4.9 kernel, blobs
# extracted from a stock dump.

META_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKDIR="${WORKDIR:-${HOME}/crdroid-17.0}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${HOME}/artifacts}"
BUILD_VARIANT="${BUILD_VARIANT:-userdebug}"
BUILD_JOBS="${BUILD_JOBS:-1}"
SYNC_JOBS="${SYNC_JOBS:-6}"
CLEAN_DEBUG_SYMBOLS="${CLEAN_DEBUG_SYMBOLS:-true}"
DEVICE="${DEVICE:-a70q}"

case "${DEVICE}" in
    a70q)
        DEVICE_MANIFEST="a70q_crdroid17.xml"
        ARM64_ONLY="${ARM64_ONLY:-false}"
        EXTRACT_BLOBS="${EXTRACT_BLOBS:-false}"
        NEEDS_GCC49_KERNEL="${NEEDS_GCC49_KERNEL:-false}"
        # sm6150-common is patched with git apply, so its .git must survive.
        KEEP_GIT_REPOS="device/samsung/sm6150-common"
        ;;
    j3y17lte)
        DEVICE_MANIFEST="j3y17lte_crdroid17.xml"
        ARM64_ONLY="${ARM64_ONLY:-true}"
        EXTRACT_BLOBS="${EXTRACT_BLOBS:-true}"
        NEEDS_GCC49_KERNEL="${NEEDS_GCC49_KERNEL:-true}"
        KEEP_GIT_REPOS=""
        ;;
    *)
        echo "[-] Unsupported DEVICE '${DEVICE}' (expected a70q or j3y17lte)" >&2
        exit 2
        ;;
esac
# Read by prune_git_for_unpatched_repos (python3) to keep repos that get patched.
export KEEP_GIT_REPOS

ACTIVE_CLANG=""
DEFAULT_CLANG=""
RS_CLANG="clang-3289846"
RELEASE_CLANGS=""
ACTIVE_RUST=""

show_disk() {
    echo "=== Disk usage ($1) ==="
    df -h / /mnt "${WORKDIR}" 2>/dev/null || df -h /
}

# GitHub-hosted runners ship ~30-40 GiB of unrelated toolchains/caches. Reclaim
# them before the sync. Only for ephemeral hosted VMs: on a self-hosted runner
# this would delete the host's JVMs, Android SDK, Docker state and package cache.
reclaim_hosted_vm() {
    echo "[*] Reclaiming preinstalled VM bloat safely..."
    while sudo fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; do
        sleep 2
    done
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l dpkg --configure -a 2>/dev/null || true
    for pkg in google-cloud-cli azure-cli google-chrome-stable firefox; do
        if ! sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get purge -y "${pkg}" 2>/dev/null; then
            sudo rm -f "/var/lib/dpkg/info/${pkg}."* 2>/dev/null || true
            sudo dpkg --remove --force-remove-reinstreq "${pkg}" 2>/dev/null || true
        fi
    done
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get autoremove -y --purge 2>/dev/null || true

    echo "[*] Stopping heavy unused CI services..."
    sudo systemctl stop docker docker.socket containerd 2>/dev/null || true
    sudo docker system prune -af --volumes 2>/dev/null || true
    sudo rm -rf \
        /var/lib/docker/* \
        /var/lib/containerd/* \
        /var/lib/snapd/cache/* \
        /usr/share/dotnet \
        /usr/share/swift \
        /usr/local/lib/android \
        /usr/local/.ghcup \
        /usr/local/share/chromium \
        /opt/android* \
        /opt/ghc \
        /opt/hostedtoolcache \
        /opt/pipx* \
        /usr/lib/google-cloud-sdk \
        /usr/local/aws-cli \
        /usr/local/aws-sam-cli \
        /usr/local/julia* \
        /opt/google/chrome \
        "${HOME}/.pyenv" \
        "${HOME}/.nvm" \
        "${HOME}/.rbenv" \
        "${HOME}/.sdkman" \
        "${HOME}/.cache/"* \
        "${HOME}/.ccache" \
        /opt/circleci/.pyenv \
        /opt/circleci/.nvm \
        /opt/circleci/.rbenv \
        /usr/local/go \
        /usr/local/lib/node_modules \
        /usr/local/share/boost \
        /usr/local/share/powershell \
        /usr/local/share/vcpkg \
        /usr/share/miniconda \
        /usr/lib/jvm \
        /usr/share/gradle* \
        /usr/share/kotlinc* \
        /opt/az \
        /opt/mssql-tools* \
        /opt/codeql* \
        /root/.rustup \
        /root/.cargo \
        "${HOME}/.rustup" \
        "${HOME}/.cargo" \
        /usr/lib/llvm-* \
        /usr/share/doc/* \
        /usr/share/man/* \
        /root/.cache/* || true

    sudo swapoff -a 2>/dev/null || true
    sudo rm -f /swapfile /swap.img /mnt/swapfile 2>/dev/null || true
    sudo journalctl --vacuum-time=1m 2>/dev/null || true
}

prep() {
    echo "=== Host specs ==="
    nproc
    free -h
    show_disk "initial"

    if [ "${RUNNER_ENVIRONMENT:-github-hosted}" != "self-hosted" ]; then
        reclaim_hosted_vm
    else
        echo "[*] Self-hosted runner: skipping VM reclaim (keeps host toolchains and caches)."
        sudo swapoff -a 2>/dev/null || true
    fi

    mkdir -p "${WORKDIR}"
    # Swap tuning is for the 16 GiB hosted VMs. On a self-hosted runner only do
    # it when SWAP_FILE was set explicitly, so the host's own swap is untouched.
    local do_swap=true
    if [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ] && [ -z "${SWAP_FILE:-}" ]; then
        do_swap=false
        echo "[*] Self-hosted runner: keeping host swap/zram as configured (set SWAP_FILE to override)."
    fi

    local swap_file="${SWAP_FILE:-/swapfile}"
    local swap_dir swap_dev work_dev avail_gb swap_gb=0
    swap_dir="$(dirname "${swap_file}")"
    swap_dev="$(stat -c '%d' "${swap_dir}" 2>/dev/null || echo 1)"
    work_dev="$(stat -c '%d' "${WORKDIR}" 2>/dev/null || echo "${swap_dev}")"
    avail_gb="$(df -BG --output=avail "${swap_dir}" 2>/dev/null | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1+0}' || echo 0)"
    if [ "${do_swap}" = "true" ]; then
        if [ "${swap_dev}" != "${work_dev}" ]; then
            if [ "${avail_gb}" -ge 30 ]; then
                swap_gb=14
            elif [ "${avail_gb}" -ge 20 ]; then
                swap_gb=10
            fi
        else
            if [ "${avail_gb}" -ge 100 ]; then
                swap_gb=14
            elif [ "${avail_gb}" -ge 85 ]; then
                swap_gb=12
            elif [ "${avail_gb}" -ge 70 ]; then
                swap_gb=8
            fi
        fi

        # Keep zram compact (3G) so compressed pages never starve kernel/runner RAM,
        # spilling cold compiler/Soong pages onto SSD swapfile.
        echo "[*] Configuring 3G zram (p=100) + ${swap_gb}G SSD backup swap at ${swap_file} (avail=${avail_gb}G, p=10)..."
        if sudo modprobe zram num_devices=1 2>/dev/null; then
            ZDEV="$(sudo zramctl --find --size 3G --algorithm zstd 2>/dev/null \
                || sudo zramctl --find --size 3G --algorithm lz4 2>/dev/null \
                || sudo zramctl --find --size 3G 2>/dev/null || true)"
            if [ -n "${ZDEV}" ]; then
                sudo mkswap "${ZDEV}" >/dev/null 2>&1 && sudo swapon -p 100 "${ZDEV}" 2>/dev/null || true
            fi
        fi
        if [ "${swap_gb}" -gt 0 ]; then
            for method in fallocate dd; do
                if [ "${method}" = "fallocate" ]; then
                    sudo fallocate -l "${swap_gb}G" "${swap_file}" 2>/dev/null || continue
                else
                    sudo dd if=/dev/zero of="${swap_file}" bs=1M count="$((swap_gb * 1024))" status=none 2>/dev/null || break
                fi
                if sudo chmod 600 "${swap_file}" && sudo mkswap "${swap_file}" >/dev/null 2>&1 && sudo swapon -p 10 "${swap_file}" 2>/dev/null; then
                    break
                fi
                sudo rm -f "${swap_file}"
            done
        fi
        sudo sysctl -w vm.swappiness=80 vm.page-cluster=0 vm.vfs_cache_pressure=200 vm.min_free_kbytes=131072 >/dev/null 2>&1 || true
    fi
    swapon --show || true
    free -h

    echo "[*] Installing AOSP / LineageOS / extract-utils build dependencies..."
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get update
    NCURSES_PKGS=(libncurses-dev)
    if apt-cache show libncurses5 >/dev/null 2>&1; then
        NCURSES_PKGS+=(libncurses5 libncurses5-dev lib32ncurses5-dev)
    else
        NCURSES_PKGS+=(libncurses6)
    fi
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y --no-install-recommends \
        bc bison build-essential ccache curl flex g++-multilib gcc-multilib \
        git git-lfs gnupg gperf imagemagick lib32readline-dev \
        lib32z1-dev libelf-dev liblz4-tool \
        libsdl1.2-dev libssl-dev libxml2 libxml2-utils lzop patchelf \
        pngcrush python-is-python3 python3 rclone rsync schedtool squashfs-tools \
        unzip xsltproc zip zlib1g-dev zstd "${NCURSES_PKGS[@]}"
    sudo apt-get clean
    sudo rm -rf /var/lib/apt/lists/*

    # Reinstall a minimal JDK (reclaim_hosted_vm purged /usr/lib/jvm).
    # jvmcache needs a system JDK for passthrough when the AOSP prebuilt isn't
    # yet available (e.g. during analyze before sync completes).
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get update
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y --no-install-recommends \
        openjdk-17-jdk-headless 2>/dev/null || true
    sudo apt-get clean
    sudo rm -rf /var/lib/apt/lists/*

    if ! command -v rclone >/dev/null 2>&1; then
        echo "[*] Installing rclone static binary..."
        mkdir -p "${HOME}/bin"
        curl -fsSL https://downloads.rclone.org/rclone-current-linux-amd64.zip -o /tmp/rclone.zip
        unzip -q -j /tmp/rclone.zip "*/rclone" -d "${HOME}/bin"
        chmod +x "${HOME}/bin/rclone"
        rm -f /tmp/rclone.zip
    fi

    echo "[*] Installing repo tool..."
    mkdir -p "${HOME}/bin"
    curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "${HOME}/bin/repo"
    chmod a+x "${HOME}/bin/repo"
    git lfs install || true

    # --- jvmcache (optional; degrades gracefully if unavailable) ---
    echo "[*] Installing jvmcache..."
    local jvmcache_dir="${HOME}/.jvmcache"
    mkdir -p "${jvmcache_dir}/bin"
    local jvmcache_ok=false
    if [ ! -x "${jvmcache_dir}/jvmcache" ]; then
        # Try prebuilt release first
        local jvmcache_url="https://github.com/rmp22/jvmcache/releases/latest/download/jvmcache-linux-amd64"
        if curl -fsSL "${jvmcache_url}" -o "${jvmcache_dir}/jvmcache" 2>/dev/null && [ -s "${jvmcache_dir}/jvmcache" ]; then
            jvmcache_ok=true
        else
            rm -f "${jvmcache_dir}/jvmcache"
            # Fall back to source build (needs rust toolchain)
            echo "[!] No prebuilt jvmcache release found; attempting source build..."
            sudo apt-get update 2>/dev/null || true
            if sudo apt-get install -y --no-install-recommends rustc cargo 2>/dev/null; then
                git clone --depth=1 https://github.com/rmp22/jvmcache.git /tmp/jvmcache-src 2>/dev/null || true
                if (cd /tmp/jvmcache-src && cargo build --release 2>/dev/null); then
                    cp /tmp/jvmcache-src/target/release/jvmcache "${jvmcache_dir}/jvmcache"
                    jvmcache_ok=true
                fi
                rm -rf /tmp/jvmcache-src
            else
                echo "[!] Could not install Rust toolchain; skipping jvmcache (ccache will still work)."
            fi
        fi
    else
        jvmcache_ok=true
    fi

    if [ "${jvmcache_ok}" = "true" ] && [ -x "${jvmcache_dir}/jvmcache" ]; then
        chmod +x "${jvmcache_dir}/jvmcache"
        # Create shim scripts that AOSP's ALTERNATE_* vars invoke
        for tool in javac kotlinc kapt d8 r8; do
            cat > "${jvmcache_dir}/bin/${tool}" << SHIM
#!/bin/sh
exec "${jvmcache_dir}/jvmcache" -k "\${JVMCACHE_DIR:-${HOME}/.cache/jvmcache}" -- ${tool} "\$@"
SHIM
            chmod +x "${jvmcache_dir}/bin/${tool}"
        done
        export JVMCACHE_DIR="${HOME}/.cache/jvmcache"
        export JVMCACHE_MAXSIZE=3072
        mkdir -p "${JVMCACHE_DIR}"
        echo "[*] jvmcache ready at ${jvmcache_dir}/ (cache: ${JVMCACHE_DIR}, max=${JVMCACHE_MAXSIZE}MB)"
    else
        echo "[!] jvmcache unavailable; continuing without it (ccache only)."
        export JVMCACHE_DIR=""
    fi

    show_disk "after-prep"
}

sync_batch() {
    local desc="$1"
    shift
    [ "$#" -gt 0 ] || return 0
    echo "[*] Syncing ${desc} ($# projects, jobs=${SYNC_JOBS})..."
    if ! repo sync -c -j"${SYNC_JOBS}" --no-clone-bundle --no-tags --force-sync "$@"; then
        echo "[!] ${desc} hit transient error, retrying with -j3..."
        repo sync -c -j3 --no-clone-bundle --no-tags --force-sync "$@"
    fi
}

detect_active_toolchains() {
    ACTIVE_CLANG="$(ANDROID_BUILD_TOP="${WORKDIR}" python3 "${WORKDIR}/build/soong/scripts/get_clang_version.py" 2>/dev/null || true)"
    DEFAULT_CLANG="$(awk -F'"' '/ClangDefaultVersion[[:space:]]*=/{print $2; exit}' "${WORKDIR}/build/soong/cc/config/global.go" 2>/dev/null || true)"
    RS_CLANG="$(awk -F'"' '/"RSClangVersion",[[:space:]]*"/{print $4; exit}' "${WORKDIR}/build/soong/cc/config/global.go" 2>/dev/null || echo "clang-3289846")"
    TARGET_REL="$(awk -F'=' '/^aosp_target_release=/{print $2; exit}' "${WORKDIR}/vendor/lineage/vars/aosp_target_release" 2>/dev/null || true)"
    RELEASE_CLANGS=""
    if [ -n "${TARGET_REL}" ]; then
        RELEASE_CLANGS="$(grep -hoE 'clang-r[0-9a-zA-Z]+' \
            "${WORKDIR}/vendor/lineage/release/flag_values/${TARGET_REL}/RELEASE_BUILD_CLANG_VERSION.textproto" \
            2>/dev/null | sort -u | tr '\n' ' ' || true)"
        if [ -z "${RELEASE_CLANGS// }" ]; then
            RELEASE_CLANGS="$(grep -hoE 'clang-r[0-9a-zA-Z]+' \
                "${WORKDIR}/build/release/flag_values/${TARGET_REL}/RELEASE_BUILD_CLANG_VERSION.textproto" \
                2>/dev/null | sort -u | tr '\n' ' ' || true)"
        fi
    fi
    if [ -z "${RELEASE_CLANGS// }" ]; then
        RELEASE_CLANGS="$(grep -hoE 'clang-r[0-9a-zA-Z]+' \
            "${WORKDIR}/build/release/flag_values/trunk_staging/RELEASE_BUILD_CLANG_VERSION.textproto" \
            "${WORKDIR}/vendor/lineage/release/flag_values"/*/RELEASE_BUILD_CLANG_VERSION.textproto \
            2>/dev/null | sort -u | tr '\n' ' ' || true)"
    fi
    ACTIVE_RUST="$(awk -F'"' '/RustDefaultVersion[[:space:]]*=/{print $2; exit}' "${WORKDIR}/build/soong/rust/config/global.go" 2>/dev/null || true)"
    echo "[*] Active toolchains: target_release=[${TARGET_REL:-unknown}] clang=[${ACTIVE_CLANG} ${DEFAULT_CLANG} rs=${RS_CLANG} rel=(${RELEASE_CLANGS})], rust=[${ACTIVE_RUST}]"
}

prune_unused_toolchains() {
    local clang_dir="${WORKDIR}/prebuilts/clang/host/linux-x86"
    if [ -d "${clang_dir}" ] && { [ -n "${ACTIVE_CLANG}" ] || [ -n "${DEFAULT_CLANG}" ]; }; then
        local keep_found=false
        for c in "${ACTIVE_CLANG}" "${DEFAULT_CLANG}"; do
            [ -n "${c}" ] && [ -d "${clang_dir}/${c}" ] && keep_found=true
        done
        if [ "${keep_found}" = "true" ]; then
            for d in "${clang_dir}"/clang-*; do
                [ -d "${d}" ] || continue
                local b keep=false
                b="$(basename "${d}")"
                if [ "${b}" = "clang-stable" ] || [ "${b}" = "${ACTIVE_CLANG}" ] || [ "${b}" = "${DEFAULT_CLANG}" ] || [ "${b}" = "${RS_CLANG}" ]; then
                    keep=true
                elif [ -n "${RELEASE_CLANGS}" ] && grep -qw "${b}" <<<"${RELEASE_CLANGS}"; then
                    keep=true
                fi
                [ "${keep}" = "true" ] && continue
                echo "[*] Pruning unused clang toolchain ${b}..."
                find "${d}" -type f -size +256k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                    -exec truncate -s 0 {} + 2>/dev/null || true
            done
        fi
    fi

    if [ -n "${ACTIVE_RUST}" ] && [ -d "${WORKDIR}/prebuilts/rust/linux-x86/${ACTIVE_RUST}" ]; then
        for d in "${WORKDIR}/prebuilts/rust/linux-x86"/[0-9]*; do
            [ -d "${d}" ] || continue
            [ "$(basename "${d}")" = "${ACTIVE_RUST}" ] && continue
            find "${d}" -type f -size +256k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                -exec truncate -s 0 {} + 2>/dev/null || true
        done
    fi
}

prune_git_for_unpatched_repos() {
    echo "[*] Pruning .git & .repo/project-objects for already-synced unpatched repos..."
    python3 - "${WORKDIR}" << 'PY'
import os, shutil, sys
from pathlib import Path

workdir = Path(sys.argv[1]).resolve()
keep_git_repos = {
    "build/soong",
    "build/blueprint",
    "build/release",
    "device/lineage/sepolicy",
    "frameworks/base",
    "frameworks/native",
    "packages/apps/Settings",
    "packages/modules/Connectivity",
    "packages/modules/DnsResolver",
    "packages/modules/UprobeStats",
    "system/bpf",
    "system/netd",
    "vendor/lineage",
}
keep_git_repos.update(
    p for p in os.environ.get("KEEP_GIT_REPOS", "").split() if p
)

proj_root = workdir / ".repo" / "projects"
obj_root = workdir / ".repo" / "project-objects"

removed_work_git = 0
if proj_root.is_dir():
    for git_dir in list(proj_root.rglob("*.git")):
        if not git_dir.is_dir():
            continue
        rel = str(git_dir.relative_to(proj_root))
        if not rel.endswith(".git"):
            continue
        proj_rel = rel[:-4]
        if proj_rel in keep_git_repos:
            continue
        wt_git = workdir / proj_rel / ".git"
        if wt_git.is_symlink() or wt_git.is_file():
            wt_git.unlink(missing_ok=True)
            removed_work_git += 1
        elif wt_git.is_dir():
            shutil.rmtree(wt_git, ignore_errors=True)
            removed_work_git += 1
        shutil.rmtree(git_dir, ignore_errors=True)

# Only keep object stores still referenced by remaining kept .repo/projects entries.
keep_objs = set()
if proj_root.is_dir():
    for git_dir in proj_root.rglob("*.git"):
        if not git_dir.is_dir():
            continue
        objs = git_dir / "objects"
        if objs.exists():
            keep_objs.add(objs.resolve())
        alt = objs / "info" / "alternates"
        if alt.is_file():
            for line in alt.read_text(errors="ignore").splitlines():
                raw = line.strip()
                if raw and not raw.startswith("#"):
                    p = Path(raw) if Path(raw).is_absolute() else (alt.parent.parent / raw)
                    if p.exists():
                        keep_objs.add(p.resolve())

removed_obj_stores = 0
if obj_root.is_dir():
    for objs_dir in list(obj_root.rglob("objects")):
        if objs_dir.is_dir() and objs_dir.parent.name.endswith(".git"):
            if objs_dir.resolve() not in keep_objs:
                shutil.rmtree(objs_dir.parent, ignore_errors=True)
                removed_obj_stores += 1

print(f"[*] Pruned {removed_work_git} repo .git links and {removed_obj_stores} .repo/project-objects stores.")
PY
}

prune_prebuilts_bloat() {
    prune_git_for_unpatched_repos
    prune_unused_toolchains

    while IFS= read -r -d '' dir; do
        find "${dir}" -type f -size +16k \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done < <(find "${WORKDIR}/prebuilts" -maxdepth 6 -type d \( -iname "*darwin*" -o -iname "*windows*" \) -print0 2>/dev/null || true)

    for extra in \
        "${WORKDIR}/prebuilts/remoteexecution-client" \
        "${WORKDIR}/prebuilts/android-emulator" \
        "${WORKDIR}/prebuilts/qemu-kernel" \
        "${WORKDIR}/prebuilts/clang/kernel"; do
        [ -d "${extra}" ] || continue
        find "${extra}" -type f -size +64k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done

    # prebuilts/sdk — never used for ROM builds (only for SDK/NDK consumers)
    if [ -d "${WORKDIR}/prebuilts/sdk" ]; then
        find "${WORKDIR}/prebuilts/sdk" -type f -size +64k \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    # prebuilts/gdb — debugger, never invoked during mka bacon
    if [ -d "${WORKDIR}/prebuilts/gdb" ]; then
        find "${WORKDIR}/prebuilts/gdb" -type f -size +64k \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    # prebuilts/misc: keep only Java/Kotlin tooling JARs; truncate everything else
    if [ -d "${WORKDIR}/prebuilts/misc" ]; then
        find "${WORKDIR}/prebuilts/misc" -type f -size +256k \
            ! -path "*/java/*" ! -path "*/kotlin/*" \
            ! -name "*.jar" ! -name "*.class" \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    # SKIP_ABI_CHECKS=true never consumes .lsdump ABI snapshots (mostly <256 KB, ~4 GiB total).
    if [ -d "${WORKDIR}/prebuilts/abi-dumps" ]; then
        find "${WORKDIR}/prebuilts/abi-dumps" -type f -size +4k \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    # Robolectric android-all test JARs (~2.7 GiB) are never built by mka bacon.
    for rdir in \
        "${WORKDIR}/prebuilts/misc/common/robolectric" \
        "${WORKDIR}/prebuilts/misc/common/robolectric-native-prebuilt"; do
        [ -d "${rdir}" ] || continue
        find "${rdir}" -type f -size +4k \( -name "*.jar" -o -name "*.so" -o -name "*.zip" -o -name "*.tar*" \) \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done

    # x86/x86_64/riscv64 VNDK snapshots are never linked by Samsung targets.
    # 32-bit arm snapshots are only dropped for arm64-only builds (j3y17lte);
    # a70q builds both ABIs and needs them.
    if [ -d "${WORKDIR}/prebuilts/vndk" ]; then
        find "${WORKDIR}/prebuilts/vndk" -type f -size +4k \
            \( -path "*/x86/*" -o -path "*/x86_64/*" -o -path "*/riscv64/*" \) \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
        if [ "${ARM64_ONLY}" = "true" ]; then
            find "${WORKDIR}/prebuilts/vndk" -type f -size +4k \
                -path "*/arm/*" \
                ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                -exec truncate -s 0 {} + 2>/dev/null || true
        fi
    fi
    if [ -d "${WORKDIR}/prebuilts/clang/host/linux-x86" ]; then
        find "${WORKDIR}/prebuilts/clang/host/linux-x86" -type f -size +1M \
            \( -name "*lldb*" \) -exec truncate -s 0 {} + 2>/dev/null || true
    fi
}

prune_heavy_media_payloads() {
    if [ -d "${WORKDIR}/device/google" ]; then
        find "${WORKDIR}/device/google" -type f -size +64k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi
    for ddir in "${WORKDIR}/external/deqp" "${WORKDIR}/external/swiftshader/tests"; do
        [ -d "${ddir}" ] || continue
        find "${ddir}" -type f -size +16k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done
    if [ -d "${WORKDIR}/external/chromium-webview/prebuilt" ]; then
        local wv_archs
        if [ "${ARM64_ONLY}" = "true" ]; then
            wv_archs='*/arm/* */x86/* */x86_64/*'
        else
            wv_archs='*/x86/* */x86_64/*'
        fi
        for wv_arch in ${wv_archs}; do
            find "${WORKDIR}/external/chromium-webview/prebuilt" -type f -size +1M \
                -path "${wv_arch}" \
                ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                -exec truncate -s 0 {} + 2>/dev/null || true
        done
    fi

    # external/chromium source — never compiled when using prebuilt WebView
    if [ -d "${WORKDIR}/external/chromium" ]; then
        find "${WORKDIR}/external/chromium" -type f -size +64k \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    if [ -d "${WORKDIR}/cts" ]; then
        find "${WORKDIR}/cts" -type f -size +8k \
            \( -name "*.mp4" -o -name "*.webm" -o -name "*.mkv" -o -name "*.avi" -o -name "*.yuv" -o -name "*.mov" -o -name "*.ts" -o -name "*.h264" -o -name "*.hevc" -o -name "*.vp9" -o -name "*.ivf" -o -name "*.flac" -o -name "*.wav" -o -name "*.mp3" -o -name "*.ogg" -o -name "*.bmp" -o -name "*.png" -o -name "*.jpg" -o -name "*.jpeg" -o -name "*.webp" -o -name "*.raw" \
               -o -name "*.apk" -o -name "*.jar" -o -name "*.so" -o -name "*.a" -o -name "*.zip" -o -name "*.tar*" -o -name "*.gz" -o -name "*.xz" -o -name "*.bz2" -o -name "*.zst" -o -name "*.bin" -o -name "*.dat" -o -name "*.onnx" -o -name "*.tflite" -o -name "*.pb" -o -name "*.h5" -o -name "*.model" -o -name "*.trace" \) \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi
}

sync_tree() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${WORKDIR}" "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"

    git config --global user.name "CircleCI Builder"
    git config --global user.email "circleci-builder@users.noreply.github.com"
    git config --global color.ui false

    echo "[*] Initializing crDroid 17.0 shallow manifest..."
    repo init -u https://github.com/crdroidandroid/android.git -b 17.0 --depth=1 --git-lfs --no-clone-bundle

    mkdir -p "${WORKDIR}/.repo/local_manifests"
    rm -f "${WORKDIR}"/.repo/local_manifests/*_crdroid17.xml
    cp -f "${META_DIR}/local_manifests/${DEVICE_MANIFEST}" \
        "${WORKDIR}/.repo/local_manifests/${DEVICE_MANIFEST}"

    # Sync build metadata first so active clang/rust toolchains are detected accurately.
    local ALL_PROJECTS
    ALL_PROJECTS="$(repo list -a -p)"
    local meta_repos=()
    for p in build/soong build/release vendor/lineage; do
        if grep -qx "${p}" <<<"${ALL_PROJECTS}"; then
            meta_repos+=("${p}")
        fi
    done
    if [ "${#meta_repos[@]}" -lt 2 ]; then
        echo "[-] Expected build/soong and vendor/lineage in repo list, got: ${meta_repos[*]}" >&2
        return 1
    fi
    sync_batch "build-metadata" "${meta_repos[@]}"
    detect_active_toolchains

    mapfile -t PREBUILT_HEAVY < <(grep -E '^prebuilts/(clang|rust)(/|$)' <<<"${ALL_PROJECTS}" || true)
    mapfile -t PREBUILT_OTHER < <(grep '^prebuilts/' <<<"${ALL_PROJECTS}" | grep -vE '^prebuilts/(clang|rust)(/|$)' || true)
    mapfile -t SRC_CTS_EXT_DEV < <(grep -E '^(cts|external|device)(/|$)' <<<"${ALL_PROJECTS}" || true)
    mapfile -t SRC_FW_SYS_ART < <(grep -E '^(frameworks|system|art|bionic|bootable|build|dalvik|libcore|libnativehelper)(/|$)' <<<"${ALL_PROJECTS}" | grep -vE '^(build/soong|build/release)$' || true)
    mapfile -t SRC_REST < <(grep -vE '^(prebuilts|cts|external|device|frameworks|system|art|bionic|bootable|build|dalvik|libcore|libnativehelper|vendor/lineage)(/|$)' <<<"${ALL_PROJECTS}" || true)

    sync_batch "prebuilts-compilers" "${PREBUILT_HEAVY[@]}"
    prune_prebuilts_bloat
    show_disk "after-compilers-prune"

    sync_batch "prebuilts-rest" "${PREBUILT_OTHER[@]}"
    prune_prebuilts_bloat
    show_disk "after-prebuilts-prune"

    # Sync 1,188 source repos in 3 batches and purge non-patched .repo/project-objects after each batch
    # so disk usage stays ~30 GiB lower during sync.
    sync_batch "src-cts-external-device" "${SRC_CTS_EXT_DEV[@]}"
    prune_git_for_unpatched_repos
    prune_heavy_media_payloads
    show_disk "after-src-batch1-prune"

    sync_batch "src-fw-system-art" "${SRC_FW_SYS_ART[@]}"
    prune_git_for_unpatched_repos
    prune_heavy_media_payloads
    show_disk "after-src-batch2-prune"

    sync_batch "src-packages-hw-rest" "${SRC_REST[@]}"
    prune_git_for_unpatched_repos
    prune_heavy_media_payloads
    show_disk "after-full-sync-before-patches"

    if [ "${DEVICE}" = "a70q" ]; then
        echo "[*] Applying a70q forward-port + compatible Android 17 patches..."
        "${META_DIR}/patches/a70q/apply_a70q.sh" "${WORKDIR}"
    else
        echo "[*] Applying Android 17 / Linux 3.18 compatibility patches (with Blueprint 16GB RAM limit)..."
        "${META_DIR}/patches/apply_patches.sh" "${WORKDIR}" --with-lowram-host
    fi

    # CI-only disk saving: strip Java debug info. It is set in the product
    # makefile because Soong reads it at product-config time.
    local product_mk=""
    product_mk="$(grep -rlE '^PRODUCT_NAME[[:space:]]*:=' "${WORKDIR}/device/samsung/${DEVICE}"/*.mk 2>/dev/null | head -n1 || true)"
    if [ -n "${product_mk}" ] && ! grep -q PRODUCT_MINIMIZE_JAVA_DEBUG_INFO "${product_mk}"; then
        printf '\nPRODUCT_MINIMIZE_JAVA_DEBUG_INFO := true\n' >> "${product_mk}"
        echo "[*] Enabled PRODUCT_MINIMIZE_JAVA_DEBUG_INFO in ${product_mk#"${WORKDIR}/"}"
    fi

    if [ "${NEEDS_GCC49_KERNEL}" = "true" ]; then
        if [ ! -d "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9" ]; then
            echo "[*] Cloning GCC 4.9 AArch64 kernel compiler..."
            mkdir -p "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64"
            git clone --depth=1 -b lineage-19.1 \
                https://github.com/LineageOS/android_prebuilts_gcc_linux-x86_aarch64_aarch64-linux-android-4.9.git \
                "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9"
        fi
    else
        echo "[*] Kernel builds with the prebuilt clang; no GCC 4.9 needed."
    fi

    if [ "${EXTRACT_BLOBS}" = "true" ]; then
        echo "[*] Extracting j3y17lte configs + 64-bit Mesa/Panfrost vendor tree..."
        (
            cd "${WORKDIR}/device/samsung/${DEVICE}"
            PYTHONPATH="${WORKDIR}/tools/extract-utils${PYTHONPATH:+:${PYTHONPATH}}" "./extract-${DEVICE}-all.sh"
        )
    else
        echo "[*] Using prebuilt ${DEVICE} vendor blobs (no extraction step)."
    fi

    echo "[*] Pruning remaining .repo, .git metadata, extract temp, and non-build media payloads..."
    rm -rf "${WORKDIR}/vendor/samsung/tmp"
    rm -rf "${WORKDIR}/.repo"
    find "${WORKDIR}" -maxdepth 6 -name ".git" -exec rm -rf {} + 2>/dev/null || true

    detect_active_toolchains
    prune_unused_toolchains
    prune_heavy_media_payloads

    show_disk "after-prune"
}

GDRIVE_FOLDER="${GDRIVE_FOLDER:-crdroid17-${DEVICE}}"
CCACHE_ARCHIVE_NAME="${CCACHE_ARCHIVE_NAME:-ccache-${DEVICE}.tar.zst}"
CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-4.5G}"
JVMCACHE_ARCHIVE_NAME="${JVMCACHE_ARCHIVE_NAME:-jvmcache-${DEVICE}.tar.zst}"
RCLONE_REMOTE=""

setup_rclone() {
    [ -n "${RCLONE_CONF:-}" ] || return 1
    command -v rclone >/dev/null 2>&1 || return 1

    local conf_dir="${HOME}/.config/rclone"
    local conf_file="${conf_dir}/rclone.conf"
    mkdir -p "${conf_dir}"
    printf '%s\n' "${RCLONE_CONF}" | tr -d '\r' > "${conf_file}"
    if ! grep -qE '^[[:space:]]*\[[^]]+\]' "${conf_file}"; then
        tr -d ' \t\r\n' < "${conf_file}" | base64 -d | tr -d '\r' > "${conf_file}.dec" 2>/dev/null || true
        if grep -qE '^[[:space:]]*\[[^]]+\]' "${conf_file}.dec"; then
            mv -f "${conf_file}.dec" "${conf_file}"
        else
            rm -f "${conf_file}.dec" "${conf_file}"
            echo "[!] RCLONE_CONF is neither INI nor base64-INI; skipping Google Drive sync."
            return 1
        fi
    fi
    chmod 600 "${conf_file}"
    export RCLONE_CONFIG="${conf_file}"

    RCLONE_REMOTE="$(rclone listremotes 2>/dev/null | head -n1 || true)"
    if [ -z "${RCLONE_REMOTE}" ]; then
        echo "[!] No remote found in RCLONE_CONF; skipping Google Drive sync."
        return 1
    fi
    echo "[*] Google Drive remote configured (${RCLONE_REMOTE}${GDRIVE_FOLDER}/)."
    return 0
}

setup_ccache() {
    CCACHE_DIR="${CCACHE_DIR:-${RUNNER_TEMP:-${HOME}}/.ccache}"
    mkdir -p "${CCACHE_DIR}"

    export USE_CCACHE=1
    export CCACHE_EXEC="$(command -v ccache)"
    export CCACHE_DIR
    export CCACHE_COMPILERCHECK=content
    export CCACHE_SLOPPINESS="time_macros,include_file_mtime,include_file_ctime,file_macro"
    export CCACHE_BASEDIR="/"
    export CCACHE_CPP2=true

    cat > "${CCACHE_DIR}/ccache.conf" << EOF
max_size = ${CCACHE_MAXSIZE}
compression = true
compression_level = 3
compiler_check = content
sloppiness = time_macros,include_file_mtime,include_file_ctime,file_macro
base_dir = /
hash_dir = false
EOF
    ccache --set-config=cache_dir="${CCACHE_DIR}" >/dev/null 2>&1 || true
    echo "[*] ccache enabled at $(ccache -k cache_dir 2>/dev/null || echo "${CCACHE_DIR}") (max_size=${CCACHE_MAXSIZE}, zstd)."
}

setup_jvmcache() {
    [ -x "${HOME}/.jvmcache/jvmcache" ] || return 0
    JVMCACHE_DIR="${JVMCACHE_DIR:-${HOME}/.cache/jvmcache}"
    mkdir -p "${JVMCACHE_DIR}"
    export ALTERNATE_JAVAC="${HOME}/.jvmcache/bin/javac"
    export ALTERNATE_KOTLINC="${HOME}/.jvmcache/bin/kotlinc"
    export ALTERNATE_D8="${HOME}/.jvmcache/bin/d8"
    export ALTERNATE_R8="${HOME}/.jvmcache/bin/r8"
    export JVMCACHE_DIR
    export JVMCACHE_MAXSIZE="${JVMCACHE_MAXSIZE:-3072}"
    echo "[*] jvmcache active (cache: ${JVMCACHE_DIR}, max=${JVMCACHE_MAXSIZE}MB)."
}

shrink_swapfile_for_ninja() {
    local swap_file="${SWAP_FILE:-/swapfile}"
    # Keep Ninja graph & compilers in physical RAM instead of swapping out to SSD while RAM is free.
    sudo sysctl -w vm.swappiness=10 vm.vfs_cache_pressure=50 >/dev/null 2>&1 || true

    # Flush stale Soong pages out of zram so Ninja starts with clean swap/RAM headroom.
    for zdev in /dev/zram*; do
        [ -b "${zdev}" ] || continue
        sudo swapoff "${zdev}" 2>/dev/null || true
        sudo mkswap "${zdev}" >/dev/null 2>&1 && sudo swapon -p 100 "${zdev}" 2>/dev/null || true
    done

    [ -f "${swap_file}" ] || return 0
    local cur_gb
    cur_gb="$(du -BG "${swap_file}" 2>/dev/null | awk '{gsub(/[^0-9]/,"",$1); print $1+0}' || echo 0)"
    if [ "${cur_gb}" -le 3 ]; then
        return 0
    fi
    echo "[*] Soong+Kati finished; shrinking SSD swapfile from ${cur_gb}G to 3G (+3G zram = 6G swap, swappiness=10)..."
    sudo swapoff "${swap_file}" 2>/dev/null || return 0
    sudo rm -f "${swap_file}"
    for method in fallocate dd; do
        if [ "${method}" = "fallocate" ]; then
            sudo fallocate -l 3G "${swap_file}" 2>/dev/null || continue
        else
            sudo dd if=/dev/zero of="${swap_file}" bs=1M count=3072 status=none 2>/dev/null || break
        fi
        if sudo chmod 600 "${swap_file}" && sudo mkswap "${swap_file}" >/dev/null 2>&1 && sudo swapon -p 10 "${swap_file}" 2>/dev/null; then
            break
        fi
        sudo rm -f "${swap_file}"
    done
    swapon --show || true
    show_disk "after-swap-shrink"
}

restore_ccache() {
    setup_rclone || return 0
    local remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
    local remote_path="${remote_dir}/${CCACHE_ARCHIVE_NAME}"
    local tmp_tar="$(dirname "${CCACHE_DIR}")/${CCACHE_ARCHIVE_NAME}"

    if ! rclone lsf "${remote_dir}/" --include "${CCACHE_ARCHIVE_NAME}" 2>/dev/null | grep -qx "${CCACHE_ARCHIVE_NAME}"; then
        echo "[*] No warm ${CCACHE_ARCHIVE_NAME} on Google Drive yet (cold cache run)."
        return 0
    fi

    echo "[*] Downloading warm ${CCACHE_ARCHIVE_NAME} from Google Drive..."
    rm -f "${tmp_tar}"
    if rclone copyto --retries=3 --transfers=4 "${remote_path}" "${tmp_tar}" && [ -s "${tmp_tar}" ]; then
        if tar --zstd -xf "${tmp_tar}" -C "${CCACHE_DIR}"; then
            setup_ccache
            touch "${CCACHE_DIR}/.restored_marker"
            echo "[+] Restored warm ccache ($(du -sh "${CCACHE_DIR}" | awk '{print $1}'))."
        else
            echo "[!] Failed extracting ${CCACHE_ARCHIVE_NAME}; starting with empty ccache."
            rm -rf "${CCACHE_DIR:?}"/*
            setup_ccache
        fi
    else
        echo "[!] Download failed for ${CCACHE_ARCHIVE_NAME}; continuing with cold ccache."
    fi
    rm -f "${tmp_tar}"
}

restore_jvmcache() {
    [ -x "${HOME}/.jvmcache/jvmcache" ] || return 0
    [ -n "${JVMCACHE_DIR:-}" ] || return 0
    setup_rclone || return 0
    local remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
    local remote_path="${remote_dir}/${JVMCACHE_ARCHIVE_NAME}"
    local tmp_tar="$(dirname "${JVMCACHE_DIR}")/${JVMCACHE_ARCHIVE_NAME}"

    if ! rclone lsf "${remote_dir}/" --include "${JVMCACHE_ARCHIVE_NAME}" 2>/dev/null | grep -qx "${JVMCACHE_ARCHIVE_NAME}"; then
        echo "[*] No warm ${JVMCACHE_ARCHIVE_NAME} on Google Drive yet (cold jvmcache run)."
        return 0
    fi

    echo "[*] Downloading warm ${JVMCACHE_ARCHIVE_NAME} from Google Drive..."
    rm -f "${tmp_tar}"
    if rclone copyto --retries=3 --transfers=4 "${remote_path}" "${tmp_tar}" && [ -s "${tmp_tar}" ]; then
        if tar --zstd -xf "${tmp_tar}" -C "${JVMCACHE_DIR}"; then
            touch "${JVMCACHE_DIR}/.restored_marker"
            echo "[+] Restored warm jvmcache ($(du -sh "${JVMCACHE_DIR}" | awk '{print $1}'))."
        else
            echo "[!] Failed extracting ${JVMCACHE_ARCHIVE_NAME}; starting with empty jvmcache."
            rm -rf "${JVMCACHE_DIR:?}"/*
        fi
    else
        echo "[!] Download failed for ${JVMCACHE_ARCHIVE_NAME}; continuing with cold jvmcache."
    fi
    rm -f "${tmp_tar}"
}

save_ccache() {
    [ -n "${CCACHE_DIR:-}" ] && [ -d "${CCACHE_DIR}" ] || return 0
    setup_rclone || return 0

    local size_mb
    size_mb="$(du -sm "${CCACHE_DIR}" 2>/dev/null | awk '{print $1+0}')"
    if [ "${size_mb}" -lt 32 ]; then
        echo "[*] ccache size (${size_mb} MiB) too small to upload."
        return 0
    fi

    if [ -f "${CCACHE_DIR}/.restored_marker" ]; then
        local changed
        changed="$(find "${CCACHE_DIR}" -type f -newer "${CCACHE_DIR}/.restored_marker" ! -name 'ccache.conf' ! -name '.restored_marker' ! -name 'stats*' ! -name '*.lock' -print -quit 2>/dev/null || true)"
        if [ -z "${changed}" ]; then
            echo "[*] ccache unchanged since Google Drive restore; skipping re-upload."
            return 0
        fi
    fi

    if [ -d "${WORKDIR}/out" ]; then
        echo "[*] Clearing ${WORKDIR}/out after staging logs/artifacts so ccache packing has ample SSD headroom..."
        rm -rf "${WORKDIR}/out"
    fi

    local tmp_tar="$(dirname "${CCACHE_DIR}")/${CCACHE_ARCHIVE_NAME}"
    rm -f "${tmp_tar}" "${CCACHE_DIR}/.restored_marker"
    echo "[*] Packing ccache (${size_mb} MiB) with zstd for Google Drive..."
    if tar -I "zstd -T0 -1" -cf "${tmp_tar}" -C "${CCACHE_DIR}" .; then
        local remote_path="${RCLONE_REMOTE}${GDRIVE_FOLDER}/${CCACHE_ARCHIVE_NAME}"
        echo "[*] Uploading ${CCACHE_ARCHIVE_NAME} ($(du -sh "${tmp_tar}" | awk '{print $1}')) to Google Drive..."
        rclone mkdir "${RCLONE_REMOTE}${GDRIVE_FOLDER}" >/dev/null 2>&1 || true
        if rclone copyto --retries=3 --transfers=4 --drive-chunk-size=64M "${tmp_tar}" "${remote_path}"; then
            echo "[+] Warm ccache saved to ${remote_path}"
        else
            echo "[!] Failed uploading ${CCACHE_ARCHIVE_NAME} to Google Drive."
        fi
    else
        echo "[!] Failed creating ${tmp_tar}; skipping Google Drive ccache upload."
    fi
    rm -f "${tmp_tar}"
}

save_jvmcache() {
    [ -n "${JVMCACHE_DIR:-}" ] && [ -d "${JVMCACHE_DIR}" ] || return 0
    [ -x "${HOME}/.jvmcache/jvmcache" ] || return 0
    setup_rclone || return 0

    local size_mb
    size_mb="$(du -sm "${JVMCACHE_DIR}" 2>/dev/null | awk '{print $1+0}')"
    if [ "${size_mb}" -lt 32 ]; then
        echo "[*] jvmcache size (${size_mb} MiB) too small to upload."
        return 0
    fi

    if [ -f "${JVMCACHE_DIR}/.restored_marker" ]; then
        local changed
        changed="$(find "${JVMCACHE_DIR}" -type f -newer "${JVMCACHE_DIR}/.restored_marker" ! -name '.restored_marker' ! -name '*.lock' -print -quit 2>/dev/null || true)"
        if [ -z "${changed}" ]; then
            echo "[*] jvmcache unchanged since Google Drive restore; skipping re-upload."
            return 0
        fi
    fi

    local tmp_tar="$(dirname "${JVMCACHE_DIR}")/${JVMCACHE_ARCHIVE_NAME}"
    rm -f "${tmp_tar}" "${JVMCACHE_DIR}/.restored_marker"
    echo "[*] Packing jvmcache (${size_mb} MiB) with zstd for Google Drive..."
    if tar -I "zstd -T0 -1" -cf "${tmp_tar}" -C "${JVMCACHE_DIR}" .; then
        local remote_path="${RCLONE_REMOTE}${GDRIVE_FOLDER}/${JVMCACHE_ARCHIVE_NAME}"
        echo "[*] Uploading ${JVMCACHE_ARCHIVE_NAME} ($(du -sh "${tmp_tar}" | awk '{print $1}')) to Google Drive..."
        rclone mkdir "${RCLONE_REMOTE}${GDRIVE_FOLDER}" >/dev/null 2>&1 || true
        if rclone copyto --retries=3 --transfers=4 --drive-chunk-size=64M "${tmp_tar}" "${remote_path}"; then
            echo "[+] Warm jvmcache saved to ${remote_path}"
        else
            echo "[!] Failed uploading ${JVMCACHE_ARCHIVE_NAME} to Google Drive."
        fi
    else
        echo "[!] Failed creating ${tmp_tar}; skipping Google Drive jvmcache upload."
    fi
    rm -f "${tmp_tar}"
}

upload_to_gdrive() {
    local files=("$@")
    [ "${#files[@]}" -gt 0 ] || return 0
    setup_rclone || return 0

    local build_num="${GITHUB_RUN_NUMBER:-${CIRCLE_BUILD_NUM:-manual}}"
    local dest_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}/builds/run-${build_num}"
    echo "[*] Uploading ${#files[@]} artifact(s) to Google Drive (${dest_dir})..."
    rclone mkdir "${dest_dir}" >/dev/null 2>&1 || true
    for f in "${files[@]}"; do
        [ -s "${f}" ] || continue
        local base
        base="$(basename "${f}")"
        rclone copyto --retries=3 --drive-chunk-size=64M "${f}" "${dest_dir}/${base}" \
            || echo "[!] Google Drive upload failed for ${base}"
    done
}

upload_github_release() {
    local files=("$@")
    local build_num="${GITHUB_RUN_NUMBER:-${CIRCLE_BUILD_NUM:-manual}}"
    local tag="${RELEASE_TAG:-crdroid17-${DEVICE}-ci-${build_num}}"
    local release_name="${RELEASE_NAME:-crDroid 17 ${DEVICE} CI #${build_num}}"
    local repo="${GITHUB_REPOSITORY:-${CIRCLE_PROJECT_USERNAME:-}/${CIRCLE_PROJECT_REPONAME:-}}"
    local sha="${GITHUB_SHA:-${CIRCLE_SHA1:-HEAD}}"
    local token="${GH_RELEASE_TOKEN:-${GITHUB_TOKEN:-}}"

    if [ -z "${token}" ] || [ -z "${repo}" ] || [ "${repo}" = "/" ] || [ "${#files[@]}" -eq 0 ]; then
        return 0
    fi

    echo "[*] Publishing ${#files[@]} file(s) to GitHub Release ${tag} in ${repo}..."
    local resp release_id upload_url
    resp="$(curl -sSL -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${repo}/releases/tags/${tag}" || true)"
    release_id="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id",""))' <<<"${resp}" 2>/dev/null || true)"

    if [ -n "${release_id}" ] && [ "${REPLACE_RELEASE:-false}" = "true" ]; then
        curl -sSL -X DELETE \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${repo}/releases/${release_id}" >/dev/null || true
        curl -sSL -X DELETE \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${repo}/git/refs/tags/${tag}" >/dev/null || true
        release_id=""
    fi

    if [ -z "${release_id}" ]; then
        resp="$(curl -fsSL -X POST \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            -d "{\"tag_name\":\"${tag}\",\"name\":\"${release_name}\",\"body\":\"Automated ${DEVICE} CI run #${build_num} (${sha}).\",\"prerelease\":true}" \
            "https://api.github.com/repos/${repo}/releases" || true)"
    fi

    upload_url="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("upload_url","").split("{")[0])' <<<"${resp}" 2>/dev/null || true)"
    if [ -z "${upload_url}" ]; then
        echo "[!] Could not resolve GitHub Release upload_url."
        return 0
    fi

    for f in "${files[@]}"; do
        [ -s "${f}" ] || continue
        local base size_bytes
        base="$(basename "${f}")"
        size_bytes="$(stat -c '%s' "${f}" 2>/dev/null || echo 0)"
        if [ "${size_bytes}" -ge 2097152000 ]; then
            echo "[*] Skipping GitHub Release upload for ${base} (${size_bytes} bytes >= 2 GiB GitHub limit; uploaded to Google Drive)."
            continue
        fi
        echo "[*] Uploading ${base} to GitHub Release ${tag}..."
        curl -fsSL -X POST \
            -H "Authorization: Bearer ${token}" \
            -H "Content-Type: application/octet-stream" \
            --data-binary "@${f}" \
            "${upload_url}?name=${base}" >/dev/null || echo "[!] Upload failed for ${base}"
    done
}

build_rom() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"

    setup_ccache
    setup_jvmcache

    # Java heap caps: each javac/kotlinc/d8/r8 defaults to 1/4 physical RAM.
    # On a 16 GiB runner that's ~4 GB per process; with -j1 that's still 4 GB
    # of JVM heap demand. Capping at 3g keeps total JVM heap bounded.
    export _JAVA_OPTIONS="-Xmx3g"
    export JDK_JAVAC_OPTIONS="-J-Xmx3g"

    export SKIP_ABI_CHECKS=true
    export SOONG_NINJA=ninja
    export SOONG_INCREMENTAL_ANALYSIS=false
    export NINJA_HIGHMEM_NUM_JOBS="${NINJA_HIGHMEM_NUM_JOBS:-1}"
    export GOGC=25
    export GOMEMLIMIT=16GiB
    if [ "${CLEAN_DEBUG_SYMBOLS}" = "true" ]; then
        export CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0
    fi

    # Keep GitHub Runner daemon responsive and protected from OOM / swap starvation.
    for rpid in $(pgrep -f 'Runner\.(Listener|Worker)' 2>/dev/null || true); do
        echo -900 | sudo tee "/proc/${rpid}/oom_score_adj" >/dev/null 2>&1 || true
        sudo renice -n -10 -p "${rpid}" >/dev/null 2>&1 || true
    done
    sync
    echo 1 | sudo tee /proc/sys/vm/drop_caches >/dev/null 2>&1 || true

    # Lower CPU & disk priority of this build shell so all mka/Soong/Ninja children
    # never starve the GitHub Runner worker or swap I/O (mka is a bash function).
    renice -n 5 -p "$$" >/dev/null 2>&1 || true
    ionice -c 2 -n 6 -p "$$" >/dev/null 2>&1 || true

    # 60s heartbeat records disk/RAM/swap headroom up to any failure or completion,
    # and pushes compact live telemetry to Google Drive every 3 minutes.
    local gdrive_live_ok=false
    if setup_rclone >/dev/null 2>&1; then
        gdrive_live_ok=true
    fi
    df -h "${WORKDIR}" > "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
    (
        tick=0
        while true; do
            sleep 60
            tick=$((tick + 1))
            line="[heartbeat $(date -u +%H:%M:%SZ)] $(df -h "${WORKDIR}" | awk 'NR==2{printf "disk_used=%s avail=%s (%s)", $3, $4, $5}') $(free -m | awk '/Mem:/{printf "mem_used=%sM avail=%sM ", $3, $7} /Swap:/{printf "swap_used=%sM/%sM", $3, $2}')"
            echo "${line}"
            echo "${line}" >> "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
            if [ "${gdrive_live_ok}" = "true" ] && [ $((tick % 3)) -eq 0 ]; then
                {
                    echo "Run #${GITHUB_RUN_NUMBER:-manual} (${GITHUB_SHA:-head}) @ $(date -u -Is)"
                    df -h / "${WORKDIR}" 2>/dev/null || true
                    free -m 2>/dev/null || true
                    ccache -s 2>/dev/null | head -n 12 || true
                    echo "=== last 8 heartbeats ==="
                    tail -n 8 "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
                    echo "=== last 25 build.log lines ==="
                    tail -n 25 "${ARTIFACTS_DIR}/build.log" 2>/dev/null || true
                } > "${ARTIFACTS_DIR}/.live-status.tmp" 2>/dev/null || true
                rclone copyto "${ARTIFACTS_DIR}/.live-status.tmp" \
                    "${RCLONE_REMOTE}${GDRIVE_FOLDER}/live-status.txt" >/dev/null 2>&1 || true
            fi
        done
    ) &
    HB_PID=$!
    trap 'kill "${HB_PID}" 2>/dev/null || true' EXIT

    show_disk "before-build"
    : > "${ARTIFACTS_DIR}/build.log"

    set +u
    source build/envsetup.sh
    export USE_THINLTO_CACHE=false
    if ! breakfast "${DEVICE}" "${BUILD_VARIANT}" >"${ARTIFACTS_DIR}/breakfast.log" 2>&1; then
        cat "${ARTIFACTS_DIR}/breakfast.log"
        cp -f "${ARTIFACTS_DIR}/breakfast.log" "${ARTIFACTS_DIR}/build.log"
        return 1
    fi
    cat "${ARTIFACTS_DIR}/breakfast.log" | tee -a "${ARTIFACTS_DIR}/build.log"
    echo "[*] Phase 1: generating Soong/Kati ninja graph for ${DEVICE}-${BUILD_VARIANT} (--skip-ninja)..." | tee -a "${ARTIFACTS_DIR}/build.log"
    mka --skip-ninja bacon 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"
    local soong_rc="${PIPESTATUS[0]}"
    if [ "${soong_rc}" -ne 0 ]; then
        set -u
        return "${soong_rc}"
    fi

    shrink_swapfile_for_ninja 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log" || true
    restore_ccache 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log" || true
    restore_jvmcache 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log" || true
    ccache -z >/dev/null 2>&1 || true

    echo "[*] Phase 2: building ${DEVICE}-${BUILD_VARIANT} with -j${BUILD_JOBS}, highmem=${NINJA_HIGHMEM_NUM_JOBS}..." | tee -a "${ARTIFACTS_DIR}/build.log"
    ccache -s 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true
    mka bacon -j"${BUILD_JOBS}" 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"
    local mka_rc="${PIPESTATUS[0]}"
    set -u
    echo "=== ccache stats (after build) ===" | tee -a "${ARTIFACTS_DIR}/build.log"
    ccache -s 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true
    if [ -x "${HOME}/.jvmcache/jvmcache" ] && [ -n "${JVMCACHE_DIR:-}" ]; then
        echo "=== jvmcache stats (after build) ===" | tee -a "${ARTIFACTS_DIR}/build.log"
        "${HOME}/.jvmcache/jvmcache" -k "${JVMCACHE_DIR}" -- stats 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true
    fi
    if [ "${mka_rc}" -ne 0 ]; then
        return "${mka_rc}"
    fi

    show_disk "after-build"

    local out_dir="${WORKDIR}/out/target/product/${DEVICE}"
    local staged=()
    shopt -s nullglob
    local zips=("${out_dir}"/crDroidAndroid-*.zip)
    if [ "${#zips[@]}" -eq 0 ]; then
        zips=("${out_dir}"/lineage_*.zip)
    fi
    for z in "${zips[@]}"; do
        cp -v "${z}" "${ARTIFACTS_DIR}/"
        sha256sum "${ARTIFACTS_DIR}/$(basename "${z}")" > "${ARTIFACTS_DIR}/$(basename "${z}").sha256sum"
        staged+=("${ARTIFACTS_DIR}/$(basename "${z}")" "${ARTIFACTS_DIR}/$(basename "${z}").sha256sum")
    done
    shopt -u nullglob

    for img in boot.img recovery.img; do
        if [ -f "${out_dir}/${img}" ]; then
            cp -v "${out_dir}/${img}" "${ARTIFACTS_DIR}/"
            staged+=("${ARTIFACTS_DIR}/$(basename "${img}")")
        fi
    done

    if [ "${#staged[@]}" -eq 0 ]; then
        echo "[-] Build finished without producing ROM zip in ${out_dir}" >&2
        exit 1
    fi

    upload_to_gdrive "${staged[@]}"
    upload_github_release "${staged[@]}"
    echo "[+] Build & artifact staging completed cleanly!"
}

# Integration check: resolve the product config, and (when the host has enough
# RAM) generate the full Soong/Kati graph with --skip-ninja, compiling nothing.
# Catches missing repos, patch drift, product inheritance, BoardConfig/include
# errors and module/VINTF errors without a 6h+ full ROM build.
#
# Memory: the full A17 module graph peaks above 32 GiB of RAM+swap on a hosted
# 16 GiB runner (measured: swap full at 17.4 GiB, then the runner was killed),
# so the Soong stage is skipped below 32 GiB and only the Kati product config
# (which is what this repo actually changes) is resolved. Set ANALYZE_SOONG=1
# to force it, or 0 to skip it.
analyze_rom() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"
    export SKIP_ABI_CHECKS=true
    export SOONG_NINJA=ninja
    export SOONG_INCREMENTAL_ANALYSIS=false
    # Soong (Go) and Kati peak at several GiB while resolving the full product.
    # On a 16 GiB hosted VM the runner daemon is the first OOM victim, which
    # shows up as "the hosted runner lost communication with the server", so
    # cap the heap and protect the runner exactly like build_rom does.
    export GOGC=25
    export GOMEMLIMIT=8GiB
    export GOMAXPROCS=2
    # Java heap cap for annotation processing / javac invocations during Soong
    export _JAVA_OPTIONS="-Xmx2g"
    export JDK_JAVAC_OPTIONS="-J-Xmx2g"
    # jvmcache for annotation processors invoked during graph generation (if available)
    if [ -x "${HOME}/.jvmcache/jvmcache" ]; then
        export ALTERNATE_JAVAC="${HOME}/.jvmcache/bin/javac"
        export ALTERNATE_KOTLINC="${HOME}/.jvmcache/bin/kotlinc"
    fi
    if [ "${CLEAN_DEBUG_SYMBOLS}" = "true" ]; then
        export CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0
    fi
    for rpid in $(pgrep -f 'Runner\.(Listener|Worker)' 2>/dev/null || true); do
        echo -900 | sudo tee "/proc/${rpid}/oom_score_adj" >/dev/null 2>&1 || true
        sudo renice -n -10 -p "${rpid}" >/dev/null 2>&1 || true
    done
    sync
    echo 1 | sudo tee /proc/sys/vm/drop_caches >/dev/null 2>&1 || true

    local mem_gb
    mem_gb="$(awk '/^MemTotal:/{printf "%d", $2/1048576}' /proc/meminfo)"
    local soong_stage="${ANALYZE_SOONG:-auto}"
    case "${soong_stage}" in
        auto) if [ "${mem_gb}" -ge 32 ]; then soong_stage=1; else soong_stage=0; fi ;;
        true|yes|on) soong_stage=1 ;;
        false|no|off) soong_stage=0 ;;
    esac

    : > "${ARTIFACTS_DIR}/analyze.log"
    show_disk "before-analyze"

    # Heartbeat so a dying runner still leaves a memory/disk trend in the log.
    (
        while true; do
            echo "[heartbeat $(date -u +%H:%M:%SZ)] $(free -m | awk '/Mem:/{printf "mem_used=%sM avail=%sM", $3, $7} /Swap:/{printf " swap_used=%sM/%sM", $3, $2}') $(df -h "${WORKDIR}" | awk 'NR==2{printf "disk_avail=%s", $4}')"
            sleep 60
        done
    ) &
    ANALYZE_HB_PID="$!"
    trap 'kill "${ANALYZE_HB_PID:-}" 2>/dev/null || true' EXIT

    set +u
    source build/envsetup.sh
    if ! breakfast "${DEVICE}" "${BUILD_VARIANT}" >>"${ARTIFACTS_DIR}/analyze.log" 2>&1; then
        cat "${ARTIFACTS_DIR}/analyze.log"
        return 1
    fi

    local rc=0
    if [ "${soong_stage}" = "1" ]; then
        echo "[*] Resolving product config and generating the full Soong/Kati graph (--skip-ninja, ${mem_gb} GiB RAM)..."
        mka --skip-ninja bacon 2>&1 | tee -a "${ARTIFACTS_DIR}/analyze.log"
        rc="${PIPESTATUS[0]}"
    else
        echo "[*] ${mem_gb} GiB RAM is not enough for the full A17 module graph;"
        echo "[*] resolving the Kati product config only (set ANALYZE_SOONG=1 to force the Soong stage)."
        # Keep stdout pure shell syntax so it can be sourced for the assertions
        # below; stderr (kati/soong warnings) goes to the log and the console.
        local dump="${ARTIFACTS_DIR}/product-config.env" dump_err="${ARTIFACTS_DIR}/product-config.err"
        if build/soong/soong_ui.bash --dumpvars-mode \
            --vars="TARGET_DEVICE TARGET_PRODUCT PLATFORM_VERSION PLATFORM_VERSION_CODENAME CR_VERSION TARGET_BUILD_VARIANT TARGET_BOARD_PLATFORM PRODUCT_NAME DEVICE_PACKAGE_OVERLAYS PRODUCT_SOONG_NAMESPACES TARGET_KERNEL_SOURCE TARGET_KERNEL_CONFIG TARGET_KERNEL_CLANG_COMPILE BOARD_KERNEL_IMAGE_NAME TARGET_OTA_ASSERT_DEVICE" \
            >"${dump}" 2>"${dump_err}"; then
            rc=0
        else
            rc=$?
        fi
        tee -a "${ARTIFACTS_DIR}/analyze.log" <"${dump}"
        cat "${dump_err}" | tee -a "${ARTIFACTS_DIR}/analyze.log" >&2
        if [ "${rc}" -eq 0 ]; then
            # shellcheck disable=SC1090
            source "${dump}"
            local v val fail=0
            for v in TARGET_DEVICE TARGET_PRODUCT TARGET_BOARD_PLATFORM TARGET_KERNEL_CONFIG TARGET_KERNEL_SOURCE BOARD_KERNEL_IMAGE_NAME PLATFORM_VERSION; do
                val="${!v:-}"
                if [ -z "${val}" ]; then
                    echo "[-] ${v} resolved to an empty value for ${DEVICE}" >&2
                    fail=1
                fi
            done
            if [ "${TARGET_PRODUCT}" != "lineage_${DEVICE}" ]; then
                echo "[-] TARGET_PRODUCT=${TARGET_PRODUCT} but expected lineage_${DEVICE}" >&2
                fail=1
            fi
            if [ "${TARGET_DEVICE}" != "${DEVICE}" ]; then
                echo "[-] TARGET_DEVICE=${TARGET_DEVICE} but expected ${DEVICE}" >&2
                fail=1
            fi
            if [ "${TARGET_BUILD_VARIANT}" != "${BUILD_VARIANT}" ]; then
                echo "[-] TARGET_BUILD_VARIANT=${BUILD_VARIANT} but expected ${BUILD_VARIANT}" >&2
                fail=1
            fi
            # TARGET_OTA_ASSERT_DEVICE may be comma- or space-separated
            # (j3y17lte uses "j3y17lte,j3y17lteser,...", a70q just "a70q").
            if ! printf '%s\n' "${TARGET_OTA_ASSERT_DEVICE}" | tr ', ' '\n\n' \
                    | grep -Fxq -- "${DEVICE}"; then
                echo "[-] TARGET_OTA_ASSERT_DEVICE=${TARGET_OTA_ASSERT_DEVICE} does not list ${DEVICE} (OTAs would refuse this build)" >&2
                fail=1
            fi
            if [ "${DEVICE}" = "a70q" ] && [ "${TARGET_BOARD_PLATFORM}" != "sm6150" ]; then
                echo "[-] TARGET_BOARD_PLATFORM=${TARGET_BOARD_PLATFORM} but a70q is sm6150" >&2
                fail=1
            fi
            if [ "${fail}" -ne 0 ]; then
                rc=1
            fi
        fi
    fi
    set -u
    show_disk "after-analyze"
    if [ "${rc}" -ne 0 ]; then
        echo "[-] Product config analysis failed for ${DEVICE} (see analyze.log)" >&2
        return "${rc}"
    fi
    if [ "${soong_stage}" = "1" ]; then
        echo "[+] Product config and Soong/Kati module graph resolved cleanly for ${DEVICE}."
    else
        echo "[+] Kati product config, BoardConfig includes and device makefiles resolved cleanly for ${DEVICE}."
    fi
}

collect_logs() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${ARTIFACTS_DIR}"
    {
        echo "Timestamp: $(date -u -Is)"
        echo "Build outcome: ${BUILD_OUTCOME:-unknown}"
        df -h "${WORKDIR}" / 2>/dev/null || df -h /
        free -h
        if [ -n "${CCACHE_DIR:-}" ] && command -v ccache >/dev/null 2>&1; then
            CCACHE_DIR="${CCACHE_DIR}" ccache -s 2>/dev/null || true
        fi
        if [ -n "${JVMCACHE_DIR:-}" ] && [ -x "${HOME}/.jvmcache/jvmcache" ]; then
            "${HOME}/.jvmcache/jvmcache" -k "${JVMCACHE_DIR}" -- stats 2>/dev/null || true
        fi
        ls -lh "${ARTIFACTS_DIR}" 2>/dev/null || true
    } > "${ARTIFACTS_DIR}/build-diagnostics.txt"

    if [ -f "${ARTIFACTS_DIR}/sync.log" ]; then
        tail -n 300 "${ARTIFACTS_DIR}/sync.log" > "${ARTIFACTS_DIR}/sync-tail.log" || true
    fi
    if [ -f "${ARTIFACTS_DIR}/build.log" ]; then
        tail -n 400 "${ARTIFACTS_DIR}/build.log" > "${ARTIFACTS_DIR}/build-tail.log" || true
    fi
    if [ -f "${ARTIFACTS_DIR}/analyze.log" ]; then
        tail -n 400 "${ARTIFACTS_DIR}/analyze.log" > "${ARTIFACTS_DIR}/analyze-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/error.log" ]; then
        tail -n 400 "${WORKDIR}/out/error.log" > "${ARTIFACTS_DIR}/error-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/soong/siso_output" ]; then
        tail -n 300 "${WORKDIR}/out/soong/siso_output" > "${ARTIFACTS_DIR}/siso-output-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/soong/siso.INFO" ]; then
        tail -n 300 "${WORKDIR}/out/soong/siso.INFO" > "${ARTIFACTS_DIR}/siso-info-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/soong/siso_failed_commands.sh" ]; then
        cp -f "${WORKDIR}/out/soong/siso_failed_commands.sh" "${ARTIFACTS_DIR}/siso_failed_commands.sh" || true
    fi

    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        {
            echo "### Build Diagnostics (outcome=${BUILD_OUTCOME:-unknown})"
            echo '```'
            cat "${ARTIFACTS_DIR}/build-diagnostics.txt"
            echo '```'
            for lf in sync-tail.log error-tail.log build-tail.log; do
                if [ -s "${ARTIFACTS_DIR}/${lf}" ]; then
                    echo "#### ${lf} (last 80 lines)"
                    echo '```'
                    tail -n 80 "${ARTIFACTS_DIR}/${lf}"
                    echo '```'
                fi
            done
        } >> "${GITHUB_STEP_SUMMARY}" || true
    fi

    if [ "${BUILD_OUTCOME:-}" != "success" ]; then
        local log_files=()
        for lf in build-diagnostics.txt disk-history.log sync-tail.log breakfast.log build-tail.log error-tail.log siso-output-tail.log siso-info-tail.log siso_failed_commands.sh; do
            [ -s "${ARTIFACTS_DIR}/${lf}" ] && log_files+=("${ARTIFACTS_DIR}/${lf}")
        done
        if [ "${#log_files[@]}" -gt 0 ]; then
            RELEASE_TAG="ci-latest-logs-${DEVICE}" \
            RELEASE_NAME="crDroid 17 ${DEVICE} CI Latest Failure Logs" \
            REPLACE_RELEASE="true" \
            upload_github_release "${log_files[@]}" || true
        fi
    fi

    save_ccache || true
    save_jvmcache || true
}

case "${1:-}" in
    prep) prep ;;
    sync)
        mkdir -p "${ARTIFACTS_DIR}"
        sync_tree 2>&1 | tee "${ARTIFACTS_DIR}/sync.log"
        ;;
    analyze) analyze_rom ;;
    build) build_rom ;;
    collect) collect_logs ;;
    *)
        echo "Usage: DEVICE={a70q|j3y17lte} $0 {prep|sync|analyze|build|collect}" >&2
        exit 2
        ;;
esac   
