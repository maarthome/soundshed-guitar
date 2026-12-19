#!/usr/bin/env bash
#
# Install the built Soundshed Guitar artifacts on the devices. Deploy only - nothing is
# compiled here; build-soundshed-guitar.sh does that.
#
# Usage:
#   ./deploy-soundshed-guitar.sh              deploy to every device below
#   ./deploy-soundshed-guitar.sh --pistomp    one device only (flags can be combined)
#   ./deploy-soundshed-guitar.sh --dry-run    show what would be copied where, change nothing
#   ./deploy-soundshed-guitar.sh -?           this help
#
# Devices (no flag = all of them):
#   --pistomp     pi-Stomp          pistomp@pistomp.local   LV2 only, needs the Pi 5 build
#   --zynthian    Zynthian          root@zynthian.local     LV2 only, needs the Pi 5 build
#   --pipedal     PiPedal           pipedal@pipedal.local   LV2 only, needs the Pi 4 build
#   --local       this dev Pi 5     no ssh                  the app and the LV2
#
# Where things go:
#   pi-Stomp      plugins   ~/.lv2/<each>.lv2                       (PISTOMP_LV2_DIR)
#   Zynthian      plugins   /usr/local/lib/lv2/<each>.lv2           (ZYN_LV2_DIR)
#                           not /usr/lib/lv2: a bundle there shows up twice and
#                           Zynthian warns about duplicates
#   PiPedal       plugins   /usr/lib/lv2/<each>.lv2                 (PIPEDAL_LV2_DIR, sudo)
#   dev Pi 5      plugins   ~/.lv2/<each>.lv2                       (LOCAL_LV2_DIR)
#                 app       /opt/Soundshed/soundshed-guitar         (LOCAL_APP_DIR, sudo)
#                           the standalone app this Pi runs on its own display
#
# The standalone app goes to the dev Pi only: the other three are plugin hosts and run
# the LV2, not the app.
#
# Options:
#   --no-app        don't install the standalone app on the dev Pi
#   --no-restart    don't restart the host's services after copying
#   --dry-run       list what would happen, copy nothing
#   -?, -h, --help  this help
#
# Environment:
#   PISTOMP=pistomp@pistomp.local    ssh target, this is the default
#   ZYNTHIAN=root@zynthian.local     ssh target, this is the default
#   PIPEDAL=pipedal@pipedal.local    ssh target, this is the default
#   SSH_TIMEOUT=8                    seconds to wait for a device before skipping it
#
# A device that cannot be reached, or has no build for its CPU, is skipped; the others
# still get their copy. What was skipped is listed at the end and the exit code is 1.
# A device whose build has no LV2 in it (an --app-only build) is skipped the same way.

set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
ROOT="$PWD"

PISTOMP="${PISTOMP:-pistomp@pistomp.local}"
ZYNTHIAN="${ZYNTHIAN:-root@zynthian.local}"
PIPEDAL="${PIPEDAL:-pipedal@pipedal.local}"
SSH_TIMEOUT="${SSH_TIMEOUT:-8}"

PISTOMP_LV2_DIR="${PISTOMP_LV2_DIR:-.lv2}"          # relative = the ssh user's home
# Not /usr/lib/lv2: a bundle there shows up twice in Zynthian and it warns about duplicates
ZYN_LV2_DIR="${ZYN_LV2_DIR:-/usr/local/lib/lv2}"
PIPEDAL_LV2_DIR="${PIPEDAL_LV2_DIR:-/usr/lib/lv2}"
LOCAL_LV2_DIR="${LOCAL_LV2_DIR:-$HOME/.lv2}"
LOCAL_APP_DIR="${LOCAL_APP_DIR:-/opt/Soundshed}"

DO_APP=1
DO_RESTART=1
DRY_RUN=0
TARGETS=()
SKIPPED=()
DONE=()

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --pistomp)      TARGETS+=(pistomp) ;;
        --zynthian)     TARGETS+=(zynthian) ;;
        --pipedal)      TARGETS+=(pipedal) ;;
        --local)        TARGETS+=(local) ;;
        --no-app)       DO_APP=0 ;;
        --no-restart)   DO_RESTART=0 ;;
        --dry-run)      DRY_RUN=1 ;;
        '-?'|-h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1 (see -?)" >&2; exit 1 ;;
    esac
    shift
done

[ ${#TARGETS[@]} -gt 0 ] || TARGETS=(pistomp zynthian pipedal local)

log()  { printf '\n==> %s\n' "$*"; }
run()  { if [ "$DRY_RUN" = "1" ]; then echo "    would run: $*"; else "$@"; fi; }
skip() { SKIPPED+=("$1: $2"); echo "    SKIPPED - $2"; }

# Which staging folder a device needs: the Pi 4 cannot run cortex-a76 code, and the
# untuned build runs anywhere, so it stands in for either.
dist_for() {
    local target="$1" t
    local -a order
    case "$target" in
        pipedal) order=(a72 generic) ;;
        *)       order=(a76 generic) ;;
    esac
    for t in "${order[@]}"; do
        if [ -d "$ROOT/linux-dist-aarch64-$t" ]; then
            echo "$ROOT/linux-dist-aarch64-$t"
            return 0
        fi
    done
    return 1
}

missing_build_hint() {
    case "$1" in
        pipedal) echo "no Pi 4 build found - run ./build-soundshed-guitar.sh --pi4" ;;
        *)       echo "no Pi 5 build found - run ./build-soundshed-guitar.sh" ;;
    esac
}

reachable() {
    [ "$DRY_RUN" = "1" ] && return 0
    ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" -o StrictHostKeyChecking=accept-new \
        "$1" true 2>/dev/null
}

bundles_in() {
    local dist="$1" b
    for b in "$dist"/usr/lib/lv2/*.lv2; do
        [ -d "$b" ] && printf '%s\n' "$b"
    done
}

has_lv2() { [ -n "$(bundles_in "$1")" ]; }

copy_bundles_remote() {
    # $1 dist, $2 ssh target, $3 remote lv2 dir, $4 "sudo" or empty
    local dist="$1" tgt="$2" dir="$3" as_root="$4" bundle name
    local -a rsync_path=()
    [ -z "$as_root" ] || rsync_path=(--rsync-path="sudo rsync")
    while read -r bundle; do
        name="$(basename "$bundle")"
        echo "    $name -> $dir/$name"
        run rsync -a --delete "${rsync_path[@]}" "$bundle/" "$tgt:$dir/$name/"
    done < <(bundles_in "$dist")
}

deploy_pistomp() {
    local dist="$1"
    log "pi-Stomp ($PISTOMP)"
    echo "    using $(basename "$dist")"
    run ssh "$PISTOMP" "mkdir -p '$PISTOMP_LV2_DIR'"
    copy_bundles_remote "$dist" "$PISTOMP" "$PISTOMP_LV2_DIR" ""
    if [ "$DO_RESTART" = "1" ]; then
        echo "    restarting mod-host and mod-ui"
        run ssh -t "$PISTOMP" 'sudo systemctl restart mod-host mod-ui'
    fi
}

deploy_zynthian() {
    local dist="$1"
    log "Zynthian ($ZYNTHIAN)"
    echo "    using $(basename "$dist")"
    run ssh "$ZYNTHIAN" "mkdir -p '$ZYN_LV2_DIR'"
    copy_bundles_remote "$dist" "$ZYNTHIAN" "$ZYN_LV2_DIR" ""
    if [ "$DO_RESTART" = "1" ]; then
        echo "    restarting Zynthian"
        run ssh "$ZYNTHIAN" 'systemctl restart zynthian'
    fi
}

deploy_pipedal() {
    local dist="$1"
    log "PiPedal ($PIPEDAL)"
    echo "    using $(basename "$dist")"
    echo "    written as root into $PIPEDAL_LV2_DIR"
    run ssh "$PIPEDAL" "sudo mkdir -p '$PIPEDAL_LV2_DIR'"
    copy_bundles_remote "$dist" "$PIPEDAL" "$PIPEDAL_LV2_DIR" sudo
    if [ "$DO_RESTART" = "1" ]; then
        echo "    restarting pipedald so it rescans the plugins"
        run ssh -t "$PIPEDAL" 'sudo systemctl restart pipedald'
    fi
}

deploy_local() {
    local dist="$1" bundle name app
    log "this dev Pi 5 (no ssh)"
    echo "    using $(basename "$dist")"
    run mkdir -p "$LOCAL_LV2_DIR"
    while read -r bundle; do
        name="$(basename "$bundle")"
        echo "    $name -> $LOCAL_LV2_DIR/$name"
        run rsync -a --delete "$bundle/" "$LOCAL_LV2_DIR/$name/"
    done < <(bundles_in "$dist")
    app="$dist/opt/Soundshed/soundshed-guitar"
    if [ "$DO_APP" = "1" ]; then
        if [ -d "$app" ]; then
            echo "    app -> $LOCAL_APP_DIR/soundshed-guitar (needs sudo)"
            run sudo mkdir -p "$LOCAL_APP_DIR"
            run sudo rsync -a --delete "$app/" "$LOCAL_APP_DIR/soundshed-guitar/"
        else
            echo "    no standalone app in this build, skipping the app install"
        fi
    fi
    echo "    note: a PiPedal or MOD host running here rescans only after its own restart"
}

for target in "${TARGETS[@]}"; do
    if ! dist="$(dist_for "$target")"; then
        log "$target"
        skip "$target" "$(missing_build_hint "$target")"
        continue
    fi
    if [ "$target" != "local" ] && ! has_lv2 "$dist"; then
        log "$target"
        skip "$target" "$(basename "$dist") has no LV2 bundles - build without --app-only"
        continue
    fi
    case "$target" in
        pistomp)  ssh_target="$PISTOMP" ;;
        zynthian) ssh_target="$ZYNTHIAN" ;;
        pipedal)  ssh_target="$PIPEDAL" ;;
        local)    ssh_target="" ;;
    esac
    if [ -n "$ssh_target" ] && ! reachable "$ssh_target"; then
        log "$target ($ssh_target)"
        skip "$target" "cannot reach $ssh_target (powered off, or no ssh key?)"
        continue
    fi
    case "$target" in
        pistomp)  deploy_pistomp  "$dist" ;;
        zynthian) deploy_zynthian "$dist" ;;
        pipedal)  deploy_pipedal  "$dist" ;;
        local)    deploy_local    "$dist" ;;
    esac
    DONE+=("$target")
done

log "Summary"
[ ${#DONE[@]} -eq 0 ] || printf '    deployed: %s\n' "${DONE[*]}"
if [ ${#SKIPPED[@]} -gt 0 ]; then
    echo "    skipped:"
    printf '      %s\n' "${SKIPPED[@]}"
    exit 1
fi
echo "    nothing skipped"
