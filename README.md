<div align="center">

<img src=".github/assets/hero.png" width="100%" alt="Pinnacle — keep any window on top of everything else">

<br>

**Keep any window pinned on top of everything else.**
A native macOS window pinner — clean, fast, and out of your way.

`macOS 13+`  ·  `Universal`  ·  `MIT`

</div>

<img src=".github/assets/divider.png" width="100%" alt="">

## Overview

macOS has never shipped a real "always on top." Pinnacle fills that gap: pin a reference doc above your editor, keep a video in the corner while you work, park a chat window where you can see it — and Pinnacle stays invisible until you need it.

It does this **without stealing focus** (the bug that breaks most tools like it), with a fast keyboard-driven picker, support for pinning **many windows at once**, and three pin styles that let *you* decide the tradeoff between live content and privacy.

<div align="center">
<img src=".github/assets/demo-pin.gif" width="420" alt="Pinning a window with Pinnacle">
</div>

<img src=".github/assets/divider.png" width="100%" alt="">

## Features

<img src=".github/assets/feat-pin.png" height="19" alt=""> &nbsp;**Pin any window** — a fast, keyboard-driven launcher. Search, arrow keys, Return. Or click the menu-bar icon.

<img src=".github/assets/feat-stack.png" height="19" alt=""> &nbsp;**Pin several at once** — pin windows across multiple apps and manage them all from one place.

<img src=".github/assets/feat-window.png" height="19" alt=""> &nbsp;**Per-window picking** — for multi-window apps like a browser, choose the *exact* window with live previews.

<img src=".github/assets/feat-focus.png" height="19" alt=""> &nbsp;**Focus stays yours** — clicking into another app never yanks you back. Pin a reference, keep typing.

<img src=".github/assets/feat-menubar.png" height="19" alt=""> &nbsp;**Menu-bar native** — no Dock clutter, no extra window. Just a pin icon when you want it.

<img src=".github/assets/feat-styles.png" height="19" alt=""> &nbsp;**Three pin styles** — pick how covered windows are shown, and what (if anything) macOS reports.

<img src=".github/assets/divider.png" width="100%" alt="">

## Pin styles

macOS shows a recording indicator whenever an app reads another window's pixels — there's no way around it, by design. So Pinnacle gives you the choice:

<div align="center">
<img src=".github/assets/pin-styles.png" width="94%" alt="Live Snapshot, Smooth Mirror, and Ghost Chip pin styles">
</div>

<img src=".github/assets/divider.png" width="100%" alt="">

## Getting started

<div align="center">

<img src=".github/assets/getting-started.png" width="100%" alt="Download, grant access, pin anything">

<br>

### [Download Pinnacle&nbsp;&nbsp;→](https://github.com/lkeld/pinnacle/releases/latest)

Signed and notarized.

<br>

<img src=".github/assets/shot-onboarding.png" height="300" alt="Pinnacle onboarding">
&nbsp;&nbsp;
<img src=".github/assets/shot-settings.png" height="300" alt="Pinnacle settings">

</div>

<img src=".github/assets/divider.png" width="100%" alt="">

## Build from source

```bash
git clone https://github.com/lkeld/pinnacle.git
cd pinnacle
open Pinnacle.xcodeproj
```

Requires Xcode 16+ and macOS 13+. Dependencies ([KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts), [LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin-Modern)) resolve automatically via Swift Package Manager.

<img src=".github/assets/divider.png" width="100%" alt="">

## Credits

Pinnacle began as a rethink of [AlwaysOnTop](https://github.com/itsabhishekolkha/AlwaysOnTop) by Abhishek Olkha, and the mirror-overlay approach was first proven viable in [rafaelkapela's fork](https://github.com/rafaelkapela/AlwaysOnTop). Both deserve credit for the groundwork.

## License

[MIT](LICENSE) — original work © Abhishek Olkha; Pinnacle modifications © lkeld.
