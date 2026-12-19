#!/usr/bin/env bash
#
# Build Soundshed Guitar for the Raspberry Pi devices. Build only - nothing is copied
# to a device here; deploy-soundshed-guitar.sh does that.
#
# A wrapper around upstream's build_linux.sh, which does the real work and keeps
# getting fixes. This adds the temporary swap file the Pi needs, the per-CPU tuning,
# and a separate build and staging folder per tuning.
#
# Usage:
#   ./build-soundshed-guitar.sh                 standalone app + LV2, for the Pi 5
#   ./build-soundshed-guitar.sh --pi4           for the Pi 4 (cortex-a72) - the PiPedal
#   ./build-soundshed-guitar.sh --app-only      only the standalone app, much quicker
#   ./build-soundshed-guitar.sh -?              this help
#
# Options:
#   --pi5             build for the Pi 5 (cortex-a76): pi-Stomp, Zynthian, dev Pi. The default.
#   --pi4             build for the Pi 4 (cortex-a72): the PiPedal. Not built unless asked for.
#   --generic         no CPU tuning; runs on any 64-bit Pi
#   --app-only        standalone app only: no LV2, VST3, CLAP or zip. The dev Pi runs the
#                     app itself, so this is all it needs, and it is much quicker.
#   --native-ui       also build Nano Q's native UI (needs more packages and build time;
#                     the Pi uses the web UI)
#   --zip             also make the .zip archive (off by default)
#   --clean           remove this tuning's build folder first
#   --no-swap         don't create the temporary swap file
#   -?, -h, --help    this help
#   Anything else is passed straight to build_linux.sh, for example --skip-ts
#
# Environment:
#   JOBS=4               parallel jobs for the app build (passed as --jobs)
#   LV2_JOBS=1           parallel jobs for the LV2 build (passed as --lv2-jobs); 1 by
#                        default because the LV2 link is the memory-hungry step
#   SWAP_SIZE_GB=4       size of the temporary swap file
#   SWAP_FILE=path       where to put it (default /var/tmp/soundshed-build.swap)
#   SOUNDSHED_BUILD_ENV  a file of personal build settings to load first, e.g. your
#                        Tone3000 publishable key (default
#                        ~/.config/soundshed-guitar/build.env)
#
# Build and staging folders, one per tuning:
#   Pi 5      juce/builds-linux-aarch64-a76      linux-dist-aarch64-a76
#   Pi 4      juce/builds-linux-aarch64-a72      linux-dist-aarch64-a72
#   generic   juce/builds-linux-aarch64-generic  linux-dist-aarch64-generic
#
# In the staging folder:
#   opt/Soundshed/soundshed-guitar/soundshed-guitar   the standalone app
#   usr/lib/lv2/*.lv2                                 the LV2 bundles
#
# Without --app-only, upstream's script also builds VST3 and CLAP: it has no flag to
# leave only those out, so they come along with the LV2.
#
# Run as your normal user, not with sudo: the script calls sudo itself, for the swap
# commands only, so the build output stays owned by you.

set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
ROOT="$PWD"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Run this script as your normal user, not as root or with sudo." >&2
    exit 1
fi

# Personal build settings that do not belong in the repository, such as your own
# Tone3000 publishable key (Settings > Tone3000 sign-in needs one).
BUILD_ENV_FILE="${SOUNDSHED_BUILD_ENV:-${HOME}/.config/soundshed-guitar/build.env}"
if [[ -f "$BUILD_ENV_FILE" ]]; then
    echo "==> Build settings from ${BUILD_ENV_FILE}"
    # shellcheck disable=SC1090
    source "$BUILD_ENV_FILE"
fi

SWAP_SIZE_GB="${SWAP_SIZE_GB:-4}"
SWAP_FILE="${SWAP_FILE:-/var/tmp/soundshed-build.swap}"
LV2_JOBS="${LV2_JOBS:-1}"
APP_ONLY=false
NATIVE_UI=false
WITH_ZIP=false
DO_CLEAN=0
DO_SWAP=1
TUNINGS=()
PASSTHROUGH=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pi5)          TUNINGS+=(a76) ;;
        --pi4)          TUNINGS+=(a72) ;;
        --generic)      TUNINGS+=(generic) ;;
        --app-only)     APP_ONLY=true ;;
        --native-ui)    NATIVE_UI=true ;;
        --zip)          WITH_ZIP=true ;;
        --clean)        DO_CLEAN=1 ;;
        --no-swap)      DO_SWAP=0 ;;
        '-?'|-h|--help) usage; exit 0 ;;
        *)              PASSTHROUGH+=("$1") ;;
    esac
    shift
done

# No tuning asked for means the Pi 5 one. The Pi 4 build is never implied: it is only
# for the PiPedal, and building both by default would double every build.
[[ ${#TUNINGS[@]} -gt 0 ]] || TUNINGS=(a76)

if [[ ! "$SWAP_SIZE_GB" =~ ^[0-9]+$ || "$SWAP_SIZE_GB" -lt 1 ]]; then
    echo "SWAP_SIZE_GB must be a positive whole number (received: '${SWAP_SIZE_GB}')." >&2
    exit 1
fi

cpuflags_of() { case "$1" in a76) echo "-mcpu=cortex-a76" ;; a72) echo "-mcpu=cortex-a72" ;; *) echo "" ;; esac; }
builddir_of() { echo "$ROOT/juce/builds-linux-aarch64-$1"; }
distdir_of()  { echo "$ROOT/linux-dist-aarch64-$1"; }
device_of()   { case "$1" in a76) echo "pi-Stomp, Zynthian, dev Pi" ;; a72) echo "PiPedal" ;; *) echo "any 64-bit Pi" ;; esac; }

SWAP_CREATED=false
swap_is_active() { grep -Fxq "$SWAP_FILE" < <(swapon --noheadings --show=NAME 2>/dev/null); }
cleanup() {
    local exit_code=$?
    trap - EXIT INT TERM
    if [[ "$SWAP_CREATED" == true ]]; then
        echo
        echo "==> Removing temporary swap file"
        if swap_is_active; then
            sudo swapoff "$SWAP_FILE" || echo "  swapoff failed for ${SWAP_FILE}" >&2
        fi
        sudo rm -f "$SWAP_FILE" || echo "  could not delete ${SWAP_FILE}; remove it by hand." >&2
    fi
    exit "$exit_code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

add_swap() {
    local swap_dir needed_kb available_kb
    swap_dir="$(dirname "$SWAP_FILE")"
    if swap_is_active; then
        echo "==> Swap file already active"
        return
    fi
    needed_kb=$(( SWAP_SIZE_GB * 1024 * 1024 + 512 * 1024 ))
    available_kb="$(df --output=avail -k "$swap_dir" | tail -n 1 | tr -d ' ')"
    if [[ "$available_kb" -lt "$needed_kb" ]]; then
        echo "Not enough free disk space in ${swap_dir} for a ${SWAP_SIZE_GB} GB swap file." >&2
        echo "  Free: $(( available_kb / 1024 )) MB, needed: $(( needed_kb / 1024 )) MB." >&2
        exit 1
    fi
    SWAP_CREATED=true
    make_swap_with() {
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
        echo "  fallocate not usable here; writing the swap file with dd (slower)"
        make_swap_with dd
    fi
    echo "==> Swap enabled"
}

build_one() {
    local tuning="$1" build_dir dist_dir
    build_dir="$(builddir_of "$tuning")"
    dist_dir="$(distdir_of "$tuning")"

    echo
    echo "############ $tuning build  ($(device_of "$tuning")) ############"

    [[ $DO_CLEAN -eq 0 ]] || { echo "==> Removing $build_dir"; rm -rf "$build_dir"; }

    local args=(--build-dir "$build_dir" --dist-dir "$dist_dir" --lv2-jobs "$LV2_JOBS")
    [[ -z "${JOBS:-}" ]] || args+=(--jobs "$JOBS")
    [[ "$NATIVE_UI" == true ]] || args+=(--no-native-ui)
    if [[ "$APP_ONLY" == true ]]; then
        args+=(--standalone-only --no-zip)
    elif [[ "$WITH_ZIP" == false ]]; then
        args+=(--no-zip)
    fi
    [[ ${#PASSTHROUGH[@]} -eq 0 ]] || args+=("${PASSTHROUGH[@]}")

    local flags
    flags="$(cpuflags_of "$tuning")"
    if [[ -n "$flags" ]]; then
        echo "==> CPU tuning: $flags (needs that core or newer to run)"
    else
        echo "==> Untuned build, runs on any 64-bit Pi"
    fi

    GUITARFX_CPU_FLAGS="$flags" bash "$ROOT/build_linux.sh" "${args[@]}"
}

[[ $DO_SWAP -eq 0 ]] || add_swap

for tuning in "${TUNINGS[@]}"; do
    build_one "$tuning"
done

echo
echo "==> Done"
for tuning in "${TUNINGS[@]}"; do
    echo "    $tuning -> $(distdir_of "$tuning")   ($(device_of "$tuning"))"
done
echo "    Nothing was copied to a device. Run ./deploy-soundshed-guitar.sh for that."
