# UI Diff Capture (macOS app)

A tiny **menu bar app** for grabbing **before/after** UI screenshots to paste into
a PR. Unlike a VS Code extension, a native app can draw its own selection overlay,
so it knows the **exact rectangle** you drag — and can re-capture that identical
region for the "before" and the "after", then compose them side-by-side onto your
clipboard.

## Build

```bash
./build.sh
open UIDiffCapture.app
```

No Xcode project — `build.sh` compiles `main.swift` with `swiftc` into a signed
`.app` bundle. Requires the Xcode Command Line Tools (`xcode-select --install`).

It runs as a menu bar item (no Dock icon). The first capture will ask for
**Screen Recording** permission — grant it in System Settings → Privacy &
Security → Screen Recording (there's a menu item to open that pane directly).

## Install a prebuilt copy

If someone sends you a zipped `UIDiffCapture.app` instead of the source, macOS
Gatekeeper will block it because the app is only **ad-hoc signed** (not notarized).
Clear the quarantine flag once, then open it:

```bash
xattr -dr com.apple.quarantine /path/to/UIDiffCapture.app
open /path/to/UIDiffCapture.app
```

Or right-click the app → **Open** → **Open** in the dialog. Building from source
(above) avoids this entirely.

## Use

1. **Select Region + Capture BEFORE** (⌘⌥⇧1) — drag a rectangle anywhere on
   screen (like DevTools). The overlay shows the live pixel size, the rectangle
   is remembered, and the "before" is captured immediately.
2. Switch branch / reload your dev window so it rebuilds.
3. **Capture AFTER + Diff** (⌘⌥⇧2) — grabs the same region, composes a
   side-by-side (or stacked) image with **Before** / **After** labels, copies it
   to the clipboard, and opens it. Paste straight into your PR.

Use **Re-capture BEFORE (same region)** (⌘⌥⇧3) to redo the "before"
without reselecting the rectangle.

Because both shots use the same stored rectangle, they're pixel-identical in
position and size regardless of reloads.

The composed diff auto-arranges its layout based on the captured content: wide,
landscape-shaped regions are **stacked vertically**, while tall, portrait-shaped
regions are placed **side-by-side** — keeping the result balanced and easy to read.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘⌥⇧1 | Select Region + Capture BEFORE |
| ⌘⌥⇧2 | Capture AFTER + Diff |
| ⌘⌥⇧3 | Re-capture BEFORE (same region) |
| ⌘Q | Quit (menu only) |

The three capture shortcuts are **global** (they work while VS Code is focused),
registered via the Carbon HotKey API — no Accessibility permission required. If
another app already owns one of these combos, tell me and I'll rebind them.

## Where files go

`~/Library/Application Support/UIDiffCapture/` → `before.png`, `after.png`,
`diff.png`. **Reveal Last Diff in Finder** opens the folder with `diff.png`
selected.

## Notes

- Coordinates are stored in screen points; Retina scaling is handled by
  `screencapture`, so the two captures always match.
- Multi-monitor: the overlay spans all displays. Coordinate conversion is
  anchored to the primary display (the one with the menu bar).
- Rebuilding re-signs ad-hoc with a stable identity so you don't have to
  re-grant Screen Recording every time.
