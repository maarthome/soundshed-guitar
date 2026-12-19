# My Soundshed Guitar (branch `my_gui`)

This is my fork of [webprofusion/soundshed-guitar](https://github.com/webprofusion/soundshed-guitar).
The `my_gui` branch adds touch-screen and Raspberry Pi changes on top of upstream. It runs on a
Raspberry Pi 5 (Raspberry Pi OS trixie) with the 800×480 DSI touch display, full screen in a
labwc kiosk.

The full list of my changes is in `CHANGELOG.md` under **Unreleased**: every entry marked
**(my_gui)**.

## What `my_gui` changes

### Interface (the WebView UI)

- **Effect boxes coloured by effect group.** Settings > Appearance > Effect box colours: **User**.
  This includes hosted LV2/VST3 plugins, their entries in the plugin host's list and their editor
  panel, and they keep their colour after a restart. Text on the coloured boxes is white with a
  soft shadow.
- **On-screen keyboard** for typing names and values. Settings > On-screen keyboard: **Auto**
  (small and touch screens), **Always** or **Off**. A number pad appears for values, and letters
  and symbols for names. A single tap on a knob's value opens it for typing. The keyboard closes
  on Done, on a tap outside a field, or when a plugin window takes focus.
- **Tapping a hosted plugin in the chain opens its own window** right away (as if you pressed
  Open Plugin).
- **Choosing a preset goes straight to the chain**, from the header's preset list and from
  Tones > Your Presets.
- **The plugin picker remembers its last folder**, also after a restart.
- **EXIT button** under the gear: Cancel, POWER OFF (saves and shuts down) or EXIT APP.
- **Remote access in a browser** (noVNC):
  `https://<pi>:6080/?password=<password>` connects straight away.

### Linux and Pi builds

- **The Pi keeps the WebView UI.** Upstream made Linux use only the native (Nano) UI. `my_gui`
  keeps the WebView UI for builds without the native UI, which is how `build-soundshed-guitar.sh` builds,
  because all of the interface changes above live there.
- `build-soundshed-guitar.sh` leaves the native UI out (`--native-ui` builds it after all).
- **Tuned for the Pi 5** (`-mcpu=cortex-a76`). Such a build does not run on a Pi 4. Use
  `./build-soundshed-guitar.sh --generic` for a generic build.
- **ccache** is used when installed, so rebuilds after a merge are much faster.
  `GUITARFX_NO_CCACHE=1` turns it off.
- **Kiosk screen keyboard for plugin windows.** Every hosted plugin (LV2, VST3, CLAP) draws its
  own window, which the app's keyboard cannot reach. Tap the value field in a plugin window, then the
  ⌨ button in the bottom-right corner, and a simple keyboard appears: numbers, letters, Backspace, Clear, Tab, Esc and
  Enter. Enter, Esc or a tap back in Soundshed hides it. This is `tools/pi-kiosk/plugin-keyboard.py`, started by the kiosk; its log is
  `~/.cache/soundshed-plugin-keyboard.log`.

## Updating and building on the Pi

Update and rebuild (in tmux, so the build survives a dropped SSH connection):

```
tmux new -A -s build
cd ~/git/soundshed-guitar
git pull
git submodule update --init --recursive --force
JOBS=4 ./build-soundshed-guitar.sh
./run_pi_kiosk.sh restart
```

The `git submodule` line keeps JUCE at the version upstream needs. The build complains with
"JUCE version mismatch" when it is skipped after an upstream JUCE update. The local change in
`juce/JUCE` is a patch the build applies by itself, so `--force` is safe.

A change to only the kiosk files (`run_pi_kiosk.sh`, `tools/pi-kiosk/`) needs no rebuild:

```
cd ~/git/soundshed-guitar
git pull
./run_pi_kiosk.sh restart
```

One-time packages:

```
sudo apt install ccache python3-tk xinput xdotool x11-utils wmctrl
```

## Tone3000 sign-in

Settings > Tone3000 sign-in needs a Tone3000 publishable key built into the app (official builds
carry Soundshed's own). Searching and downloading Tone3000 models works without it; only your
Tone3000 Favourites need the sign-in.

Make your own key at https://www.tone3000.com/settings (API keys, the *publishable* one; leave its
redirect URIs empty). Put it in a file outside the repository, which `build-soundshed-guitar.sh` reads:

```
mkdir -p ~/.config/soundshed-guitar
nano ~/.config/soundshed-guitar/build.env
```

with this line in it:

```
export GUITARFX_TONE3000_PUBLISHABLE_KEY="your-publishable-key"
```

Then rebuild. During configure it says `Tone3000 publishable key: bundled`.

## Kiosk

```
./run_pi_kiosk.sh start
./run_pi_kiosk.sh stop
./run_pi_kiosk.sh restart
./run_pi_kiosk.sh status
./run_pi_kiosk.sh log
```

## Logs

Which UI folder the app loads at start:

```
grep -E "resolved|index.html exists" ~/.config/*/logs/soundshed-startup.log | tail -4
```

Session log, including the `[UI]` lines about the keyboard and taps (the first raw touch and
mouse events after each start are logged too):

```
grep "\[UI\]" "$HOME/.config/Soundshed Guitar/data/v1/logs/session-log.txt" | tail -40
```

Kiosk and display session:

```
journalctl -u soundshed-kiosk-test -n 60 --no-pager
```

## ccache

```
ccache -s
ccache -M 4G
ccache -C
```

These show the cache size and hits, set the maximum to 4 GB, and empty the cache.

## Keeping up with upstream

`my_gui` is merged with upstream `main` regularly. Before changing anything, the fork is synced
with upstream first.
