# Black Hole wallpaper

A simulated black hole as an animated desktop background for Windows, behind the icons.

![Black hole with a glowing disk](docs/black-hole.jpg)

With more than one screen, each of them can show the black hole, only the night sky, or the normal
wallpaper. Sky and hole belong together: the milky way wanders from one screen to the next.

![Milky way with dust clouds and many stars](docs/milky-way.jpg)

## Use

- Get the zip from the releases page, unpack it and start `BlackHole.exe`. A second start does nothing.
  The program is not signed, so Windows may show a warning at the first start.
- Needs 64-bit Windows and a graphics card with Direct3D 11. Tested on Windows 11 25H2. A hole on a
  2560 x 1440 screen and the sky on a 4K one need about 600 MB of graphics memory; less quality needs less.
- Tray icon (left or right click): Pause, Quality, Frame rate, Screens, Dim, Shooting stars and
  Start with Windows (both off by default), Quit.
- After Quit the normal wallpaper is back. The program never changes the wallpaper setting.
- It stops drawing while a full-screen app runs, while the PC is locked or the screens are off,
  and on every screen that is completely covered by a window.
- Settings are in `settings.ini`, errors in `black-hole.log`, both next to the exe.

Command line:

- `--quit`, `--pause`, `--resume` control the running wallpaper.
- `--log` starts it and writes frame rate and graphics time to the log every 4 seconds, `--test` does
  the same and also draws while nobody can see it.
- `--shot FILE.bmp WIDTH HEIGHT [SCREEN] [QUALITY] [SECONDS,...] [stars]` draws pictures into files.
- `--bench WIDTH HEIGHT [SCREEN] [QUALITY] [stars]` logs the graphics time of one screen.

## How it works

- `src/shader.hlsl`
  - Light paths around a black hole that spins with 90 % of the possible speed (Kerr metric). The spin
    pushes the shadow to one side, flattens it, and lets the disk reach much closer to the hole. The
    camera circles around the hole once per hour and floats slowly up and down. The paths are solved
    for every pixel and a camera position every 12 seconds, a few rows per frame, and mixed in between.
    Tests compare them with an independent solution and with really solving the moments in between.
  - The gas has real depth. Once at the start, lumps of it get stirred by whirls of many sizes at four
    heights, until they are drawn out into threads and folds. The orbits then carry this pattern along
    and wind it up. Every light path is followed step by step through the gas: thin parts let through
    what is behind them, deeper gas is hotter, and dense clouds throw shadows in the light from the
    center.
  - The temperature of the gas follows the standard model of thin disks (Page and Thorne 1974) and its
    color is the one of a glowing body at that temperature. Doppler and gravity shift are exact: bright
    where the gas comes towards us, dim and red where it moves away. The light also needs its time, so
    distant parts of the disk are seen at an earlier moment. Inside the last stable orbit the gas falls
    into the hole (Mummery and Balbus 2022) and gets thin.
  - The sky is seen from inside a galaxy like ours: a flat disk of stars with a bar in the middle, four
    spiral arms, clouds of dust and glowing hydrogen. Once at the start its light is added up along
    every line of sight and stored in a map of 8192 x 8192 texels. The brighter stars are drawn on top
    each frame, so they stay sharp, and next to the hole they stay points that get brighter or fainter.
  - Not like in nature, so that there is something to see: real disks are millions of degrees hot and
    almost only blue-white, and the range from bright to dark is squeezed like in a photo with several
    exposures. The gas pattern is not a full simulation: it fades over into a new one all the time.
  - If switched on, a shooting star crosses the screens with only stars every 19 seconds. There is no
    air in space, so real ones cannot exist there, and stars do not twinkle.
- `src/render.rs`: Direct3D 11, own thread. After a lost graphics device it starts over (not tested yet).
- `src/desktop.rs`: window between icons and wallpaper. Windows 11 24H2 and later use
  `Progman > [SHELLDLL_DefView, our window, WorkerW]`, older versions a separate `WorkerW`.
- `src/main.rs`: tray icon, settings, pause rules.

`make_icon.py` draws the icon (needs Python with Pillow).

## Build

Needs Rust with the MSVC toolchain. `cargo test` needs a graphics card. Run `cargo build --release`, then copy `target\release\black-hole.exe`
to `BlackHole.exe`. The first start after a build takes a moment longer, because the graphics driver
compiles the shaders.

## License

MIT, see [LICENSE](LICENSE). Uses the `windows` crates by Microsoft (MIT or Apache 2.0).
