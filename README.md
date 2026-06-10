# Pinnacle

Pin any window on top of everything else on macOS. DeskPins, but for your Mac.

> **Work in progress** — being rebuilt for polish. Core pinning works on macOS 26 Tahoe today.

## Why another one?

macOS has no public API for keeping another app's window on top, and macOS 26 quietly broke the trick most tools relied on (`kAXRaiseAction` now reports success without doing anything). Pinnacle deals with reality:

- **Raise engine** — on older macOS, the pinned window is re-raised through the Accessibility API only when something covers it. Keyboard focus never moves.
- **Mirror engine** — on macOS 26+, Pinnacle live-mirrors the pinned window into a floating overlay via ScreenCaptureKit the moment raising stops working. Focus never moves, the mirror appears only while the real window is covered, and clicking the mirror brings the real window forward.

## Quick start

1. Launch Pinnacle — it lives in your menu bar (pin icon).
2. Press `ctrl + option + Z` and pick a window (arrow keys + Return work).
3. That window now stays on top. Press the shortcut again to unpin.

Permissions: Accessibility (window control) — plus Screen Recording on macOS 26+ for the mirror engine.

## Build

```bash
git clone https://github.com/lkeld/pinnacle.git
cd pinnacle
open AlwaysOnTop.xcodeproj
```

## Credits

Pinnacle started as a fork of [AlwaysOnTop](https://github.com/itsabhishekolkha/AlwaysOnTop) by Abhishek Olkha (MIT). The mirror-overlay approach was first proven viable in [rafaelkapela's fork](https://github.com/rafaelkapela/AlwaysOnTop). Both deserve credit for the foundation.

## License

MIT — see [LICENSE](LICENSE). Original work © Abhishek Olkha; Pinnacle modifications © lkeld.
