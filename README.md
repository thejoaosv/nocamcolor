# NoCam Color

Hold anything against your MacBook's screen and get its color. It lives in the menu bar, and the camera stays off.

**[Download NoCam Color](https://github.com/thejoaosv/nocamcolor/releases/latest/download/NoCamColor.dmg)** for macOS 13
or later. Open the DMG and drag NoCam Color into Applications. It's signed and notarized by Apple.

Click the eyedropper in the menu bar. The screen turns into a lamp. Press something flat on the glass just under
the camera, and the color fills the screen and is copied to your clipboard.

- **Esc** closes it. Switching apps closes it too. (Clicks do nothing, since on the touchscreen MacBook Pro a hand
  pressing something to the glass is a click.)
- **Space** reads right away, without waiting for it to notice something.
- **⌘C** copies the color on screen (for when auto-copy is off).
- **Right-click** the icon for your last 8 colors (click one to copy it), Settings and Quit.

Settings: copy automatically (on by default), format (hex, `rgb()` or `oklch()`), open at login, and white-point
calibration with plain white paper.

## Build

```sh
./build.sh                       # builds "NoCam Color.app" (Apple silicon + Intel) and runs a color-math self-check
cp -R "NoCam Color.app" /Applications/
open "/Applications/NoCam Color.app"
```

Needs a MacBook with True Tone (MacBook Pro 2018+, MacBook Air 2019+, Apple silicon or Intel) and macOS 13+.

## Share it

**From Xcode:** open `Nocamcolor.xcodeproj`, then Product › Archive. In the Organizer, choose Distribute App ›
Direct Distribution. Xcode signs with Developer ID, notarizes with Apple and staples the app. Then put the exported app
in a DMG with its drag-to-Applications window (layout in `design/dmg.py`):

```sh
uvx dmgbuild -s design/dmg.py -D app="<exported>/NoCam Color.app" "NoCam Color" NoCamColor.dmg
```

The Xcode project is the one source of settings (name, version, bundle ID, team). `./build.sh` builds the same project.

**From the command line:**

```sh
./release.sh                     # NoCamColor.dmg: Developer ID signed, notarized, stapled
```

Needs a Developer ID Application certificate and saved notary credentials, both set up once (see the top of
`release.sh`). The DMG opens on any Mac with no Gatekeeper warning. Drag the app onto Applications to install.

## Every Mac, calibrated

Each scan runs the screen at full brightness and its full HDR headroom, then puts your brightness back, so the light is
the same whatever the brightness setting. The factory white reference comes from an M5 Max MacBook Pro with an
XDR display. XDR MacBook Pros (mini-LED and PROLED) use it as is.

Other MacBooks shine less light, so on first use they do a one-time setup. First comes a quick scan with nothing
held, which measures the screen's own light reaching the sensor (about 50 on a MacBook Air, enough to wash colors
toward gray). Then you hold up a sheet of white paper. Every reading after that has the screen's light taken out and is
measured against your white. Press Esc to skip it, or redo it any time in Settings › White point.

**Macs with a notch or Dynamic Island read best.** There the screen lights up right around the sensor. On older
MacBooks with a full bezel, the sensor sits a few millimetres above the lit pixels, so little light comes back to it.
NoCam Color spots these Macs and asks you to cover the camera and the top edge of the screen. Readings there are
approximate, and dark or small things may not read at all.

## How it works

The True Tone ambient light sensor next to the camera reports CIE X, Y, Z. The screen shines white (past SDR white,
using extended dynamic range) on what you hold, blinks black to measure the room's own light, then shines again.
White minus black is the light bounced off the object, which is converted to sRGB against a white reference.
The sensor is read through IOKit's private HID event system, needs no permission, and is only polled while the
reader is open. Since that API is private, a macOS update could break it.

Based on [nocamera](https://github.com/os6/nocamera) by Cody Collier (MIT). The sensor access, color math,
white reference and detection thresholds come from it. NoCam Color turns it into a menu bar app with one screen.
