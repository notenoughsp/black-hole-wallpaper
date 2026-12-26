# Black Hole wallpaper

A simulated black hole as an animated desktop background for Windows, behind the icons.

![Black hole with a glowing disk](docs/preview-right.jpg)

With more than one screen, each of them can show the black hole, only the night sky, or the normal
wallpaper. Sky and hole belong together: clouds wander from one screen to the next.

![Night sky with nebulae](docs/preview-left.jpg)

## Use

- Get the zip from the releases page, unpack it and start `BlackHole.exe`. A second start does nothing.
  The program is not signed, so Windows may show a warning at the first start.
- Needs 64-bit Windows and a graphics card with Direct3D 11. Tested on Windows 11 25H2.
- Tray icon (left or right click): Pause, Quality, Frame rate, Screens, Dim, Start with Windows (off by default), Quit.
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
  - Light paths around a non-rotating black hole (Schwarzschild). They are solved once per pixel at the
    start, because the camera circles around the axis of the disk. Each frame only looks up the result.
  - The gas is a tileable pattern that is carried along by the orbits, with haze above it, hot clouds
    that flare up, and the exact Doppler and gravity shift: blue-white where it comes towards us,
    ember red where it moves away.
  - The sky (milky way, six gas clouds, dust) is painted once into a map at the start. The stars are
    drawn on top each frame, so they stay sharp. One trip around the sky takes an hour.
  - A screen with only stars shows the sky next to the screen with the hole, so clouds wander from one
    to the other. Every 19 seconds a shooting star crosses it.
- `src/render.rs`: Direct3D 11, own thread. After a lost graphics device it starts over (not tested yet).
- `src/desktop.rs`: window between icons and wallpaper. Windows 11 24H2 and later use
  `Progman > [SHELLDLL_DefView, our window, WorkerW]`, older versions a separate `WorkerW`.
- `src/main.rs`: tray icon, settings, pause rules.

`make_icon.py` draws the icon (needs Python with Pillow).

## Build

Needs Rust with the MSVC toolchain. Run `cargo build --release`, then copy `target\release\black-hole.exe`
to `BlackHole.exe`. The first start after a build takes a moment longer, because the graphics driver
compiles the shaders.

## License

MIT, see [LICENSE](LICENSE). Uses the `windows` crates by Microsoft (MIT or Apache 2.0).
