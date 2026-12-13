#!/usr/bin/env python3
"""Screen keyboard for plugin windows in the Pi kiosk (my_gui).

Every hosted plugin (LV2, VST3, CLAP) draws its own window, which Soundshed's on-screen keyboard
cannot reach, and the plugin does not tell the system when one of its fields is being edited.
This helper shows a simple keyboard of its own:

  * a double tap inside any plugin window shows it (that is how a value is opened for editing)
    and empties the field, so what is typed replaces the value,
  * keys: 1-0, a-z with Shift, minus, point, comma, Space, Backspace, Clear (empties the field),
    Tab, Esc, Enter, ✕ to close the keyboard alone, and ⌂ to close the keyboard and the plugin
    window, back to Soundshed's main screen,
  * Enter is sent to the plugin, which takes the new value and closes its field, and the
    keyboard hides; Esc is sent, the plugin closes its field keeping the old value, and the
    keyboard hides. A tap anywhere but on the keyboard and in that plugin window hides it too,
    and so does closing the plugin window.

The keyboard is an X11 window that never takes the keyboard focus (override-redirect). On a double
tap the plugin's own innermost window under the tap gets the X focus, and each key is typed into
it with xdotool: keys from a Wayland keyboard do not reach a plugin's X11 window on the Pi.

Taps are read from X (the app and its plugin windows run under Xwayland) with `xinput test-xi2`,
and the window under a tap with `xdotool` and `xwininfo`: the plugin window Soundshed opens is
titled with the plugin's name, Soundshed's own window "Soundshed Guitar".

Needs: sudo apt install python3-tk xinput xdotool x11-utils wmctrl
Started by run_pi_kiosk.sh. What it does goes to ~/.cache/soundshed-plugin-keyboard.log.
"""

import os
import queue
import re
import shutil
import subprocess
import sys
import threading
import time

TAP_SECONDS = 0.45          # a press longer than this is a drag or a hold, not a tap
TAP_PIXELS = 12             # nor is one that moved further than this
DOUBLE_TAP_SECONDS = 0.5    # the second tap of a double tap comes within this
DOUBLE_TAP_PIXELS = 30      # and this close to the first
MAIN_WINDOW_HINTS = ("soundshed guitar",)   # Soundshed's own window (lower case)
KEYBOARD_TITLE = "Plugin keyboard"
KEYBOARD_WIDTH = 440
KEYBOARD_HEIGHT = 165
# Around a double tap: the value field there, and a knob above it. The keyboard stays clear.
KEEP_LEFT, KEEP_RIGHT, KEEP_ABOVE, KEEP_BELOW = 80, 80, 90, 30
MARGIN = 8
CLEAR_AFTER_MS = 200        # wait this long after the double tap before emptying the field

LOG_PATH = os.path.expanduser("~/.cache/soundshed-plugin-keyboard.log")


def log(message):
    try:
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        with open(LOG_PATH, "a", encoding="utf-8") as handle:
            handle.write(time.strftime("%H:%M:%S ") + message + "\n")
    except OSError:
        pass


def run(command):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=2).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


# ── Finding windows ──────────────────────────────────────────────────────────

def window_name(window):
    """The name of `window`, or of the nearest window above it that has one."""
    for _ in range(12):
        if not window:
            return ""
        name = run(["xdotool", "getwindowname", window]).strip()
        if name:
            return name
        tree = run(["xwininfo", "-children", "-id", window])
        match = re.search(r"Parent window id: (0x[0-9a-fA-F]+)(.*)", tree)
        if not match or "root window" in match.group(2):
            return ""
        window = match.group(1)
    return ""


def top_level_window(window):
    """The window at the top of `window`'s tree, directly on the screen: the window Soundshed opens
    for a plugin. A plugin's own drawing windows inside it may have names of their own (the Toob
    plugins' do), so the first named one up the tree is not necessarily it."""
    for _ in range(16):
        if not window:
            return ""
        tree = run(["xwininfo", "-children", "-id", window])
        match = re.search(r"Parent window id: (0x[0-9a-fA-F]+)(.*)", tree)
        if not match:
            return ""
        if "root window" in match.group(2):
            return window
        window = match.group(1)
    return ""


def named_window(window):
    """The nearest window at or above `window` that has a name: the plugin window Soundshed opens."""
    for _ in range(12):
        if not window:
            return ""
        if run(["xdotool", "getwindowname", window]).strip():
            return window
        tree = run(["xwininfo", "-children", "-id", window])
        match = re.search(r"Parent window id: (0x[0-9a-fA-F]+)(.*)", tree)
        if not match or "root window" in match.group(2):
            return ""
        window = match.group(1)
    return ""


def deepest_window_at(window, x, y):
    """The innermost child of `window` covering the screen point x, y: a plugin draws in a
    window of its own inside the one Soundshed opens, and only that one takes its keys."""
    for _ in range(12):
        tree = run(["xwininfo", "-children", "-id", window])
        hit = None
        # Child lines read: 0x... "name": ("res" "class")  WxH+x+y  +absx+absy
        for line in tree.splitlines():
            match = re.match(
                r"\s+(0x[0-9a-fA-F]+) .*?(\d+)x(\d+)[+-]-?\d+[+-]-?\d+\s+\+(-?\d+)\+(-?\d+)", line
            )
            if not match:
                continue
            child = match.group(1)
            width, height, left, top = (int(value) for value in match.groups()[1:])
            if left <= x < left + width and top <= y < top + height:
                hit = child  # later children are drawn above earlier ones
        if not hit:
            return window
        window = hit
    return window


def pointer():
    """The pointer position and the window under it."""
    shell = run(["xdotool", "getmouselocation", "--shell"])
    values = dict(line.split("=", 1) for line in shell.splitlines() if "=" in line)
    return int(values.get("X", "0") or 0), int(values.get("Y", "0") or 0), values.get("WINDOW", "")


# ── Watching taps ─────────────────────────────────────────────────────────────

def watch_taps(events_out):
    """Puts ("show", target, y, why) on a double tap in a plugin window and ("hide", why) on a
    tap in Soundshed's own window."""
    events = subprocess.Popen(
        ["xinput", "test-xi2", "--root"], stdout=subprocess.PIPE, text=True, bufsize=1
    )
    pressed_at = None
    pressed_where = (0, 0)
    last_tap = None
    event_type = re.compile(r"EVENT type \d+ \((\w+)\)")

    # xinput prints an event's type on one line and its details on the lines after it; a button
    # event's "detail:" is the button. Only the left button (1) and touches count: the scroll
    # wheel is buttons 4 to 7, and two scroll steps must not look like a double tap.
    pending = None
    for line in events.stdout:
        match = event_type.search(line)
        if match:
            pending = match.group(1)
            if pending.startswith("RawTouch"):
                kind, pending = pending, None
            else:
                continue
        elif pending and line.strip().startswith("detail:"):
            kind, pending = pending, None
            if kind in ("RawButtonPress", "RawButtonRelease") and line.split(":", 1)[1].strip() != "1":
                continue
        else:
            continue
        if kind in ("RawButtonPress", "RawTouchBegin"):
            pressed_at = time.monotonic()
            pressed_where = pointer()[:2]
            continue
        if kind not in ("RawButtonRelease", "RawTouchEnd") or pressed_at is None:
            continue

        held = time.monotonic() - pressed_at
        pressed_at = None
        x, y, window = pointer()
        if held > TAP_SECONDS or abs(x - pressed_where[0]) + abs(y - pressed_where[1]) > TAP_PIXELS:
            continue

        name = window_name(window)
        lowered = name.lower()
        if name == KEYBOARD_TITLE:
            continue  # a key on the keyboard itself
        if not name:
            events_out.put(("hide", f"tap at {x},{y} outside any named window"))
            last_tap = None
            continue
        if any(hint in lowered for hint in MAIN_WINDOW_HINTS):
            last_tap = None
            events_out.put(("hide", f"tap in '{name}'"))
            continue
        # A tap in any other window than the one the keyboard was opened for also ends it.
        events_out.put(("tap", name))

        now = time.monotonic()
        if (
            last_tap is not None
            and now - last_tap[0] <= DOUBLE_TAP_SECONDS
            and abs(x - last_tap[1]) + abs(y - last_tap[2]) <= DOUBLE_TAP_PIXELS
        ):
            last_tap = None
            target = deepest_window_at(window, x, y)
            events_out.put(("show", target, x, y, name, f"double tap in '{name}' at {x},{y}"))
        else:
            last_tap = (now, x, y)


# ── The keyboard ──────────────────────────────────────────────────────────────

ROWS = [
    ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "⌫"],
    ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "-"],
    ["a", "s", "d", "f", "g", "h", "j", "k", "l", ".", ","],
    ["⇧", "z", "x", "c", "v", "b", "n", "m", "Clear"],
    ["⌂", "✕", "Esc", "Tab", "Space", "Enter"],
]
WIDE = {"Space": 4, "Enter": 3, "Esc": 2, "Tab": 2, "Clear": 3}


def place_keyboard(tap_x, tap_y, screen_w, screen_h):
    """Where the keyboard goes: fully on screen and clear of the value field and knob around the
    tap; below them, else above, else to the right or left; where none fits, where it covers
    the least."""
    keep = (tap_x - KEEP_LEFT, tap_y - KEEP_ABOVE, tap_x + KEEP_RIGHT, tap_y + KEEP_BELOW)
    max_x = screen_w - KEYBOARD_WIDTH - MARGIN
    max_y = screen_h - KEYBOARD_HEIGHT - MARGIN

    def clamp(x, y):
        return max(MARGIN, min(x, max_x)), max(MARGIN, min(y, max_y))

    centre_x = tap_x - KEYBOARD_WIDTH // 2
    centre_y = (keep[1] + keep[3]) // 2 - KEYBOARD_HEIGHT // 2
    candidates = [
        (centre_x, keep[3] + MARGIN),
        (centre_x, keep[1] - KEYBOARD_HEIGHT - MARGIN),
        (keep[2] + MARGIN, centre_y),
        (keep[0] - KEYBOARD_WIDTH - MARGIN, centre_y),
    ]

    def overlap(x, y):
        width = max(0, min(x + KEYBOARD_WIDTH, keep[2]) - max(x, keep[0]))
        height = max(0, min(y + KEYBOARD_HEIGHT, keep[3]) - max(y, keep[1]))
        return width * height

    best, best_overlap = None, None
    for index, (x, y) in enumerate(candidates):
        # Below and above may slide sideways to stay on screen; right and left may slide up and down.
        x, y = (clamp(x, y)[0], y) if index < 2 else (x, clamp(x, y)[1])
        if MARGIN <= x <= max_x and MARGIN <= y <= max_y:
            return x, y
        x, y = clamp(x, y)
        covered = overlap(x, y)
        if best_overlap is None or covered < best_overlap:
            best, best_overlap = (x, y), covered
    return best


class Keyboard:
    def __init__(self, tk):
        self.root = tk.Tk()
        self.root.title(KEYBOARD_TITLE)
        self.root.overrideredirect(True)   # never managed by the compositor, never focused
        self.root.attributes("-topmost", True)
        self.root.configure(bg="#1b1b1f")
        self.target = ""
        self.shift = False
        self.letter_buttons = []
        self.shift_button = None
        self.events = queue.Queue()
        self.width = self.root.winfo_screenwidth()  # the screen's
        self.screen_h = self.root.winfo_screenheight()

        font = ("DejaVu Sans", 12, "bold")
        for row_keys in ROWS:
            row = tk.Frame(self.root, bg="#1b1b1f")
            row.pack(fill="both", expand=True, padx=2, pady=1)
            for key in row_keys:
                special = len(key) > 1 or key in "⌫⇧✕⌂"
                button = tk.Button(
                    row,
                    text=key,
                    font=font,
                    takefocus=0,
                    relief="flat",
                    bd=0,
                    highlightthickness=0,
                    bg="#2e6bd6" if key == "Enter" else ("#3a3a42" if special else "#55555f"),
                    fg="#ffffff",
                    activebackground="#7a7a88",
                    activeforeground="#ffffff",
                    command=lambda k=key: self.press(k),
                )
                button.pack(side="left", fill="both", expand=True, padx=1, ipadx=WIDE.get(key, 1) * 4)
                if len(key) == 1 and key.isalpha():
                    self.letter_buttons.append(button)
                if key == "⇧":
                    self.shift_button = button

        self.owner = ""
        self.root.withdraw()
        self.visible = False
        self.root.after(50, self.poll)
        self.root.after(1000, self.watch_target)

    # Sending keys to the plugin.
    def ensure_focus(self):
        """Give the plugin's window the X focus again only if it lost it: setting it when it is
        already there can make an input field end its edit."""
        if not self.target:
            return
        focused = run(["xdotool", "getwindowfocus"]).strip()
        try:
            same = int(focused or "0", 0) == int(self.target, 0)
        except ValueError:
            same = False
        if not same:
            run(["xdotool", "windowfocus", self.target])

    def send(self, *args):
        self.ensure_focus()
        run(["xdotool", *args])

    def clear_field(self):
        # The field may open with its text selected or not; End then Backspaces empties it
        # either way.
        self.send("key", "--clearmodifiers", "End")
        self.send("key", "--clearmodifiers", "--repeat", "40", "--delay", "0", "BackSpace")

    def press(self, key):
        if key == "⌂":
            self.go_home()
        elif key == "✕":
            self.hide("✕")  # closes the keyboard only; the plugin's field stays as it is
        elif key == "⇧":
            self.set_shift(not self.shift)
        elif key == "⌫":
            self.send("key", "--clearmodifiers", "BackSpace")
        elif key == "Clear":
            self.clear_field()
        elif key == "Tab":
            self.send("key", "--clearmodifiers", "Tab")
        elif key == "Space":
            self.send("key", "--clearmodifiers", "space")
        elif key == "Enter":
            # Return makes the plugin take the typed value and close its field.
            self.send("key", "--clearmodifiers", "Return")
            self.hide("Enter")
        elif key == "Esc":
            # Escape makes the plugin close its field and keep the value it had.
            self.send("key", "--clearmodifiers", "Escape")
            self.hide("Esc")
        else:
            self.send("type", "--clearmodifiers", "--delay", "0", key.upper() if self.shift else key)
            if self.shift:
                self.set_shift(False)

    def go_home(self):
        """⌂: close the keyboard and the plugin window, back to Soundshed's main screen. The window
        is asked to close as its own close button does (WM_DELETE_WINDOW), so Soundshed keeps the
        plugin's state."""
        window = top_level_window(self.target) or named_window(self.target)
        self.hide("⌂")
        if not window:
            log("⌂: no plugin window found")
            return
        for command in (["xdotool", "windowquit", window], ["wmctrl", "-i", "-c", window]):
            try:
                if subprocess.run(command, capture_output=True, timeout=2).returncode == 0:
                    log(f"⌂: closed plugin window {window} with {command[0]}")
                    return
            except (OSError, subprocess.SubprocessError):
                continue
        log("⌂: could not close the plugin window (needs xdotool windowquit or wmctrl)")

    def set_shift(self, on):
        self.shift = on
        for button in self.letter_buttons:
            label = button.cget("text")
            button.configure(text=label.upper() if on else label.lower())
        if self.shift_button is not None:
            self.shift_button.configure(bg="#2e6bd6" if on else "#3a3a42")

    # Showing and hiding.
    def show(self, target, tap_x, tap_y, why):
        self.target = target
        self.ensure_focus()
        x, y = place_keyboard(tap_x, tap_y, self.width, self.screen_h)
        self.root.geometry(f"{KEYBOARD_WIDTH}x{KEYBOARD_HEIGHT}+{x}+{y}")
        self.root.deiconify()
        self.root.lift()
        self.set_shift(False)
        if not self.visible:
            log(f"show: {why} (focus {target})")
        self.visible = True
        # Empty the field once the plugin has opened it, so what is typed replaces the value.
        self.root.after(CLEAR_AFTER_MS, self.clear_field)

    def hide(self, why):
        if self.visible:
            log("hide: " + why)
        self.visible = False
        self.root.withdraw()

    def watch_target(self):
        """Hides the keyboard once the plugin window it types into is gone (closed, removed)."""
        if self.visible and self.target:
            try:
                info = subprocess.run(
                    ["xwininfo", "-id", self.target], capture_output=True, text=True, timeout=2
                )
                gone = info.returncode != 0 or "IsUnMapped" in info.stdout or "IsUnviewable" in info.stdout
            except (OSError, subprocess.SubprocessError):
                gone = False
            if gone:
                self.hide("plugin window closed")
        self.root.after(1000, self.watch_target)

    def poll(self):
        try:
            while True:
                event = self.events.get_nowait()
                if event[0] == "show":
                    self.show(event[1], event[2], event[3], event[5])
                    self.owner = event[4]
                elif event[0] == "tap":
                    if self.visible and event[1] != self.owner:
                        self.hide(f"tap in '{event[1]}'")
                else:
                    self.hide(event[1])
        except queue.Empty:
            pass
        self.root.after(50, self.poll)


def main():
    missing = [tool for tool in ("xinput", "xdotool", "xwininfo") if not shutil.which(tool)]
    if missing:
        log("missing " + ", ".join(missing) + ": sudo apt install xinput xdotool x11-utils")
        return 1
    if not os.environ.get("DISPLAY"):
        log("no DISPLAY")
        return 1
    try:
        import tkinter
    except ImportError:
        log("no tkinter: sudo apt install python3-tk")
        return 1

    keyboard = Keyboard(tkinter)
    threading.Thread(target=watch_taps, args=(keyboard.events,), daemon=True).start()
    log("watching taps on DISPLAY " + os.environ["DISPLAY"])
    keyboard.root.mainloop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
