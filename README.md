# SadeDisplay

A small macOS menu bar app for fixing a display quickly: change its resolution
(including HiDPI modes), refresh rate and brightness, and undo the change
automatically if the screen ends up unusable.

<p>
  <img src="docs/panel.png" width="340" alt="The SadeDisplay panel: a display, its HiDPI resolutions, refresh rates, brightness, HDR and rotation">
  <img src="docs/panel-all-modes.png" width="340" alt="The same panel with All modes on, which adds the native and non-HiDPI resolutions">
</p>

Left: the default list of sharp (HiDPI) sizes. Right: the same panel with "All modes" on.

## What it does

- Lists every connected display with its name, current resolution, refresh rate
  and whether it is the main display.
- Switches resolution from the display's own mode list. By default it shows the
  sharp (HiDPI) sizes that match the shape of the panel; "All modes" shows the rest.
- Switches refresh rate between the rates the current resolution supports.
- Asks "Keep this resolution?" after every resolution, refresh rate or rotation
  change. If you do not answer within 15 seconds, or press Escape, the previous
  setting comes back. A resolution or refresh rate on trial is also undone if
  the app quits or crashes; a rotation on trial is undone when the app quits
  normally, but not if it crashes.
- Brightness slider for external displays over DDC, and for Apple displays
  through the system. After a change it asks the monitor what it did and tells
  you if the monitor ignored it.
- HDR switch for displays that macOS offers an HDR mode for.
- Rotation, and "Make Main Display" when more than one display is connected.

<img src="docs/keep-or-revert.png" width="360" alt="The keep-or-revert window counting down">

SadeDisplay lists the modes macOS already has for a display. It does not create
new ones, and it installs no driver, kernel extension or virtual display.

## Install

Download `SadeDisplay-<version>-arm64.dmg` from the
[latest release](https://github.com/ekremcet/SadeDisplay/releases/latest), open
it and drag SadeDisplay to Applications. The same file is on
[ekrcet.com/projects/sadedisplay](https://ekrcet.com/projects/sadedisplay).

The released app is built for Apple silicon only and asks for macOS 14 or
later (see "What was tested" for what has actually been tried). External
display brightness uses a channel that exists only on Apple silicon Macs.

The released app is signed with a Developer ID certificate (WITE BILISIM
TEKNOLOJILERI ANONIM SIRKETI, team 7SZG9WY248) and notarized by Apple, so it
opens like any other downloaded app.

Start at login is off until you tick the checkbox in the panel.

## Build

Needs only Apple's Command Line Tools (`xcode-select --install`). Xcode is not required.

```bash
./build.sh
```

```bash
open build/SadeDisplay.app
```

`build.sh` compiles `Sources/*.swift` with `swiftc`, assembles the `.app` bundle
by hand and signs it ad hoc. In the macOS 27 SDK, SwiftUI's `@State` is a macro
whose compiler plugin ships only with Xcode; when the default SDK fails for that
reason, the script falls back to the newest macOS 26 SDK that the Command Line
Tools install.

`./package.sh` builds the release instead: it signs with the Developer ID
certificate in your keychain (or `SIGN_IDENTITY`), packs
`dist/SadeDisplay-<version>-<arch>.dmg`, and notarizes it when `NOTARY_PROFILE`
names a `notarytool` keychain profile.

## Private and undocumented APIs

Only listing and switching the modes macOS publishes, and choosing the main
display, are public CoreGraphics. Everything else is private, looked up by name
at run time, and may stop working with any macOS update. A missing symbol turns
the feature off instead of stopping the app from launching.

| Feature | API | Where |
| --- | --- | --- |
| Full mode list, including HiDPI modes of most external displays | `CGSGetNumberOfDisplayModes`, `CGSGetDisplayModeDescriptionOfLength`, `CGSGetCurrentDisplayMode` | SkyLight / CoreGraphics |
| Switching to a mode that is not in the public list | `CGSConfigureDisplayMode` | SkyLight / CoreGraphics |
| HDR on and off | `MPDisplay` `hasHDRModes`, `preferHDRModes`, `setPreferHDRModes:` | MonitorPanel.framework |
| Rotation | `MPDisplay` `canChangeOrientation`, `setOrientation:` | MonitorPanel.framework |
| Brightness of external displays (DDC/CI) | `IOAVServiceCreateWithService`, `IOAVServiceReadI2C`, `IOAVServiceWriteI2C` | IOKit |
| Brightness of Apple displays | `DisplayServicesCanChangeBrightness`, `DisplayServicesGetBrightness`, `DisplayServicesSetBrightness` | DisplayServices.framework |

Because of this the app cannot go on the Mac App Store.

## What was tested

Tested only on macOS 27.2, on one Apple M5 Max MacBook with its lid closed and
one external display (a Dell U2724DE over DisplayPort). Nothing else has been
tried: no other Mac, no Intel Mac, no earlier macOS, no built-in display, no
second display.

Verified there, each change read back through both the private mode table and
public CoreGraphics, also from a separate process:

- Switching between HiDPI modes and to a non-HiDPI mode and back.
- An unconfirmed change being undone by the countdown, and being undone when
  the process exits.
- A kept change surviving the process exiting.
- DDC brightness and contrast: one step up, read back, restored. On one day the
  monitor acknowledged brightness changes without acting on them (the cause was
  not established); on another it followed them.
- The panel opening from its menu bar item and the keep-or-revert window
  counting down and reverting.

Never exercised:

- The HDR switch. The test display offers no HDR mode, so that code has never run.
- Rotation and "Make Main Display".
- Brightness of a built-in or Apple display.
- Matching DDC to the right monitor when several are connected.
- A refresh rate change (it uses the same path as a resolution change).
- Whether the HiDPI modes are still listed after a restart on a Mac where no
  other display tool has ever run.
- Opening a copy downloaded from the release page.
- Changing anything with the signed 1.0.1 build. It runs under the hardened
  runtime, and only its read-only checks (`--dump`, `--modes`, `--current`) were
  rerun; mode switching and DDC were verified on the ad-hoc build of the same source.

**Real clicks:** the only control pressed with a real pointer was the Keep
button. Everything else was driven by the app's own command-line self-tests,
which call the same actions the controls call. Clicking a resolution row, a
refresh rate chip, the sliders and the switches by hand has not been checked.

## Self-tests

The binary doubles as its own test tool. All take `--display ID` (default: the main display).

| Command | What it does |
| --- | --- |
| `--dump` | Prints every display as JSON |
| `--modes` | Lists one display's modes |
| `--current` | Prints the current mode, read two ways |
| `--try-mode N --then keep\|revert\|timeout\|exit [--hold S]` | Switches to mode N on trial the way the panel does, then keeps it, reverts it, lets the countdown undo it, or exits |
| `--selftest-ddc` | Moves brightness and contrast one step and puts them back |
| `--selftest-panel PNG [--all-modes]` | Opens the panel through its menu bar item and saves a picture |
| `--selftest-confirm PNG` | Shows the keep-or-revert window for a pretend change and lets it time out |
| `--login-item on\|off\|status` | Controls start at login |

```bash
build/SadeDisplay.app/Contents/MacOS/SadeDisplay --dump
```

## Notes

SadeDisplay is an independent project. It is not affiliated with BetterDisplay
or any other display utility and shares no code with them.

## License

MIT. See [LICENSE](LICENSE).
