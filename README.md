# ElectroPortis for macOS

A native macOS screen saver: ElectroPaint's animation in Swift, drawn with
Metal. Needs macOS 14 or later.

![Luminous style: glowing coloured tiles trailing light](docs/luminous.png)

**[Download the latest version](https://github.com/douglas-carmichael/electroportis-macos/releases/latest)**,
unzip it and double-click `ElectroPortis.saver` to install it.

To build it yourself you need Xcode:

    make install    # build, and install for the current user
    make run        # or try it in a window first (f: full screen, o: options, q: quit)

Then choose ElectroPortis in System Settings > Screen Saver. `make uninstall`
removes it.

A build is signed for your own Mac only. `make release` makes a zip that opens on
any Mac, for which you need a paid Apple Developer account. Set up once:

1. In Xcode > Settings > Accounts, select your team, then Manage Certificates,
   and add a Developer ID Application certificate.
2. Run `xcrun notarytool store-credentials electroportis` and answer its
   questions. It needs an app-specific password from account.apple.com or an App
   Store Connect API key, and keeps it in your keychain.

## Styles

- **Classic**: flat colour and thin outlines, as the original drew it.
- **Luminous** (default): tinted glass with glowing outlines.
- **Mirror**: polished metal, ray traced so that the tiles reflect one another.
  Needs a GPU that can trace rays from a fragment shader, such as Apple silicon.

| Classic | Mirror |
|---|---|
| ![Classic style: flat tiles on black](docs/classic.png) | ![Mirror style: coral and red metal tiles with pale blue outlines](docs/mirror.png) |

All three show the same animation. Options also sets the speed, glow, light
trails, HDR, and whether several displays share one picture (the default), show
the same picture, or have a different show each.

The original's strand keeps to the middle of a wide screen. With "Fill the
screen" on, as it is to begin with, the tiles spread out to the shape of the
display, or of all of them together. Turn it off for the original's framing.

## How it works

**Engine** (`Sources/Engine`) is a rewrite of the decompiled `ep.c`
from [ElectroPortis for Windows][original], which can't run in a 64-bit process.
`make -j test` compares every OpenGL call the original would make with
fingerprints recorded from `ep.c`, for 20,000 frames from each of five seeds.

[original]: https://github.com/drvink/electroportis

The original has code to interpolate between frames but never used it. Here it
makes the show smooth above 60 Hz and in slow motion. The only other difference
is that the frame counter is wound back now and then: the original's sequences
would stall after 2^24 frames, about three days.

**Renderer** (`Sources/Renderer`) uses:

- one instanced draw for the whole strand, in the original's back-to-front order
- 4x antialiasing in tile memory, which takes no RAM on Apple silicon
- Display P3 colour and extended dynamic range, following the display's headroom
- compute shaders for the bloom and the light trails
- a ray tracing structure rebuilt each frame, with up to two reflections
- MetalFX upscaling, if Mirror is ever too much for the GPU

`make bench` times each style. On an M2 Pro at 3840x2160 they take about 0.3,
1.4 and 2.1 ms of GPU time a frame.

**Saver** (`Sources/Saver`) is the `ScreenSaverView` and its Options sheet. Each
display runs its own engine from a shared seed and clock, which keeps them in
step.

## Credits

- David Tristram wrote ElectroPaint.
- Mark Laws recovered its source for [ElectroPortis][original], which made this
  port possible.

## Licence

`Sources/Engine` derives from ElectroPaint, a work by David Tristram, and is
covered by his terms: you may not sell it, and changes should be shared with him.
The rest is under the MIT licence. See [LICENSE.md](LICENSE.md), which is also
included in the built saver.
