#!/usr/bin/env python3
"""Screen keyboard for plugin windows in the Pi kiosk (my_gui).

A hosted plugin draws its own window (ToobML, say), so Soundshed's on-screen keyboard cannot reach
it, and the plugin does not tell the system when one of its fields is being edited. This helper
runs wvkbd hidden and:

  * shows it on a double tap inside any plugin window (every plugin the plugin host can load:
    LV2, VST3, CLAP), the way a value is opened for editing,
  * hides it after Enter or Escape is typed on it,
  * hides it on a tap in Soundshed's own window, where the app's own keyboard takes over.

Taps are read from X (the app and its plugin windows run under Xwayland) with `xinput test-xi2`,
and the window under the tap with `xdotool` and `xwininfo`. A plugin draws in child windows
without a name, so the name is taken from the first window up the tree that has one: the plugin
window Soundshed opens is titled with the plugin's name, Soundshed's own window "Soundshed
Guitar". Without those tools only wvkbd runs, and the double tap on a window's title bar
(tools/pi-kiosk/labwc/rc.xml) still toggles it.

Started by run_pi_kiosk.sh. What it sees goes to ~/.cache/soundshed-plugin-keyboard.log.
"""

import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time

TAP_SECONDS = 0.45          # a press longer than this is a drag or a hold, not a tap
TAP_PIXELS = 12             # nor is one that moved further than this
DOUBLE_TAP_SECONDS = 0.5    # the second tap of a double tap comes within this
DOUBLE_TAP_PIXELS = 30      # and this close to the first
MAIN_WINDOW_HINTS = ("soundshed",)   # window names that are Soundshed itself (lower case)

# Type wvkbd's keys into the plugin with xdotool. Off (SOUNDSHED_PLUGIN_KEYBOARD_FORWARD=0) where
# wvkbd's own keys do reach the plugin, or every key would arrive twice.
FORWARD_KEYS = os.environ.get("SOUNDSHED_PLUGIN_KEYBOARD_FORWARD", "1") != "0" and bool(shutil.which("xdotool"))

LOG_PATH = os.path.expanduser("~/.cache/soundshed-plugin-keyboard.log")


def log(message):
    try:
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        with open(LOG_PATH, "a", encoding="utf-8") as handle:
            handle.write(time.strftime("%H:%M:%S ") + message + "\n")
    except OSError:
        pass


class Keyboard:
    def __init__(self):
        self.process = subprocess.Popen(
            # Numbers first: a plugin's fields are mostly values. landscapespecial (the 800x480
            # screen is landscape) has 1-0, "-", ".", Backspace, Enter and Esc; Abc on it goes
            # to the letters. special is the same for a portrait screen.
            # stdbuf -o0: wvkbd prints with stdio, which holds its output back when it goes to a
            # pipe, so Enter and Escape would never reach watch_keys.
            (["stdbuf", "-o0"] if shutil.which("stdbuf") else []) + [
                "wvkbd-mobintl", "--hidden", "-L", "190", "-o",
                "--landscape-layers", "landscapespecial,landscape",
                "-l", "special,full",
            ],
            stdout=subprocess.PIPE,
        )
        self.visible = False

    def _signal(self, number):
        if self.process.poll() is None:
            self.process.send_signal(number)

    def show(self, why):
        if not self.visible:
            log("show: " + why)
        self.visible = True
        self._signal(signal.SIGUSR2)

    def hide(self, why):
        if self.visible:
            log("hide: " + why)
        self.visible = False
        self._signal(signal.SIGUSR1)

    def watch_keys(self):
        """wvkbd -o prints what each key types: Enter is a line break, Escape the ESC character.

        On the Pi the keys wvkbd sends do not reach a plugin's X11 window, so each one is typed
        into it again with xdotool (X's own input, which Xwayland delivers). Enter and Escape end
        the edit and hide the keyboard.
        """
        while True:
            data = self.process.stdout.read1(64) if hasattr(self.process.stdout, "read1") else self.process.stdout.read(1)
            if not data:
                return
            for byte in data:
                char = chr(byte)
                if char in "\n\r":
                    forward_key("Return")
                    self.hide("key enter")
                elif char == "\x1b":
                    forward_key("Escape")
                    self.hide("key escape")
                elif char in "\x08\x7f":
                    forward_key("BackSpace")
                elif char == "\t":
                    forward_key("Tab")
                elif char.isprintable():
                    forward_text(char)


def forward_key(name):
    if FORWARD_KEYS:
        run(["xdotool", "key", "--clearmodifiers", name])


def forward_text(text):
    if FORWARD_KEYS:
        run(["xdotool", "type", "--clearmodifiers", "--delay", "0", text])


def run(command):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=2).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def window_name(window):
    """The name of `window`, or of the nearest window above it that has one."""
    for _ in range(12):
        if not window:
            return ""
        name = run(["xdotool", "getwindowname", window]).strip()
        if name:
            return name
        tree = run(["xwininfo", "-children", "-id", window])
        match = re.search(r"Parent window id: (0x[0-9a-fA-F]+)", tree)
        if not match or "(the root window)" in tree.split("Parent window id:", 1)[1].splitlines()[0]:
            return ""
        window = match.group(1)
    return ""


def deepest_window_at(window, x, y):
    """The innermost child of `window` that covers the screen point x, y: a plugin draws in a
    window of its own inside the one Soundshed opens, and only that one takes its keys."""
    for _ in range(12):
        tree = run(["xwininfo", "-children", "-id", window])
        hit = None
        # Child lines read: 0x... "name": ("res" "class")  WxH+x+y  +absx+absy
        for line in tree.splitlines():
            match = re.match(r"\s+(0x[0-9a-fA-F]+) .*?(\d+)x(\d+)[+-]-?\d+[+-]-?\d+\s+\+(-?\d+)\+(-?\d+)", line)
            if not match:
                continue
            child, width, height, left, top = match.group(1), *map(int, match.groups()[1:])
            if left <= x < left + width and top <= y < top + height:
                hit = child  # later children are drawn above earlier ones
        if not hit:
            return window
        window = hit
    return window


def focus_plugin_window(x, y):
    """Give X keyboard focus to the plugin's own window under x, y, so typed keys reach it."""
    shell = run(["xdotool", "getmouselocation", "--shell"])
    values = dict(line.split("=", 1) for line in shell.splitlines() if "=" in line)
    top = values.get("WINDOW", "")
    if not top:
        return
    target = deepest_window_at(top, x, y)
    run(["xdotool", "windowfocus", target])
    log(f"focus {target} (window {top})")


def pointer_and_window():
    """The pointer position and the name of the window under it."""
    shell = run(["xdotool", "getmouselocation", "--shell"])
    values = dict(line.split("=", 1) for line in shell.splitlines() if "=" in line)
    x = int(values.get("X", "0") or 0)
    y = int(values.get("Y", "0") or 0)
    return x, y, window_name(values.get("WINDOW", ""))


def watch_taps(keyboard):
    events = subprocess.Popen(
        ["xinput", "test-xi2", "--root"],
        stdout=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    pressed_at = None
    pressed_where = (0, 0)
    last_tap = None
    event_type = re.compile(r"EVENT type \d+ \((\w+)\)")

    for line in events.stdout:
        match = event_type.search(line)
        if not match:
            continue
        kind = match.group(1)
        if kind in ("RawButtonPress", "RawTouchBegin"):
            pressed_at = time.monotonic()
            pressed_where = pointer_and_window()[:2]
        elif kind in ("RawButtonRelease", "RawTouchEnd") and pressed_at is not None:
            held = time.monotonic() - pressed_at
            pressed_at = None
            x, y, name = pointer_and_window()
            moved = abs(x - pressed_where[0]) + abs(y - pressed_where[1])
            if held > TAP_SECONDS or moved > TAP_PIXELS:
                continue
            lowered = name.lower()
            if not name:
                log(f"tap at {x},{y} in a window without a name: ignored")
                continue
            if any(hint in lowered for hint in MAIN_WINDOW_HINTS):
                last_tap = None
                keyboard.hide(f"tap in '{name}'")
                continue
            now = time.monotonic()
            if (
                last_tap is not None
                and now - last_tap[0] <= DOUBLE_TAP_SECONDS
                and abs(x - last_tap[1]) + abs(y - last_tap[2]) <= DOUBLE_TAP_PIXELS
            ):
                last_tap = None
                focus_plugin_window(x, y)
                keyboard.show(f"double tap in '{name}' at {x},{y}")
            else:
                last_tap = (now, x, y)


def main():
    if not shutil.which("wvkbd-mobintl"):
        log("wvkbd-mobintl not found; nothing to do")
        return 0

    keyboard = Keyboard()
    threading.Thread(target=keyboard.watch_keys, daemon=True).start()

    missing = [tool for tool in ("xinput", "xdotool") if not shutil.which(tool)]
    if missing:
        log("missing " + ", ".join(missing) + ": keyboard only by the title bar's double tap")
    elif not os.environ.get("DISPLAY"):
        log("no DISPLAY: keyboard only by the title bar's double tap")
    else:
        log("watching taps on DISPLAY " + os.environ["DISPLAY"])
        threading.Thread(target=watch_taps, args=(keyboard,), daemon=True).start()

    return keyboard.process.wait()


if __name__ == "__main__":
    sys.exit(main())
