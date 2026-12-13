#!/usr/bin/env bash
# build_pi.sh — Run build_linux.sh with a temporary swap file.
#
# Creates a swap file, enables it, runs the normal Linux build, and then
# disables and deletes the swap file again — also when the build fails or is
# interrupted with Ctrl+C.
#
# By default only the standalone app is built: no VST3, CLAP or LV2 plugin and
# no zip archive, which is all a Pi that runs the app itself needs and much
# quicker. Pass --all for the full build.
#
# Nano Q's native UI (a second, experimental editor) is left out too: the Pi runs the web UI,
# and the native one needs more packages and build time. Pass --native-ui to build it.
#
# Usage: ./build_pi.sh [--all] [--native-ui] [build_linux.sh options]
#   --all         Build the plugins (VST3, CLAP, LV2) and the zip archive as well
#   --native-ui   Build Nano Q's native UI as well
#   Every other argument is passed straight through to build_linux.sh, for example:
#     ./build_pi.sh --jobs 2
#     ./build_pi.sh --skip-ts
#
# Environment:
#   SWAP_SIZE_GB   Size of the temporary swap file in GB (default: 4)
#   SWAP_FILE      Where to put it (default: /var/tmp/soundshed-build.swap)
#   SOUNDSHED_BUILD_ENV  A file of personal build settings to load first (default:
#                  ~/.config/soundshed-guitar/build.env), e.g. GUITARFX_TONE3000_PUBLISHABLE_KEY
#   GUITARFX_CPU_FLAGS  Compiler CPU tuning. On a Pi 5 the default is -mcpu=cortex-a76, which
#                  makes the app faster there but stops it running on a Pi 4. Set it empty
#                  (GUITARFX_CPU_FLAGS= ./build_pi.sh) for a build that runs on any 64-bit Pi.
#
# Run it as your normal user, not with sudo: the script calls sudo itself for
# the swap commands only, so the build output stays owned by you.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Personal build settings that do not belong in the repository, such as your own Tone3000
# publishable key (Settings > Tone3000 sign-in needs one):
#   ~/.config/soundshed-guitar/build.env
#   export GUITARFX_TONE3000_PUBLISHABLE_KEY="..."
BUILD_ENV_FILE="${SOUNDSHED_BUILD_ENV:-${HOME}/.config/soundshed-guitar/build.env}"
if [[ -f "$BUILD_ENV_FILE" ]]; then
    echo "▶ Build settings from ${BUILD_ENV_FILE}"
    # shellcheck disable=SC1090
    source "$BUILD_ENV_FILE"
fi
SWAP_SIZE_GB="${SWAP_SIZE_GB:-4}"
SWAP_FILE="${SWAP_FILE:-/var/tmp/soundshed-build.swap}"

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Run this script as your normal user, not as root or with sudo." >&2
    exit 1
fi

if [[ ! "$SWAP_SIZE_GB" =~ ^[0-9]+$ || "$SWAP_SIZE_GB" -lt 1 ]]; then
    echo "SWAP_SIZE_GB must be a positive whole number (received: '${SWAP_SIZE_GB}')." >&2
    exit 1
fi

# --all is ours; the rest goes to build_linux.sh.
BUILD_ALL=false
NATIVE_UI=false
BUILD_ARGS=()
for argument in "$@"; do
    if [[ "$argument" == "--all" ]]; then
        BUILD_ALL=true
    elif [[ "$argument" == "--native-ui" ]]; then
        NATIVE_UI=true
    else
        BUILD_ARGS+=("$argument")
    fi
done

# Tune for the Pi 5's Cortex-A76 when building on one, unless GUITARFX_CPU_FLAGS says otherwise.
if [[ -z "${GUITARFX_CPU_FLAGS+set}" ]] && grep -qa "Raspberry Pi 5" /proc/device-tree/model 2>/dev/null; then
    export GUITARFX_CPU_FLAGS="-mcpu=cortex-a76"
fi

if [[ "$NATIVE_UI" == false ]]; then
    BUILD_ARGS=(--no-native-ui "${BUILD_ARGS[@]}")
fi

if [[ "$BUILD_ALL" == false ]]; then
    BUILD_ARGS=(--standalone-only --no-zip "${BUILD_ARGS[@]}")
fi

SWAP_CREATED=false
SUDO_KEEPALIVE_PID=""

swap_is_active() {
    swapon --noheadings --show=NAME 2>/dev/null | grep -Fxq "$SWAP_FILE"
}

cleanup() {
    local exit_code=$?
    trap - EXIT INT TERM

    if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi

    if [[ "$SWAP_CREATED" == true ]]; then
        echo ""
        echo "▶ Removing temporary swap file…"
        if swap_is_active; then
            sudo swapoff "$SWAP_FILE" || echo "  ⚠ swapoff failed for ${SWAP_FILE}" >&2
        fi
        if sudo rm -f "$SWAP_FILE"; then
            echo "  ✓ Swap file removed"
        else
            echo "  ⚠ Could not delete ${SWAP_FILE}; remove it by hand." >&2
        fi
    fi

    exit "$exit_code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "▶ Preparing ${SWAP_SIZE_GB} GB temporary swap at ${SWAP_FILE}…"

# Ask for the sudo password once, up front, and keep the ticket alive so the
# cleanup at the end of a long build does not stop to ask again.
sudo -v
( while true; do sleep 60; sudo -n -v 2>/dev/null || exit; done ) &
SUDO_KEEPALIVE_PID=$!

# A swap file left behind by an earlier run that was killed hard.
if swap_is_active; then
    echo "  • Found an active swap file from an earlier run; turning it off first."
    sudo swapoff "$SWAP_FILE"
fi
if sudo test -e "$SWAP_FILE"; then
    sudo rm -f "$SWAP_FILE"
fi

SWAP_DIR="$(dirname "$SWAP_FILE")"
needed_kb=$(( SWAP_SIZE_GB * 1024 * 1024 + 512 * 1024 ))
available_kb="$(df --output=avail -k "$SWAP_DIR" | tail -n 1 | tr -d ' ')"
if [[ "$available_kb" -lt "$needed_kb" ]]; then
    echo "✗ Not enough free disk space in ${SWAP_DIR} for a ${SWAP_SIZE_GB} GB swap file." >&2
    echo "  Free: $(( available_kb / 1024 )) MB, needed: $(( needed_kb / 1024 )) MB." >&2
    echo "  Free up space, lower SWAP_SIZE_GB, or point SWAP_FILE at another disk." >&2
    exit 1
fi

SWAP_CREATED=true

make_swap_with() {
    # $1: "fallocate" or "dd"
    sudo rm -f "$SWAP_FILE"
    if [[ "$1" == "fallocate" ]]; then
        sudo fallocate -l "${SWAP_SIZE_GB}G" "$SWAP_FILE" || return 1
    else
        sudo dd if=/dev/zero of="$SWAP_FILE" bs=1M count=$(( SWAP_SIZE_GB * 1024 )) status=progress || return 1
    fi
    sudo chmod 600 "$SWAP_FILE"
    sudo mkswap "$SWAP_FILE" >/dev/null || return 1
    sudo swapon "$SWAP_FILE" || return 1
}

# fallocate is instant; on filesystems where the result cannot be used as swap,
# fall back to writing the file out with dd.
if ! { command -v fallocate >/dev/null 2>&1 && make_swap_with fallocate 2>/dev/null; }; then
    echo "  • fallocate not usable here; writing the swap file with dd (slower)…"
    make_swap_with dd
fi

echo "  ✓ Swap enabled"
swapon --show
echo ""

build_status=0
bash "${SCRIPT_DIR}/build_linux.sh" "${BUILD_ARGS[@]}" || build_status=$?

if [[ "$build_status" -eq 0 ]]; then
    echo ""
    echo "✓ Build finished."
else
    echo ""
    echo "✗ Build failed with exit code ${build_status}." >&2
fi

exit "$build_status"
