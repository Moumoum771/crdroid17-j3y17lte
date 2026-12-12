#!/usr/bin/env bash
# Pick the build volume and the artifact directory for this CI run and export
# them to later steps through $GITHUB_ENV.
#
#   hosted      prefer /mnt when it is a real, at least as large, volume (the
#               GitHub runner image ships ~75 GB at /mnt); otherwise use the
#               runner temp directory. Also creates ccache and swap settings.
#   self-hosted honour an existing WORKDIR (runner service env) and never touch
#               the host's swap or package caches.
set -euo pipefail

runner_tmp="${RUNNER_TEMP:-/tmp}"
envfile="${GITHUB_ENV:-/dev/null}"

emit() {
    printf '%s\n' "$@" >> "${envfile}"
}

emit "ARTIFACTS_DIR=${runner_tmp}/artifacts"
mkdir -p "${runner_tmp}/artifacts"

if [ "${RUNNER_ENVIRONMENT:-github-hosted}" = "self-hosted" ]; then
    workdir="${WORKDIR:-${HOME}/crdroid-17.0}"
    echo "[*] Self-hosted runner: WORKDIR=${workdir}"
    emit "WORKDIR=${workdir}"
    df -h "${workdir%/*}" 2>/dev/null || df -h "${HOME}"
    exit 0
fi

df -h / /mnt
root_dev="$(stat -c '%d' /)"
mnt_dev="$(stat -c '%d' /mnt 2>/dev/null || echo "${root_dev}")"
if [ "${root_dev}" != "${mnt_dev}" ]; then
    mnt_total="$(df -BG --output=size /mnt | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1+0}')"
    root_total="$(df -BG --output=size / | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1+0}')"
    if [ "${mnt_total}" -ge "${root_total}" ]; then
        sudo mkdir -p /mnt/crdroid-17.0 /mnt/.ccache
        sudo chown -R "$(id -u):$(id -g)" /mnt/crdroid-17.0 /mnt/.ccache
        emit "WORKDIR=/mnt/crdroid-17.0" "CCACHE_DIR=/mnt/.ccache" "SWAP_FILE=/swapfile"
        exit 0
    fi
fi

mkdir -p "${runner_tmp}/.ccache"
emit "WORKDIR=${runner_tmp}/crdroid-17.0" "CCACHE_DIR=${runner_tmp}/.ccache" "SWAP_FILE=/swapfile"
