#!/usr/bin/env bash
# run_pi_kiosk_x11.sh — Show Soundshed Guitar full screen on the Pi's own display,
# under Xorg + openbox instead of labwc.
#
# Why this exists: hosted Windows plugins (via vstbridge/yabridge + Wine) draw into
# their own X11 window, which Soundshed then embeds into its editor area. Under
# labwc that window travels through XWayland, and labwc's X window manager cannot
# service the cross-client property and configure requests the embed depends on —
# the editor comes up blank and the journal fills with
#   [xwayland/xwm.c] Failed to get window property
#   xcb error: op ConfigureWindow / MapWindow / ChangeProperty, code Window
# On a real X server the same plugin draws correctly, so this launcher runs the
# kiosk on Xorg, where Soundshed and the Wine host are both ordinary X clients.
#
# Use run_pi_kiosk.sh instead if you are not hosting Windows plugins — labwc is
# lighter and this script exists only to take XWayland out of the path.
#
# Usage: ./run_pi_kiosk_x11.sh [start|stop|restart|status|log] [app options]
#   start     Start the app on the local display (default)
#   stop      Close the app and the display session
#   restart   stop, then start
#   status    Show whether it is running
#   log       Follow the app's output (Ctrl+C to leave)
#
# Anything after the command is passed to the app after --kiosk.
#
# Environment:
#   SOUNDSHED_APP   Path to the executable
#                   (default: linux-dist-arm64/opt/Soundshed/soundshed-guitar/soundshed-guitar
#                    next to this script)
#   SOUNDSHED_VT    Virtual terminal to use (default: 7)
#   SOUNDSHED_DISPLAY  X display number (default: :0)
#   SOUNDSHED_AUDIO_PRIO
#                   Realtime priority of the app's audio thread, 1 to 95 (default: 70)
#   SOUNDSHED_WINEDEBUG
#                   Wine log level for hosted plugins (default: fixme-all). Plugins
#                   drawing with Direct2D emit a fixme per frame on Wine's stubs;
#                   left on, that spam costs CPU and floods the journal. Set it to
#                   an empty string to see everything again while debugging.
#
# Packages: sudo apt install xserver-xorg xinit openbox
# Screen keyboard for plugin windows, as in run_pi_kiosk.sh:
#   sudo apt install python3-tk xinput xdotool x11-utils wmctrl
#
# Starting also sets the CPU governor to "performance", as run_pi_kiosk.sh does.
#
# Run it as your normal user, not with sudo: the script calls sudo itself.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT="soundshed-kiosk-x11"
VT="${SOUNDSHED_VT:-7}"
DISPLAY_NUM="${SOUNDSHED_DISPLAY:-:0}"
AUDIO_PRIO="${SOUNDSHED_AUDIO_PRIO:-70}"
WINEDEBUG_VALUE="${SOUNDSHED_WINEDEBUG-fixme-all}"
APP="${SOUNDSHED_APP:-${SCRIPT_DIR}/linux-dist-arm64/opt/Soundshed/soundshed-guitar/soundshed-guitar}"
SESSION_RC="${XDG_RUNTIME_DIR:-/tmp}/soundshed-kiosk-x11-session.sh"

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Run this script as your normal user, not as root or with sudo." >&2
    exit 1
fi

is_running() {
    systemctl is-active --quiet "$UNIT"
}

# The X session: a window manager, the optional plugin keyboard, then the app.
# xinit ends the X server when this script returns, so the kiosk stops with the
# app rather than leaving an empty screen — the same behaviour labwc --exit gives
# in run_pi_kiosk.sh.
write_session_rc() {
    local keyboard_line="" tool missing=""
    for tool in xinput xdotool xwininfo; do
        command -v "$tool" >/dev/null 2>&1 || missing+=" $tool"
    done
    python3 -c "import tkinter" >/dev/null 2>&1 || missing+=" python3-tk"
    if [[ -z "$missing" ]]; then
        keyboard_line="python3 $(printf '%q' "${SCRIPT_DIR}/tools/pi-kiosk/plugin-keyboard.py") &"
    else
        echo "  (No screen keyboard for plugin windows, missing:${missing}."
        echo "   sudo apt install python3-tk xinput xdotool x11-utils wmctrl)"
    fi

    {
        echo '#!/bin/sh'
        echo '# Written by run_pi_kiosk_x11.sh. Safe to delete.'
        echo 'openbox &'
        echo 'WM_PID=$!'
        [[ -n "$keyboard_line" ]] && echo "$keyboard_line"
        printf 'exec '
        printf '%q ' "$APP" --kiosk "$@"
        echo
    } > "$SESSION_RC"
    chmod +x "$SESSION_RC"
}

start() {
    if is_running; then
        echo "Already running. Use '$0 restart' to start it again." >&2
        exit 1
    fi

    if [[ ! -x "$APP" ]]; then
        echo "✗ No executable at ${APP}" >&2
        echo "  Build first (./build-soundshed-guitar.sh), or set SOUNDSHED_APP." >&2
        exit 1
    fi

    local tool missing=""
    for tool in Xorg xinit openbox; do
        command -v "$tool" >/dev/null 2>&1 || missing+=" $tool"
    done
    if [[ -n "$missing" ]]; then
        echo "✗ Missing:${missing}" >&2
        echo "  sudo apt install xserver-xorg xinit openbox" >&2
        exit 1
    fi

    if [[ ! "$AUDIO_PRIO" =~ ^[0-9]+$ || "$AUDIO_PRIO" -lt 1 || "$AUDIO_PRIO" -gt 95 ]]; then
        echo "SOUNDSHED_AUDIO_PRIO must be a number from 1 to 95 (received: '${AUDIO_PRIO}')." >&2
        exit 1
    fi

    write_session_rc "$@"

    # Full clock speed, for audio without dropouts. Not every machine has the control.
    local governor
    for governor in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        if [[ -e "$governor" ]]; then
            echo performance | sudo tee "$governor" >/dev/null || true
        fi
    done

    # A stale lock from a killed X server stops the next one starting.
    local lock="/tmp/.X${DISPLAY_NUM#:}-lock"
    if [[ -e "$lock" ]] && ! pgrep -x Xorg >/dev/null 2>&1; then
        sudo rm -f "$lock" "/tmp/.X11-unix/X${DISPLAY_NUM#:}" || true
    fi

    # A failed earlier run can leave the unit name taken.
    sudo systemctl reset-failed "$UNIT" 2>/dev/null || true

    sudo chvt "$VT"
    # -keeptty: the tty is systemd's, not the X server's to claim.
    # -nolisten tcp: no network clients; the Wine host connects over the local socket.
    sudo systemd-run --unit="$UNIT" --collect --quiet \
        -p User="$(id -un)" \
        -p PAMName=login \
        -p TTYPath="/dev/tty${VT}" \
        -p StandardInput=tty-fail \
        -p StandardOutput=journal \
        -p StandardError=journal \
        -p LimitRTPRIO=95 \
        -p LimitMEMLOCK=infinity \
        -p Environment="SOUNDSHED_AUDIO_PRIO=${AUDIO_PRIO}" \
        -p Environment="WINEDEBUG=${WINEDEBUG_VALUE}" \
        "$(command -v xinit)" "$SESSION_RC" -- "$DISPLAY_NUM" "vt${VT}" -keeptty -nolisten tcp

    echo "✓ Started on the local display (tty${VT}, X display ${DISPLAY_NUM})."
    echo "  Log:  $0 log"
    echo "  Stop: $0 stop"
}

stop() {
    if is_running; then
        sudo systemctl stop "$UNIT"
        echo "✓ Stopped."
    else
        echo "Not running."
    fi
    rm -f "$SESSION_RC" 2>/dev/null || true
    # Back to the text console.
    sudo chvt 1 2>/dev/null || true
}

command="${1:-start}"
[[ $# -gt 0 ]] && shift

case "$command" in
    start)   start "$@" ;;
    stop)    stop ;;
    restart) stop; start "$@" ;;
    status)
        if is_running; then
            echo "Running on ${DISPLAY_NUM} (tty${VT})."
        else
            echo "Not running."
        fi
        ;;
    log)     exec journalctl -u "$UNIT" -f ;;
    -h|--help|help)
        sed -n '2,46p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        ;;
    *)
        echo "Unknown command: ${command}" >&2
        echo "Usage: $0 [start|stop|restart|status|log] [app options]" >&2
        exit 1
        ;;
esac
