# Duo Walls

Two animated wallpapers for the **iPhone Duo**, inspired by the macOS screensavers **Drift** and **Arabesque**. They're rendered live in Metal, respond to touch and tilt, and can be saved as Live Photos sized for either of the Duo's displays.

| Drift (Space Gray) | Arabesque |
|---|---|
| ![Drift](docs/drift.jpg) | ![Arabesque](docs/arabesque.jpg) |

## The wallpapers

**Drift** is a GPU stable-fluids simulation (advection, vorticity confinement, Jacobi pressure projection) with smoke lit like brushed metal. It has nine color schemes based on the screensaver's options: Space Gray (the default), Silver, Gold, Rose Gold, Classic Gold, Blue Hues, Green Hues, Red Hues and Spectrum.

**Arabesque** is a kaleidoscopic ornament made of shaded discs, drawn into a feedback buffer that zooms, rotates, blurs and fades. Its presets use the screensaver's own parameter set (`speed, size, sizeVariation, sizeFrequency, sizeNoise, saturation, luminosity, feedbackScale, feedbackBlur, feedbackMix, feedbackLum`) plus a symmetry order. **Auto-cycle** blends to a new preset every 40 s.

## Motion effects

- **Continuous animation**: both simulations run at 60 fps.
- **Touch**: drag to stir Drift's fluid, or paint symmetric beads into Arabesque.
- **Tilt parallax**: CoreMotion gravity shifts the image, moves Drift's highlight and makes its smoke flow downhill. In Arabesque, tilt swings the feedback center. A deeper echo layer adds depth. The Simulator has no gyro, so it uses a gentle synthetic sway instead.

## iPhone Duo displays

| Display | Pixels | Points @3x |
|---|---|---|
| Cover | 1398 × 2034 | 466 × 678 |
| Inner | 2007 × 2853 | 669 × 951 |

The renderers adapt to whichever display the app is on.

## Setting a wallpaper

iOS doesn't let an app set the wallpaper itself, so the app saves a Live Photo instead:

1. Tap the controls button, choose a wallpaper or palette, then tap **Live Photo** and pick **Inner display**, **Cover display** or **This screen**.
2. The app renders a 3-second clip: the still is saved at the display's full resolution and the H.264 video at up to 1920 px on its long side. Both are saved to Photos as one Live Photo.
3. Go to **Settings › Wallpaper › Add New Wallpaper › Photos**, pick the photo, and turn on **Live**.

## Build

- Xcode 27.2+ with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`)
- iOS 18.0+ deployment target. The iPhone Duo simulator needs the iOS 27.2 (iPhone19,4) runtime.

```sh
xcodebuild -project DuoWalls.xcodeproj -scheme DuoWalls \
  -destination 'platform=iOS Simulator,name=iPhone Duo' build
```

In Debug builds, `-exportOnLaunch inner|cover` starts a Live Photo export when the app launches. It's used for automated checks.

## Claude Code

The project enables the official `xcode@claude-plugins-official` plugin in `.claude/settings.json`.

## Project layout

```
DuoWalls/
  App/DuoWallsApp.swift
  UI/ContentView.swift              controls, palette swatches, export UI
  Rendering/Shaders.metal           fluid kernels, feedback kernel, display shaders
  Rendering/MetalContext.swift      device, pipelines, shared types
  Rendering/DriftRenderer.swift     fluid sim + palettes
  Rendering/ArabesqueRenderer.swift feedback ornament + presets
  Rendering/WallpaperView.swift     MTKView, touches, CoreMotion
  Export/LivePhotoExporter.swift    offscreen render → JPEG + MOV → Photos
```

*This is a fan project and isn't affiliated with Apple. No Apple screensaver code or artwork is included; everything is reimplemented from scratch.*

## License

MIT — see [LICENSE](LICENSE).
