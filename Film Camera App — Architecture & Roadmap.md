# Film Camera App — Architecture & Roadmap

Nov 24, 2026 · @Someone

## Overview

Build a native iOS camera (Swift, SwiftUI, AVFoundation, Metal) that shows a spektrafilm film look **live in the viewfinder**, then renders the full spectral simulation on the captured RAW. It carries a large film shelf (about 70 films from Negs) behind an interface that stays simple: five rolls in your bag, one camera screen, one short editor.

What changes versus SpektraCam:

- **Live preview.** SpektraCam's viewfinder is a plain `AVCaptureVideoPreviewLayer`; the film look only appears after you open the photo in the editor. This app renders every viewfinder frame through Metal.
- **Simpler UI.** One shutter screen with a stock picker and exposure; a short editor (exposure, print, grain, halation). No Formulae sharing, QR cards, dual LUT slots or film-edge layouts in v1.
- **A film shelf.** Many stocks, little interface. The full Negs catalogue sits on a shelf; the camera shows only the 5 rolls in your bag, and paper is picked for you.

The goal is also learning: each milestone teaches one layer of the iOS and GPU stack (see Learning path).

## Reference repos

spektrafilm is the physics and the source of truth; spektrafilm-rs and Negs show how to make it fast; SpektraCam shows how to ship it on iPhone. Negs is also our source of film stocks and of design ideas.

| Repo                                                          | Language / stack                                                                      | What it is                                                                                                                                                                                                                       | Use it for                                                                          |
| ------------------------------------------------------------- | ------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| [spektrafilm](https://github.com/andreavolpato/spektrafilm)   | Python 3.13, NumPy, rawpy, OpenImageIO; Qt/napari GUI                                 | Reference film simulation: linear RGB → spectral reconstruction → negative exposure + development (dye curves, couplers) → print through an enlarger → scan. Also grain, halation, blur, diffusion. About 10 s for a 6 MP image. | Understanding the model; ground-truth images; baking LUTs with `spektrafilm-lut`    |
| [SpektraCam](https://github.com/runzeni/SpektraCam)           | Swift, SwiftUI, Metal, AVFoundation; iOS 26, Xcode 27.2; about 26k lines              | Native iPhone/iPad port: RAW (DNG/ProRAW) camera, library, editor, darkroom, Formulae, `.cube` LUT bypass, JPEG/PNG export                                                                                                       | Reading a working GPU port, model data packing, RAW capture code                    |
| [spektrafilm-rs](https://github.com/turbasvin/spektrafilm-rs) | Rust; wgpu (WGSL) GPU, f64 CPU, experimental CUDA; about 28k lines                    | Bit-faithful port of spektrafilm with a GPU preview                                                                                                                                                                              | Fast reference renders; WGSL kernels to translate to Metal                          |
| [Negs](https://github.com/noahhaasis/negs)                    | Rust engine (from spektrafilm-rs); SwiftUI Mac app; web (WebGPU/WASM); Windows, Linux | Full darkroom app: GPU render matching the f64 reference, about 86 film and paper profiles, stock previews, borders, presets, library                                                                                            | **Film stock data**; memory and speed fixes; stock picker, slider and border design |

Parts of SpektraCam most worth studying:

- `Rendering/Core/*.swift`: CPU reference ports of each spektrafilm stage (Spectral, Coupler, Grain, Halation, Diffusion, PrintExposure).
- `Rendering/Metal/MetalFilmPipeline.swift` (about 1,700 lines): the GPU graph, an `actor` that keeps frame intermediates on the GPU.
- `Resources/ModelData/`: `StockProfiles.json` plus packed binary tables (`HanatosSpectra.f16`, `HanatosTables.f64`) and `.metalSource` shaders compiled at runtime.
- `Features/Camera/CameraService.swift` and `CameraMeter.swift`: RAW photo output and a 5 Hz `AVCaptureVideoDataOutput` used only for a luma histogram.
- `Scripts/export-*-fixtures.py` + `*-checks.swift`: Python spektrafilm generates fixtures, Swift checks match them. Copy this testing pattern.

## Using spektrafilm-rs for speed

Use [spektrafilm-rs](https://github.com/turbasvin/spektrafilm-rs) as the fast reference and as a shader source, keep the app in Swift + Metal. It speeds up the capture render and your tooling, but it does not make the full pipeline fast enough for a live viewfinder, so the LUT plan stays.

What it is: a GPLv3 Rust workspace (about 28k lines) that claims bit-identical output to Python spektrafilm at f64, a wgpu GPU preview (26 WGSL compute kernels in `crates/spektrafilm-shaders/wgsl/`), an f64 CPU export, and an experimental CUDA backend.

| Measure (from its README, Apple Silicon Mac) | Value                               |
| -------------------------------------------- | ----------------------------------- |
| f64 CPU export, 16 MP RAW, full effects      | 14 s (Python: 22 s)                 |
| GPU f32 preview, 6 MP                        | about 250 ms                        |
| GPU f32 preview, 16 MP                       | about 700 ms                        |
| Parity vs Python, final 8-bit image          | max 1/255, 99.996% identical pixels |

Three ways to use it, best first:

1. **Ground truth and fixtures (M0).** Use its CLI instead of Python to render reference images and test fixtures faster. Its parity tables make it a trustworthy oracle.
2. **Shader source for Metal (M4).** Its kernels (`hanatos2025_rgb_to_raw`, `dir_matmul`, `print_spectral`, `scan_spectral`, `grain`, `gaussian_blur_h/v`…) map one-to-one onto the full render. Translate WGSL to Metal Shading Language with naga (the translator inside wgpu), then hand-tune. Compare against SpektraCam's `MetalFilmPipeline.swift` and keep whichever benchmarks faster.
3. **Embed the Rust core (optional, advanced).** Build `spektrafilm-core` / `spektrafilm-gpu` for `aarch64-apple-ios` as an xcframework and call it from Swift over a C or UniFFI boundary; wgpu runs on Metal on iOS. One known patch: its `Cargo.toml` only picks Accelerate BLAS for `target_os = "macos"`, so iOS would fall back to OpenBLAS; change the cfg to include `ios`. Expect extra work on memory limits and thread counts on a phone.

Why the viewfinder still needs a LUT: 250 ms at 6 MP is about 4 fps. Even if it scaled linearly to a 1 MP preview (about 40 ms), that is on a Mac GPU and still above the 33 ms budget for 30 fps, before phone thermals. Add a benchmark step: same image, same stock, SpektraCam Metal vs spektrafilm-rs wgpu vs your port, on your iPhone.

## What to take from Negs

[Negs](https://github.com/noahhaasis/negs) (GPLv3) builds on spektrafilm-rs and is the most advanced of the four projects. Its biggest result for us: the GPU engine now matches the 64-bit CPU reference, so the phone never needs a CPU export.

Engine results worth copying:

| Result                             | Numbers (from its docs)                                                                                         | Use in our app                                                                                                                        |
| ---------------------------------- | --------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| GPU f32 matches f64 export         | Worst pixel ΔE00 0.19 after fixing shortcuts in halation, DIR couplers and grain (`docs/gpu-vs-cpu-quality.md`) | Full render on capture runs on the GPU only. Read which shortcuts broke parity before writing your own halation and grain             |
| Faster, leaner than spektrafilm-rs | 24 MP: 0.9 s and 2.1 GB vs 1.3 s and 3.6 GB (M1 Pro)                                                            | Port its memory fixes: reuse GPU scratch buffers, free each stage's input as soon as the next stage has it (`docs/handoff-memory.md`) |
| Viewport rendering                 | Renders only visible pixels while a slider moves; full resolution on release                                    | Develop screen: drag at screen size, refine on release                                                                                |
| Bounded RAW development            | Never builds the full-size RGB image: native peak 999 → 307 MiB on a 60 MP file                                 | Key for iPhone memory at M4                                                                                                           |
| Apple RAW decoder routing          | Tries Apple RAW 9, then 8, checks finite output, records the version                                            | Copy the same fallback logic with `CIRAWFilter`                                                                                       |
| Image Size before film             | Enlarges before simulation so grain and halation form at print size                                             | Optional export setting                                                                                                               |

Warning from its iPhone tests: in Safari on an iPhone 13 Pro, iOS killed the tab at about 2.6 GiB, and a 60 MP file still failed 1 of 4 runs. Set a memory budget per device from the start and test on a real phone.

Architecture caveat: the Negs Mac app runs the Rust engine as a separate helper process over a JSON-lines pipe. iOS apps cannot launch child processes, so if you embed Rust it must be linked into the app (static library + C interface). Negs also has a shared app core in Odin; skip that and keep app logic in Swift.

Design ideas for the iOS screens:

- **Stock picker as thumbnails of your own photo**, each tile showing the current edit with that stock and its paired paper (`docs/stock-previews.md`). In the camera, a horizontal strip of live mini-previews.
- **Ink slider:** 1 pt track, a tick at the default value, a fill from default to the knob only once changed, double-tap to reset (`InkSlider.swift`). Calm and readable on a small screen.
- **Controls grouped like a lab:** Prep, Film & Paper, Camera, Print, Scan & Color, Post.
- **Borders:** solid, keyline, film edge, full 35 mm frame with the stock's edge print.
- **Presets in Python spektrafilm's GUI-state format** (`docs/presets-design.md`), so presets move between your app, Negs and spektrafilm.

Negs argues against film-look LUTs because they cannot do halation, grain or neighbourhood effects. That fits our plan: the LUT covers colour in the viewfinder only, and every saved photo gets the full simulation.

## Licensing

If you copy or port code from either repo, your app must be GPLv3 and open source. Plan for that from day one.

| Part                  | License                                                    | What it means for you                                         |
| --------------------- | ---------------------------------------------------------- | ------------------------------------------------------------- |
| spektrafilm code      | GPLv3                                                      | A port or derivative is GPLv3; publish your source            |
| SpektraCam code       | GPLv3                                                      | Same; keep its notices if you copy files                      |
| Stock profiles (JSON) | CC BY-SA 4.0                                               | Credit Andrea Volpato; share changes under the same license   |
| Baked LUTs            | Custom: commercial use and free sharing allowed, no resale | You can bundle LUTs in a free app; do not sell them as a pack |

Keep `LICENSE`, `SPEKTRAFILM_LICENSE.txt` and a third-party notices file in the repo and in an About screen, as SpektraCam does. Do not use film brand names in the UI without care; SpektraCam uses `F·` / `K·` aliases and a no-affiliation disclaimer. I'm not a lawyer: check App Store distribution of GPLv3 apps before you publish there.

Negs (GPLv3 code) adds 29 profiles adapted from Fotufilm by MUAStudio under CC BY-SA 4.0: ship its `FOTUFILM_LICENSE.txt` and credit Fotufilm alongside Andrea Volpato.

## Architecture

Two paths share one recipe: a fast LUT path for the viewfinder and the full spectral path for the photo you keep.

&#91;embedded content: app architecture · preview path and capture path\]

The recipe and model data are the single source of truth; the LUT is just a cached, colour-only snapshot of them.

## Live viewfinder strategy

The full spectral pipeline is too slow for 30 fps, so the viewfinder uses a **baked 3D LUT per stock** and the shutter triggers the real render. The colour part of spektrafilm (film + print + scan, no spatial effects) is a pure per-pixel function, so a LUT captures it almost exactly.

1. **Bake.** For each stock + print pair, run the colour pipeline on a 33³ or 65³ grid. Either offline with `spektrafilm-lut build` (bundle the `.cube` files) or on device by pushing a grid image through your Metal colour stages once and caching the result.
2. **Capture frames.** Add an `AVCaptureVideoDataOutput` in a wide-gamut, 10-bit or BGRA format and feed `CVPixelBuffer`s to Metal through a `CVMetalTextureCache` (zero copy).
3. **Linearize.** The video frame is display-encoded and tone-mapped by Apple. Decode to linear and apply an exposure offset so it roughly matches what the RAW path will see. **Apple Log is ruled out:** setting `.appleLog` or `.appleLog2` as the active colour space makes the photo output inactive (AVFoundation headers), so it cannot coexist with RAW capture. Candidate instead: **HLG BT.2020** frames (less tone-mapped than SDR) with LUTs baked from `--input rec2100hlg`, if the photo format lists HLG and RAW still captures. Decide at M3 using the M2 overlay.
4. **Apply the LUT.** One compute or fragment shader samples a 3D texture with trilinear filtering.
5. **Colour only.** No grain or halation in the viewfinder, to save battery and heat. They appear in the captured photo and in Develop.
6. **Display.** Render into an `MTKView` (or `CAMetalLayer`) at screen resolution, not sensor resolution.
7. **Shutter.** Capture RAW (DNG/ProRAW) with `AVCapturePhotoOutput`, then run the full Metal film pipeline in the background and save both the RAW and the rendered JPEG.

Re-bake the LUT only when the stock, print or a colour parameter changes, not every frame. Budget: under 8 ms per frame on the GPU to stay smooth at 30 fps with headroom.

## Scope and film shelf (v1)

v1 ships the whole Negs catalogue, about 70 films, but the camera only ever shows the 5 rolls in your bag. Choice lives on a shelf you visit; shooting stays one swipe.

**Built 2026-11-24:** 72 films from Negs (all shootable profiles; print stocks excluded), baked by `tools/catalogue/bake_catalogue.py` with the Negs engine into 33³ viewfinder + 49³ capture LUTs (compressed half-float `.flut`, 31 MB). Shelf sheet with technical groups (Colour negative, Slide, Cinema, Black & white, Experimental), search, and an "approx." badge. Choosing a film swaps it into the current roll slot. Live preview tiles done: while the shelf is open, the current viewfinder frame is rendered through every stock's LUT twice a second (240 px tiles, `App/Camera/ShelfPreviews.swift`, `App/Preview/ShelfTiles.metal`; LUTs load 12 per pass in shelf order). The camera's roll strip is now live mini-previews of the five bag rolls (52 pt tiles, 4 Hz, paused while the shelf is open). Still to do: by-feel groups and one-line descriptions, long-press to swap.

**Where the stocks come from.** Bundle Negs' `data/profiles/` (86 JSON profiles, films and papers). 29 are adapted from Fotufilm; the rest come from spektrafilm and Negs' own datasheet work. All are CC BY-SA 4.0. Keep both licence files. Profiles Negs marks _approximate_, _experimental_ or _creative_ get a small badge and never appear in the default bag.

**The bag (camera screen).** Five rolls, swiped left and right over the live viewfinder, like changing cameras. Defaults:

| Roll         | Why it is in                        |
| ------------ | ----------------------------------- |
| Portra 400   | Neutral, forgiving everyday stock   |
| Ektar 100    | Saturated, fine grain               |
| Gold 200     | Warm consumer look                  |
| Vision3 500T | Tungsten cinema stock for night     |
| HP5 Plus     | Black and white, from Negs' B&W set |

**The shelf (one tap from the bag).** The full catalogue, kept simple:

- **Grouped by feel, not by datasheet:** Warm & golden, Clean & natural, Vivid, Cinema, Slide, Black & white, Experimental. Search by name for people who know what they want.
- **Every tile shows your own scene** with that stock, as Negs' stock previews do: the viewfinder frame in the camera, the photo in Develop.
- **One line and three dots per stock:** a sentence ("Golden skin tones, soft contrast") and dot scales for warmth, contrast and grain.
- **Paper is chosen for you** from each film's paired print (`target_print`); changing it lives in Develop's Lab drawer.
- Long-press a tile to swap it into your bag.

**Delight, without clutter.**

- **Loading a roll:** choosing a stock plays a short film-advance animation with a haptic click (Core Haptics).
- **Optional roll mode:** 24 or 36 frames, a frame counter in the viewfinder, a rewind when the roll is done, and the roll appears as a contact sheet. Off by default.
- **Film-edge borders** with each stock's edge print, one tap at export.
- **Sound and haptics** on the shutter that fit the stock's camera era (35 mm, cinema).

**Screens.**

1. **Camera.** Live film viewfinder, the 5-roll bag, shutter, exposure compensation, lens switch.
2. **Shelf.** The grouped catalogue with live previews.
3. **Roll.** Your shots as a contact sheet.
4. **Develop.** Four sliders up front (exposure, warmth, grain, halation); a **Lab** drawer holds print exposure, filtration, paper, couplers and borders.

**Names.** Negs shows real stock names with a trademark notice; SpektraCam uses `F·` / `K·` aliases. Real names are friendlier; decide before App Store submission and keep a no-affiliation notice either way. Don't copy brand box art; draw your own tiles.

Cut from v1: Formulae sharing and QR cards, LUT import, iPad layouts (iPhone Duo is supported), localization, HDR export, community preset import.

## Modules and what to reuse

Write each module yourself, with the matching SpektraCam file open as a reference.

| Module                | Responsibility                                                     | Study in SpektraCam                                                                          |
| --------------------- | ------------------------------------------------------------------ | -------------------------------------------------------------------------------------------- |
| `CameraService`       | `AVCaptureSession`, lens selection, RAW photo output, video frames | `Features/Camera/CameraService.swift`, `CameraMeter.swift`                                   |
| `LivePreviewRenderer` | `CVMetalTextureCache`, LUT shader (colour only), `MTKView`         | New; LUT sampling in `Rendering/CubeLUT.swift`                                               |
| `LUTBaker`            | Build and cache a 3D texture per stock/print/params                | `Rendering/Metal/MetalColorPipeline.swift`                                                   |
| `ModelData`           | Load stock profiles and spectral tables                            | `Resources/ModelData/`, `Rendering/Core/ModelLibrary.swift`, `Scripts/prepare-model-data.py` |
| `FilmPipeline`        | Full render: spectral → negative → print → scan + spatial effects  | `Rendering/Core/*`, `Rendering/Metal/MetalFilmPipeline.swift`                                |
| `RawDecoder`          | DNG/ProRAW to linear scene RGB via Core Image `CIRAWFilter`        | `Rendering/SourceImageRenderer.swift`, `RawAdjustments.swift`                                |
| `Roll` (storage)      | Save RAW + recipe + rendered JPEG                                  | `Features/Library/LibraryFiles.swift`                                                        |
| `Recipe`              | Codable settings struct (stock, print, exposure, grain)            | `Models/ParameterCatalog.swift`, `StockDefaults.swift`                                       |
| Checks                | Compare Swift/Metal output against Python fixtures                 | `Scripts/export-*-fixtures.py`, `*-checks.swift`                                             |

## Roadmap

Six milestones, each ending in something that runs on your iPhone. Each one's "done when" is the gate to the next.

1. **M0 — Python ground truth.** Install spektrafilm (Python 3.13) and build the spektrafilm-rs CLI, render a few of your own DNGs with the 5 stocks, bake `.cube` LUTs with `spektrafilm-lut`. _Done when:_ you have reference images and LUTs on disk. **Done 2026-11-24:** see `m0/README.md`.
2. **M1 — Plain camera.** SwiftUI app, `AVCaptureSession`, preview layer, shutter saving DNG to the app's folder. _Done when:_ a RAW file from your app opens in Lightroom or Photos. **Done 2026-11-24:** Bayer RAW and ProRAW both selectable (`App/Camera/CameraService.swift`); DNG opens.
3. **M2 — Metal viewfinder.** Replace the preview layer with `AVCaptureVideoDataOutput` → `CVMetalTextureCache` → `MTKView`, pass-through shader. _Done when:_ 30 fps with no dropped frames in Instruments. **Done 2026-11-24:** steady 30 fps on device when launched without Xcode (debugger warm-up slows the first ~30 s). Fix that mattered: `CVMetalTextureCacheFlush` every frame, else the camera runs out of buffers.
4. **M3 — Live film look.** Load bundled `.cube` LUTs as 3D textures, and add the stock carousel. Colour only: no live grain or halation. _Done when:_ switching stocks is instant and the preview is visibly close to the M0 renders. **In progress 2026-11-24:** LUT viewfinder working on device, switching instant. Still to do: compare with full renders of your own DNGs (`m0/inputs/`).
5. **M4 — Full render on capture.** Port the colour pipeline (spectral → negative → print → scan) to Metal, run it on the captured RAW, save JPEG + recipe. Start from spektrafilm-rs WGSL kernels translated to Metal, check against M0 fixtures, and benchmark against SpektraCam's pipeline. _Done when:_ mean colour error vs Python is small on a test chart. **M4.1 done 2026-11-24 (LUT path):** shutter saves a film JPEG beside the DNG. `CIRAWFilter` (scene-linear) → linear AP1 → ACEScct → 65³ spektrafilm LUT on the GPU, with spektrafilm's center-weighted auto-exposure. ΔE2000 vs Python: mean 0.07 against the per-pixel model, 0.27 against the full render without grain (`m0/check_capture_lut.py`). HP5 via a Negs patch adding ACEScct input (`m0/patches/`). **M4.2 done 2026-11-24 (spectral render on capture):** for the 16 shelf negatives that Python spektrafilm models (Portra 160/400/800 and pushes, Ektar, Gold, Ultramax, Fuji C200/Pro 400H/X-Tra, Vision3 50D/200T/250D/500T, Verita), the shutter renders the full simulation on the GPU: Hanatos spectral upsampling, scatter + 3-bounce halation, DIR couplers with 20 µm + 200 µm diffusion, 3-sub-layer Poisson–binomial grain, 81-wavelength print and scan, CAM16-UCS gamut compression (as a per-paper table over print density, like spektrafilm's `use_scanner_lut`) and the scanner unsharp mask. Checks against Python (`tools/spectral/check`, `tools/spectral/full-check`): per-pixel stages ≤ 3.5×10⁻⁶; full render with grain off mean 0.06, p99 ≈ 1.3 8-bit levels on a 1024 px photo at 6 µm pixels; grain RMS 0.97–1.04× spektrafilm on flat patches. Every other stock keeps the M4.1 LUT path. Limits: spectral path decodes at most 24 MP (memory); slide films (direct scan), Negs-only stocks (B&W, Fotufilm) and glare are not in it; the viewfinder LUTs come from Negs, so preview and spectral render differ by ~ΔE 1.4.
6. **M5 — Develop screen + roll.** Grid of shots, re-render with new settings, export to Photos. Then on-device LUT baking so preview always matches edited parameters. **Done 2026-11-24:** Roll (contact sheet, long-press to delete) from the camera's last-shot button. Develop re-renders a shot with any film (bag, or the shelf with tiles of _this photo_), Exposure ±2 EV, Warmth (RAW white balance, all films), Lab/iPhone meter; for the 16 spectral films also Grain and Halation multipliers and a Lab drawer (print exposure, yellow/magenta enlarger filtration in CC, DIR coupler strength), rebuilt on device from exported enlarger ingredients (exact to 10⁻⁷ at neutral). Previews at 2.5 MP reuse the cached decode; Save renders full size and updates the recipe; Save to Photos is add-only with the capture date. "Use as default for this film" stores the look; new captures use it and the viewfinder LUT is re-baked on device from the spectral model (ΔE00 0.20 mean vs spektrafilm's own bake), so for spectral films the preview matches the capture. Found and fixed: pinning CIRAWFilter's newest decoder made ≤ 0.5× decodes a stop darker. Not done: choosing a different paper (needs per film/paper neutral filtration data), grain/halation/Lab for the 56 LUT-only films.

Then M6, the Photos extension (see Platform features), and M7, iPhone Duo features (see iPhone Duo). **2026-11-24: M7 built (awaiting device test) and the Emulsion design adopted** (`Emulsion/`, `Emulsion — App UI.pdf`): app name Emulsion, design tokens and components (`App/Design/`), app icon, Camera/Shelf/Roll tab bar, camera screen per page 1 (flash, frame counter backed by real 36-exposure rolls, RAW badge, tagline, EV readout + exposure compensation, roll chips with live swatches, lens .5×/1×), curated feel groups/taglines/W-C-G scales for all 72 films (`tools/catalogue/curation.json`). iPhone Duo per page 5: two-page layouts from reserved regions (viewfinder on the top page with the crease labelled, or left page when side by side), waist-level square 6×6 finder and square photos when half-open, Subject view on the outer display (CameraCaptureAccessory), self-timer counted down on both displays, rear-camera selfies mirrored via the direction coordinator. **Stage 2 done the same day:** Shelf (page 2: light theme, search, feel chips, tiles with live preview, tagline, W/C/G dots, LOADED / IN BAG / APPROX badges, long-press to swap into the bag), Roll (page 3: real rolls with frame numbers, dark contact sheet, Best frames from Vision aesthetics scores, earlier rolls; on Duo's open inner display a light table, roll left / Develop right), Develop (page 4: Export, hold to compare, film chip with Change, Lab sheet, ink sliders; on a wide screen the developed negative beside the print), flip camera (front camera shoots processed HEIF, developed like a library photo, mirrored preview), full-width viewfinder with the controls inside its top edge. Simulator screenshots of all four screens checked against the PDF; Duo layouts need the device. After v1: diffusion, second print paper, iPad layout, HDR/16-bit export.

## Performance

The biggest speed-ups come from doing less work; faster GPU math comes after. The table runs from the biggest win down, each item tied to the milestone where you build it.

| #   | Technique                                                                                                                                                                | What it saves                                                                                          | Milestone                |
| --- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------ | ------------------------ |
| 1   | Bake the per-pixel colour chain (film, print, scan) into a 3D LUT: 33³ for preview, 65³ for final. spektrafilm does the same with `use_enlarger_lut` / `use_scanner_lut` | Turns most of the work per pixel into one texture lookup; only grain, halation and blur stay expensive | M3 (preview), M5 (final) |
| 2   | Work at display size: screen resolution in the viewfinder, a 2–3 MP preview copy while editing, full resolution only at export, in tiles                                 | Pixel count, and memory spikes at export                                                               | M2, M4, M5               |
| 3   | Cache each stage's result and rerun only what changed (a grain change skips the film and print stages)                                                                   | Repeat work while dragging sliders                                                                     | M5                       |
| 4   | Keep everything on the GPU: camera frames via `CVMetalTextureCache`, all stages in one command buffer, one readback at the end                                           | CPU–GPU copies and sync stalls                                                                         | M2, M4                   |
| 5   | Make blurs cheap: split each into horizontal + vertical passes, shrink the image before wide blurs, or use `MPSImageGaussianBlur`                                        | Usually the slowest stage (halation, diffusion)                                                        | M4                       |
| 6   | 16-bit floats for stored spectra and intermediate images; keep wavelength sums in 32-bit                                                                                 | Memory bandwidth, without losing accuracy                                                              | M4                       |
| 7   | Treat spectral steps as matrix multiplies: pre-compute combined matrices per stock, use Metal `simdgroup_matrix` operations                                              | Arithmetic in the 81-wavelength integration                                                            | M4                       |
| 8   | Grain from pre-made noise textures scaled by film density, not per-pixel random sampling                                                                                 | Random-number cost per pixel                                                                           | M4                       |
| 9   | Measure each stage with Instruments' Metal System Trace; watch `ProcessInfo.thermalState` and test sustained speed, not one run                                          | Effort spent on the wrong stage                                                                        | Every milestone          |

Rule of thumb: profile first, then fix the one or two stages that take most of the time.

## Platform features

Apple's frameworks add reach and smart suggestions on top of the film engine; none of them touch pixels, so the Metal simulation stays the core. The Photo Editing extension is the biggest win and gets its own milestone, M6.

| Feature                                 | What it adds                                                                     | Milestone | Requirements and limits                                                                                  |
| --------------------------------------- | -------------------------------------------------------------------------------- | --------- | -------------------------------------------------------------------------------------------------------- |
| PhotosPicker + PhotoKit                 | Import any photo; save results to the library, even from the Lock Screen         | M5        | Ask only for add-only library access when saving                                                         |
| Core Image `CIRAWFilter`                | RAW decode to linear RGB, with decoder-version fallback as in Negs               | M4        | Check output is finite; record the decoder version                                                       |
| Vision smudge detection                 | "Clean your lens" hint in the viewfinder                                         | M3        | Run a few times a second, not every frame                                                                |
| Camera Control button + App Intents     | Shutter on the hardware button; open the camera from Shortcuts and Siri          | M3        | Camera Control on iPhone 16 and later                                                                    |
| Locked Camera Capture extension         | Film camera straight from the Lock Screen                                        | After M6  | Must show a viewfinder fast; limited access while locked                                                 |
| **Photo Editing extension**             | Develop any photo inside the Photos app's Edit screen; Photos keeps the original | **M6**    | Store the recipe as adjustment data so edits can be reopened; tight memory limits in extensions          |
| Foundation Models: describe a look      | "Warm 70s summer" → a `@Generable` `Recipe` (stock, exposure, grain, halation)   | After M5  | iOS 26 + Apple Intelligence device; 4,096-token context on device; validate output, keep manual controls |
| Foundation Models: suggest a stock      | Image input picks a stock for the scene (night → Vision3 500T)                   | After M5  | Image input arrives with iOS 27                                                                          |
| Foundation Models: tools + explanations | Model calls `listStocks` / `applyRecipe`; explains what a stock does             | After M5  | Same as above; good for in-app learning                                                                  |

The Photos app's own filters and Photographic Styles are private to Apple and cannot be reused.

New milestone, after M5:

- **M6 — Photos extension.** Package the Develop screen and full render as a Photo Editing extension that reads and writes the recipe as adjustment data. _Done when:_ you can open a photo in Photos, apply a stock from your extension, and reopen the edit later with its settings intact. **Built 2026-11-24 (awaiting device test):** `FilmyEditing` app extension (`Extension/`, `com.apple.photo-editing`). Photos hands over the rendered image (no RAW in extensions), which goes through the same engine as a display-referred source (`FilmSource.image`, linearised, gain 1 like the viewfinder; warmth = white-balance shift). Film strip + the shelf with tiles of this photo, Exposure, Warmth, and for spectral films Grain, Halation and the Lab drawer. Output is a JPEG at the photo's exact size; the spectral engine renders at ≤ 8 MP in the extension (memory) and is scaled up, LUT films render full size. Settings (film, sliders, look, grain seed) are saved as PHAdjustmentData `dev.filmy.Filmy.edit` v1 and restored on reopen. The film data is read from the containing app's bundle (`FilmResources`), so the extension is 2.6 MB.

Sources: [Foundation Models framework](https://developer.apple.com/foundation-models-framework/) · [Foundation Models docs](https://developer.apple.com/documentation/foundationmodels) · [On-device model limits (Apple forums)](https://developer.apple.com/forums/thread/833642) · [Photo editing (HIG)](https://developer.apple.com/design/human-interface-guidelines/photo-editing) · [Photo Editing extensions](https://developer.apple.com/library/content/documentation/General/Conceptual/ExtensibilityPG/Photos.html) · [Lock Screen camera capture (WWDC24)](https://developer.apple.com/wwdc24/10204) · [What's new in ML (Vision smudge detection)](https://developer.apple.com/machine-learning/whats-new)

## Vision features

Vision's masks and scores let the app act like a film photographer and a darkroom printer; the standout is dodge and burn driven by subject masks. All requests below run on device; check each against Apple's docs when you build it.

| Feature                                                                                                | Vision request (min iOS)                                                                                                                                                        | Where           | Milestone |
| ------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------- | --------- |
| Lens smudge hint in the viewfinder                                                                     | `DetectLensSmudgeRequest` (iOS 26)                                                                                                                                              | Camera          | M3        |
| Meter for the subject, biased to the shadows as negative film prefers                                  | Attention saliency (older API)                                                                                                                                                  | Camera          | M3        |
| Read a film box or canister to pick that stock                                                         | Text recognition (older API)                                                                                                                                                    | Camera          | M3        |
| Level guide and auto-straighten                                                                        | Horizon detection (older API)                                                                                                                                                   | Camera, Develop | M3        |
| Best frame from a burst: eyes open, sharp                                                              | Face capture quality (older API)                                                                                                                                                | Camera          | After M5  |
| **Dodge and burn the print exposure** with subject masks                                               | `VNGeneratePersonSegmentationRequest` (iOS 15); `VNGeneratePersonInstanceMaskRequest`, up to 4 people (iOS 17); `VNGenerateForegroundInstanceMaskRequest`, any subject (iOS 17) | Develop         | M5        |
| Crop suggestions for 3:2, 6×6, 6×7 that keep the subject                                               | Saliency bounding box (older API)                                                                                                                                               | Develop         | M5        |
| Scene-based stock suggestion, fallback for Foundation Models                                           | Image classification (older API)                                                                                                                                                | Develop         | After M5  |
| Contact sheet with red grease-pencil marks on the best frames; skip screenshots and receipts on import | `CalculateImageAestheticsScoresRequest`: `overallScore`, `isUtility` (iOS 18)                                                                                                   | Roll            | M5        |
| Group similar shots and apply one recipe to the group                                                  | Image feature prints (older API)                                                                                                                                                | Roll            | After M5  |

Performance rules:

- Run Vision on a small copy (about 512 px), a few times a second, never on every viewfinder frame.
- Vision runs on the Neural Engine, leaving the GPU to the film render.
- Save masks beside the recipe so re-renders reuse them.
- Test on a real phone: the aesthetics request does not run in the Simulator.

Dodge and burn applies to print exposure, not the final image, so it stays true to the darkroom model.

Sources: [Vision](https://developer.apple.com/documentation/vision) · [DetectLensSmudgeRequest](https://developer.apple.com/documentation/vision/detectlenssmudgerequest) · [CalculateImageAestheticsScoresRequest](https://developer.apple.com/documentation/vision/calculateimageaestheticsscoresrequest) · [isUtility](https://developer.apple.com/tutorials/data/documentation/vision/vnimageaestheticsscoresobservation/isutility.md) · [VNGenerateForegroundInstanceMaskRequest](https://developer.apple.com/tutorials/data/documentation/vision/vngenerateforegroundinstancemaskrequest.md) · [VNGeneratePersonSegmentationRequest](https://developer.apple.com/documentation/vision/vngeneratepersonsegmentationrequest) · [Simulator limit (Apple forums)](https://developer.apple.com/forums/thread/757286)

## iPhone Duo

The app supports iPhone Duo from M2 on, and adds Duo-only features in a new milestone, M7. The headline: a half-folded **waist-level finder mode**, and a **film preview for the subject** on the outer display.

Hardware facts that shape the design (iPhone Duo, released October 2026): a 5.4-inch outer display, a 7.6-inch inner folding display, a 48 MP Fusion Main and 48 MP Ultra Wide on the back, no telephoto, two front ultrawide cameras (outer and an under-display inner one).

### Compatibility (every milestone)

- **Build with the iOS 27.1 SDK** and test in the iPhone Duo Simulator in Xcode's Device Hub.
- **Camera direction:** use `AVCaptureDeviceDirectionCoordinator` (one per display) to pick the camera that faces the user; reconfigure the session and mirroring in its change handler. Keep AVFoundation calls in the camera actor: the handler passes an `AVCaptureDeviceDescriptor`.
- **Rotation:** adopt `AVCaptureDeviceRotationCoordinator`, then set `isCameraSensorOrientationCompensationEnabled = false` on the photo output for speed.
- **Inner display layout:** viewfinder on the left page, bag and controls on the right (`ArrangementView`). Keep the shutter and sliders out of the crease and the under-display camera using `GeometryProxy.reservedRegions`.
- **Lenses:** the bag shows Main and Ultra Wide only. Front cameras are capped at 1080p through the Virtual Front Camera, so RAW film selfies use the rear camera (below).

### Duo-only features (M7)

| Feature                              | How it works                                                                                                                                                                                                       | API                                             |
| ------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------- |
| **Waist-level finder**               | Half-fold the phone and look down into the lower page, like a Rolleiflex or Hasselblad. The viewfinder fills a square 6×6 frame, the bag and shutter sit on the other page. Turns on when the hinge is partly open | `onHingeChange` (`.partiallyOpen`, hinge angle) |
| **Subject sees the film look**       | While you shoot on the inner display, the outer display shows the person in front of the lens their portrait already on Portra or HP5, plus the stock name                                                         | `CameraCaptureAccessory` via `.sceneAccessory`  |
| **RAW film selfies**                 | Flip the open phone: shoot with the rear 48 MP camera, frame on the outer display, mirrored preview                                                                                                                | Direction coordinator                           |
| **Tabletop self-timer**              | Stand it half-folded on a table; the outer display counts down 3-2-1 for the group, and Vision face capture quality fires when eyes are open                                                                       | `CameraCaptureAccessory`, Vision                |
| **Negative and print, side by side** | Develop opens like a book: the orange-masked negative on the left page, the print on the right. Unique teaching view of how film works                                                                             | `ArrangementView`                               |
| **Light table**                      | Roll on the left page as a contact sheet, a loupe on the right                                                                                                                                                     | `ArrangementView`                               |
| **Fold to wind (roll mode)**         | A short half-close and reopen advances the frame, with a haptic click. Optional, off by default                                                                                                                    | `onHingeChange`                                 |

What to watch:

- **Accessory limits:** the outer-display accessory only works while the app is full screen on the inner display with an active camera session. Hide the toggle when `onAvailabilityChange` says no.
- **Live feed on the outer display is unconfirmed:** Apple's sample shows a teleprompter, not a camera feed. Our preview is our own Metal-rendered view, which should qualify, but check the docs before building it.
- **Heat:** two displays plus the film render run warm. Render the outer preview at lower resolution and frame rate, and stop it when idle.
- **Hinge data is for live effects, not layout:** lay screens out with the arrangement and region APIs; use hinge angle only for modes and gestures.

Sources: [iPhone Duo (Apple)](https://www.apple.com/bw/iphone-duo/) · [Camera apps on iPhone Duo (Apple tech talk)](https://developer.apple.com/videos/play/tech-talks/111465) · [Multiple displays and scenes on iPhone Duo (Apple tech talk)](https://developer.apple.com/videos/play/tech-talks/111464) · [iOS 27.1 Duo APIs (Classmethod)](https://dev.classmethod.jp/en/articles/ios27-1-iphone-duo-new-apis/) · [Seeing Double with the iPhone Duo (Kodeco)](https://www.kodeco.com/54224360-seeing-double-with-the-iphone-duo/page/2?page=1) · [Duo camera features (MacRumors)](https://www.macrumors.com/guide/iphone-duo-camera/) · [Duo displays (Fstoppers)](https://fstoppers.com/gear/1999-iphone-duo-apples-first-foldable-and-it-some-clever-camera-tricks-904551)

## Learning path

Each milestone teaches one layer; learn just enough of it to finish that milestone.

| Milestone | Concepts you learn                                                                                                                        | Good first resource                                                                                           |
| --------- | ----------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| M0        | Colour science basics: linear vs encoded light, primaries, 3D LUTs, characteristic (H&D) curves                                           | spektrafilm README + `runtime/api.py`                                                                         |
| M1        | Swift syntax, SwiftUI views and state, `async/await`, actors, AVFoundation sessions and permissions                                       | Apple's Swift Tour; AVFoundation "Capture setup" docs                                                         |
| M2        | Metal device/queue/command buffers, textures, compute vs render pipelines, `CVPixelBuffer` formats                                        | Apple "Metal by example" samples; Instruments GPU trace                                                       |
| M3        | 3D textures and trilinear sampling, video-frame colour spaces and linearization                                                           | SpektraCam `Rendering/CubeLUT.swift`                                                                          |
| M4        | Spectral rendering, porting NumPy to Swift/Metal, numeric precision (f16/f32), fixture testing, noise generation, separable Gaussian blur | SpektraCam `Rendering/Core/SpectralCore.swift`, `CouplerCore.swift`, `MetalGrain.swift`, `MetalSpatial.swift` |
| M5        | File storage, Codable, background tasks, memory budgets for large images, PhotoKit export                                                 | SpektraCam `RenderMemoryBudget.swift`, `Features/Export/`                                                     |

## Risks and open questions

- **Preview vs final mismatch.** Video frames are Apple-processed and tone-mapped; the RAW path is not. The preview look will drift unless you calibrate the linearization. Mitigation: shoot a grey card and test chart, tune a per-device exposure offset and curve.
- **Thermal load.** Camera + per-frame GPU work heats the phone. Keep shaders cheap, render at screen size, drop to 24 fps when hot (`ProcessInfo.thermalState`).
- **Full-res render memory.** SpektraCam notes full-resolution export is limited by memory. Render in tiles (see `MetalTiling` checks).
- **Device and OS.** Develop and test on iPhone Duo, iOS 27.1 or later (the Duo APIs need the 27.1 SDK). Duo is not a Pro model, so ProRAW may be unavailable: check `availableRawPhotoPixelFormatTypes` and `isAppleProRAWSupported` on the device at M1, and fall back to Bayer RAW DNG if ProRAW is missing.
- **GPLv3 on the App Store.** Decide early whether you ship via the App Store, TestFlight or source only.

* [x] Which iPhone model and iOS version will you develop on? **iPhone Duo, iOS 27.1+.**
* [x] Do you have a Mac with Xcode? (Required for any iOS work.) **Yes.**
* [x] Should the viewfinder show grain live, or only colour, to save battery? **Colour only.**

