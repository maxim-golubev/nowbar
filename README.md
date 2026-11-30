<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon-dark.png">
    <img alt="The NowBar icon: a white play symbol over a progress bar on a graphite tile" src="docs/images/icon-light.png" width="112">
  </picture>
  <br>
  NowBar
</h1>

<p align="center">A Now Playing controller for Macs that keeps working inside Mission Control.</p>

<p align="center">
  <a href="https://github.com/maxim-golubev/nowbar/releases/latest"><b>Download for Apple Silicon</b></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.gif">
    <img alt="The top-right corner of a Mac screen. Mission Control opens and NowBar's Liquid Glass controller fades in with it, refracting the window behind it; the pointer pauses the track, skips to the next one, and seeks along the bar while Mission Control stays open, then Mission Control closes and NowBar fades out" src="docs/images/hero-light.gif" width="668">
  </picture>
</p>

Click the icon in the menu bar to toggle a small controller in the top-right corner of the
screen you're on: cover art, title and artist, previous, play/pause, next, and a seek bar
for whatever the Mac is playing: Music, Spotify, a browser tab, a podcast app. Open
Mission Control and it comes along, fading in with your swipe, handling clicks and scrubs
while window thumbnails are on screen, and fading out as Mission Control closes.

- **Any player:** reads macOS's system Now Playing feed, so pauses and skips from AirPods,
  media keys, or the player itself show up in ~138 ms (median on an M3 Pro). When Spotify
  is active, NowBar also speaks to it directly in-process over Apple Events (~0.5 ms) for
  instant seeks and live audio-clock sync.
- **Optical Liquid Glass:** uses native SwiftUI Liquid Glass on macOS 26+, refracting the
  wallpaper and thumbnails behind the card, with interactive glass transport droplets and
  a capsule lens on the seek bar (`NSVisualEffectView` fallback on macOS 13–15).
- **Inside Mission Control:** clicks and scrubs on the controller are handled and
  swallowed so Mission Control never selects the window behind it, and hovering over it
  never highlights the thumbnail underneath.
- **Moves with your swipe:** trackpad gesture progress drives opacity live, so the
  controller tracks your fingers and never lingers on the desktop after Mission Control
  closes.
- **Light:** under 0.5% of one core while idle and ~30 MB of memory, with event taps
  active only while Mission Control is open. About 2,100 lines of Swift, AppKit, and
  SwiftUI, no Xcode project.

## Engineering

Mission Control isn't meant to host interactive UI on top of it. Most of the work went
into five areas:

- **Intercepting input without waking thumbnails.** A panel at window level 25 draws above
  Mission Control's overlays, but the Dock still steals clicks. NowBar enables a HID-level
  event tap only while Mission Control is open, hit-tests clicks and drags against its own
  layout, acts on them, and swallows them. A session-level tap relocates pointer-move
  events over the controller to the edge of `visibleFrame` *after* the cursor has been
  drawn, so the pointer moves normally while the Dock never highlights the thumbnail
  behind it.
- **Tracking Mission Control and swipes.** macOS offers no public Mission Control state
  API, and Dock Accessibility notifications lag window changes by ~270 ms. NowBar polls
  `CGWindowList` every 0.1 s for two full-screen overlay windows across `Dock` and
  `WindowManager` (macOS 26+ splits them across levels 20 and 19). Trackpad swipes arrive
  at a listen-only tap as Dock control events carrying phase and progress, driving opacity
  live and finishing the fade in 0.22 s along release velocity, backed by `AXExposeExit`
  and `AXExposeShowAllWindows`.
- **Surviving macOS 26+ window management.** Leaving Mission Control on macOS 26+ can
  sweep sticky windows onto a single Space; NowBar checks and repairs its SkyLight Space
  membership (`Spaces.swift`) so the panel stays available everywhere. And because macOS
  27 hosts menu-bar items out-of-process inside `ControlCenter`, global outside-click
  dismissal arrives over FrontBoard a few milliseconds before `statusClicked`; NowBar
  reconciles the two so clicking the menu-bar icon cleanly closes an open panel instead of
  re-opening it.
- **Now Playing lockdown and clock drift.** Since macOS 15.4 blocked unentitled apps from
  `MediaRemote.framework`, [media-control](https://github.com/ungive/media-control) loads
  its adapter through `/usr/bin/perl` and streams JSON diffs. NowBar smooths over the
  quirks of that stream: keeping previous art up for 1 s (and retaining covers across
  same-album track transitions) while new art arrives ~30 ms later, re-anchoring elapsed
  time on resume, keying tracks by `(app, title, artist, album)` because Spotify rotates
  IDs on every play/pause/seek, debouncing empty states for 250 ms, and ignoring spurious
  mid-song backward position jumps from occluded Chromium frames while syncing against
  Spotify's real audio clock.
- **Keeping disabled taps off.** Disabling a `CGEventTap` sends a "tap disabled" event to
  its own callback; unconditionally re-enabling there immediately re-arms the tap (leaking
  68 mouse events in a probe). NowBar re-enables taps only while Mission Control is open,
  and `--verbose` audits tap state against Mission Control.

120 headless tests exercise chunked UTF-8 stream parsing, elapsed-time and seek guards,
same-album art retention, Space membership repair, layout hit-testing, swipe prediction,
and close triggers without a screen or `media-control`. `--selftest` verifies the live
loop end-to-end by opening Mission Control, clicking play/pause through the HID tap,
confirming playback toggled, and restoring it.

## Limits

- Requires `media-control` from Homebrew and **Accessibility** permission for event taps
  and Dock notifications.
- Live swipe tracking relies on undocumented gesture fields and private Dock notifications
  (verified on macOS 15.8 through 27.2); if a future release changes them, the controller
  still opens and closes with Mission Control at animation boundaries, and mispredicted
  swipe releases self-correct within ~0.3 s.
- Pre-fades on Escape, Return, Mission Control key, Ctrl-↑/↓, and non-drag clicks outside
  the controller (recovering after 0.6 s on the Spaces bar or 1.5 s elsewhere if Mission
  Control stayed open). Unobserved closes such as hot corners dismiss at the end of the
  animation.
- Shows one controller, on whichever display holds the pointer when it opens.

## Install

Requires an Apple Silicon Mac on macOS 13+ and [Homebrew](https://brew.sh).

1. Install `media-control`: `brew install media-control`
2. Download `NowBar-<version>.zip` from
   [Releases](https://github.com/maxim-golubev/nowbar/releases/latest), unzip, and move
   `NowBar.app` to `/Applications`.
3. Open it. Because the app is developer-signed without Apple notarization, approve the
   first launch in **System Settings → Privacy & Security → Open Anyway**.
4. Grant **Accessibility** when prompted, then relaunch NowBar. Left-click the menu-bar
   icon to toggle the controller; right-click for **Show in Mission Control**,
   **Launch at Login**, and **Quit**.
   (When Spotify is active, macOS will ask once for permission to control Spotify.)

## Build from source

Requires Xcode Command Line Tools (`swiftc`, no `.xcodeproj`):

```sh
./test.sh                  # run the 120 unit tests
./build.sh                 # build, install to /Applications/NowBar.app, relaunch
./build.sh --no-install    # build into build/NowBar.app only
./build.sh --release       # package build/release/NowBar-<version>.zip + SHA-256
```

`build.sh` signs with a `NowBar Dev` certificate from Keychain if present so Accessibility
permission persists across rebuilds (create one via **Keychain Access → Certificate
Assistant → Create a Certificate → Code Signing**); otherwise it falls back to ad-hoc
signing. Run the binary directly with `--verbose` or `--selftest`. `Tools/make_icon.swift`
and `docs/images/main.swift` generate the app icon and hero GIFs; `probes/` contains the
experiments behind the engineering notes.

## Credits

Now Playing integration uses [media-control](https://github.com/ungive/media-control) by
Jonas van den Berg (BSD 3-Clause), invoked as an external binary and not bundled.

MIT licensed.
