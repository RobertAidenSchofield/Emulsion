<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Emulsion/assets/Logos/emulsion-lockup-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="Emulsion/assets/Logos/emulsion-lockup-light.svg">
    <img alt="Emulsion" src="Emulsion/assets/Logos/emulsion-lockup-light.svg" width="260">
  </picture>
</p>

<p align="center">
  <strong>A native iOS film camera built around physical spectral film simulation — live in the viewfinder, developed from RAW on device.</strong>
</p>

<p align="center">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white">
  <img alt="Platform" src="https://img.shields.io/badge/iOS-27.1%2B%20%7C%20iPhone%20Duo-000000?style=flat-square&logo=apple&logoColor=white">
  <img alt="Metal" src="https://img.shields.io/badge/GPU-Metal%20%2B%20Core%20Image%20RAW%209-4A4A4A?style=flat-square">
  <img alt="License" src="https://img.shields.io/badge/License-GPLv3-blue?style=flat-square">
</p>

Emulsion pairs a calm, photographer-first camera interface with the physics of real photographic emulsions. While you compose, a zero-copy Metal pipeline renders your loaded film stock live in the viewfinder at 60 fps. When you press the shutter, Emulsion captures a RAW negative (Bayer RAW or Apple ProRAW) and develops it on the GPU using full spectral film simulation — modeling spectral dye curves, DIR coupler diffusion, optical scatter, halation, and organic grain.

---

## Goals

- **Live film in the viewfinder, full physics on the negative.** Keep framing responsive with zero-copy Metal 3D LUT previews while reserving the full multi-stage spectral simulation for captured shots and Develop.
- **72 film stocks behind a quiet interface.** Carry a deep shelf of 72 stocks grouped by feel (*Clean & natural*, *Warm & golden*, *Vivid*, *Cinema*, *Slide*, *Black & white*, and *Experimental*) without cluttering the shutter screen — only your active bag of rolls sits on the camera, and every tile previews your live scene.
- **Full physical spectral emulsions on device.** Run the full spectral pipeline on GPU for 16 flagship emulsions (Kodak Portra 160 / 400 / 800 / +1 / +2, Vision3 50D / 200T / 250D / 500T, Ektar 100, Gold 200, Ultramax 400, Verita 200D, Fujifilm Pro 400H, C200, and Superia X-TRA 400), alongside calibrated 3D capture LUTs and film effects for all 72 stocks.
- **First-class iPhone Duo support.** Adapt naturally across closed outer display, open-flat wide layout, book-folded two-page layouts, and tabletop/waist-level poses — including an automatic 6×6 square waist-level finder on half-fold, outer-display `CameraCaptureAccessory` subject preview, active fold/camera reserved-region avoidance, and direction-aware dual front cameras.
- **Non-destructive Lab & Photos Extension.** Re-develop any shot (camera RAW, front-camera capture, or imported photo) with exposure, warmth, grain, halation, print/paper controls, and crop/geometry — both inside Emulsion and directly inside Apple Photos (`Photos › Edit › Emulsion`).
- **On-device intelligence, zero cloud dependency.** Use Apple Intelligence (`FoundationModels`) and `Vision` entirely on device to suggest films for the live scene, search the shelf by mood, score best frames on a roll (aesthetics, sharpness, face quality, deduplication), and title frames and rolls.

---

## Architecture

Emulsion runs two synchronized pipelines from one shared stock & recipe model:

1. **Live Viewfinder Path (60 fps):** The colour portion of spectral film simulation (negative + print + scan, without spatial effects) is a per-pixel transform captured cleanly in a 3D LUT. Camera frames stream from `AVCaptureVideoDataOutput` straight into Metal via `CVMetalTextureCache` (zero copy) and render through `Viewfinder.metal` at screen resolution, keeping thermals and latency low.
2. **Capture & Develop Path (Full GPU Simulation):** Pressing the shutter captures Bayer RAW or Apple ProRAW (or HEIF on front cameras). `FilmDeveloper` decodes RAWs to scene-linear AP1 (ACEScg) via Core Image **RAW 9** (Neural Engine demosaic/denoise), then executes either the full multi-stage `SpectralRenderer` (`SpectralStages.metal`) for spectral emulsions or the ACEScct 3D LUT + grain/halation/print pipeline (`FilmDevelop.metal`), saving both the original negative and the Display P3 JPEG.

```mermaid
flowchart LR
    subgraph Live["Live Viewfinder (60 fps)"]
        direction TB
        VDO["AVCaptureVideoDataOutput<br/>(BGRA · Zero-Copy)"]
        CACHE["CVMetalTextureCache"]
        VF["Viewfinder.metal<br/>(3D LUT · Display P3)"]
        MTK["MTKView + LiveTiles<br/>(+ SubjectView Accessory)"]
        VDO --> CACHE --> VF --> MTK
    end

    subgraph Capture["RAW Capture & Develop (On-Device GPU)"]
        direction TB
        PHOTO["AVCapturePhotoOutput<br/>(Bayer RAW / ProRAW / Front HEIF)"]
        RAW9["CIRAWFilter · RAW 9<br/>(Neural Engine Demosaic/Denoise)"]
        AP1["Linear AP1 (ACEScg)<br/>RGBA16F Metal Texture"]
        SPEC["SpectralRenderer (16 stocks)<br/>Scatter · Halation · DIR · Grain"]
        LUT["FilmDevelop.metal (LUT path)<br/>ACEScct · 3D LUT · Grain · Halation"]
        OUT["PhotoEdit + Display P3 JPEG<br/>(Documents/Roll & Photos)"]
        PHOTO --> RAW9 --> AP1
        AP1 --> SPEC --> OUT
        AP1 --> LUT --> OUT
    end

    RECIPE[("Stock Catalogue & Recipe<br/>(Single Source of Truth)")]
    RECIPE -.-> VF
    RECIPE -.-> SPEC
    RECIPE -.-> LUT
```

---

## Technology Stack

| Layer | Technologies | Role in Emulsion |
|---|---|---|
| **App & UI** | Swift 6, SwiftUI, XcodeGen | Declarative multi-pose layouts, actor-isolated camera & develop pipelines, custom dark/light design system ([`Emulsion/README.md`](Emulsion/README.md)) |
| **Camera Capture** | `AVFoundation`, `AVKit` | Dual RAW pipelines (Bayer RAW & Apple ProRAW), manual ISO/shutter & EV dials, tap-to-focus & AE/AF lock, Camera Control (`onCameraCaptureEvent`) |
| **iPhone Duo** | iOS 27.1 SDK (`reservedRegions`, `UIHingeInteraction`, `CameraCaptureAccessory`, `AVCaptureDeviceDirectionCoordinator`, `AVCaptureDevice.RotationCoordinator`) | Active `.division` (fold) and `.occlusion` (camera) avoidance, book/tabletop layouts, waist-level 6×6 mode on half-fold, outer-display subject viewfinder, automatic outer/inner front-camera direction tracking |
| **Live GPU Preview** | Metal, `MetalKit`, `CVMetalTextureCache` | Zero-copy camera frames straight into `Viewfinder.metal` and `ShelfTiles.metal` for 60 fps viewfinder & live stock swatches |
| **RAW Decoding** | Core Image `CIRAWFilter` (**RAW 9**) | Prefers `.version9` / `.version9DNG` Neural Engine joint demosaic/denoise with background on-demand model pre-downloading (`downloadAllResources` / `downloadResources`) and graceful fallback to Apple's default & older decoders |
| **Film Simulation** | Custom Metal Compute (`SpectralStages.metal`, `FilmDevelop.metal`) | Scene-linear AP1 (ACEScg) processing, physical spectral reconstruction & dye/coupler/print/scan stages for 16 stocks, ACEScct 3D LUT + grain/halation/lab controls for all 72 stocks |
| **On-Device AI** | `FoundationModels`, `Vision` | Scene-aware film suggestions (multimodal vision when supported, `ClassifyImageRequest` fallback), mood search, best-frame scoring (aesthetics, Laplacian sharpness, face capture quality, `FeaturePrintObservation` dedupe), frame & roll titles |
| **System Integration** | `PhotosUI` / `PHContentEditingController`, Files App | Embedded `EmulsionEditing` Photos extension sharing the same `FilmDeveloper` engine and bundled resources; `Documents/Roll` exposed in Files |

---

## Upstream Lineage, Forks & Reference Projects

Emulsion builds on an open-source film-simulation ecosystem. The reference checkouts under [`reference/`](reference/) directly informed Emulsion's physics, GPU kernels, stock library, and iOS architecture:

| Project | Authors / Origin | Stack & License | Relationship & What Emulsion Draws From It |
|---|---|---|---|
| **[spektrafilm](https://github.com/andreavolpato/spektrafilm)** | Andrea Volpato | Python, NumPy, rawpy, OpenImageIO · **GPLv3** (profiles **CC BY-SA 4.0**) | **The physics source of truth.** Defines spectral reconstruction, negative exposure & dye curves, DIR coupler diffusion, enlarger print, scanner, halation, and grain models. Used as ground truth, fixture oracle, and LUT baker (`spektrafilm-lut`). |
| **[spektrafilm-rs](https://github.com/turbasvin/spektrafilm-rs)** | turbasvin | Rust, `wgpu` (WGSL), f64 CPU · **GPLv3** | **Bit-faithful Rust/GPU port of `spektrafilm`.** Its 26 WGSL compute kernels and fast parity-verified CLI served as the reference for translating spectral stages into Metal Shading Language (`SpectralStages.metal`) and validating output parity. |
| **[Negs](https://github.com/noahhaasis/negs)** | Noah Haasis | Rust (forked from `spektrafilm-rs`), SwiftUI, WebGPU/WASM · **GPLv3** | **Engine evolution & stock catalogue source.** Proved f32 GPU parity against f64 CPU (fixing halation, DIR coupler, and grain shortcuts), pioneered memory-handoff & bounded RAW decoding patterns, inspired live stock-preview tiles and the `InkSlider` control, and supplied the expanded 72-film catalogue (including profiles adapted from **Fotufilm** by MUAStudio under CC BY-SA 4.0). |
| **[SpektraCam](https://github.com/runzeni/SpektraCam)** | runzeni | Swift, SwiftUI, Metal, AVFoundation · **GPLv3** | **Native iOS port of `spektrafilm`.** Informed iOS RAW capture (`AVCapturePhotoOutput`), `actor`-isolated GPU pipeline structure, packed binary spectral tables, and Python-fixture → Swift verification harnesses. Emulsion diverges by adding a live Metal viewfinder, a simplified bag/shelf camera UX, RAW 9 wiring, Apple Intelligence, and iPhone Duo poses. |

---

## Repository Structure

```text
.
├── App/
│   ├── EmulsionApp.swift           # @main entry point
│   ├── Camera/                     # CameraScreen, CameraModel, CameraService, Controls, ShelfView, LiveTiles
│   ├── Duo/                        # iPhone Duo hinge reader & outer-display SubjectView accessory
│   ├── Preview/                    # LivePreviewRenderer, MetalViewfinder, Viewfinder.metal, ShelfTiles.metal
│   ├── Film/
│   │   ├── FilmDeveloper.swift     # Actor-isolated RAW 9 + Metal develop/preview engine
│   │   ├── FilmDevelop.metal       # ACEScct 3D LUT + grain/halation/print shader
│   │   ├── Spectral/               # SpectralPipeline, SpectralRenderer, SpectralStages.metal
│   │   ├── CubeLUT.swift           # .cube parser & 3D MTLTexture loader
│   │   ├── FilmLook.swift          # Per-stock defaults & Lab look model
│   │   ├── PhotoEdit.swift         # Non-destructive geometry, crop & tone edits
│   │   └── Stock.swift             # Catalogue model & bundle resource lookup
│   ├── Roll/                       # RollView, LibraryView, DevelopView, CropCanvas, FrameScores
│   ├── Intelligence/               # FilmIntelligence (FoundationModels + Vision)
│   ├── Storage/                    # RollStore, RollBook, LibraryStore
│   ├── Design/                     # Emulsion tokens & reusable components
│   └── Resources/
│       ├── Stocks/                 # catalogue.json + baked 3D LUTs (72 stocks)
│       └── Spectral/               # Exported binary spectral tables (16 emulsions + _shared)
├── Extension/                      # EmulsionEditing Photos Photo Editing extension
├── Emulsion/                       # Brand, typography, colour & component specification
├── tools/
│   ├── catalogue/                  # Catalogue curation & LUT baking scripts
│   ├── spectral/                   # Spectral table export & parity check harnesses
│   ├── develop-check/              # macOS CLI verification for preview, meter, look & full develop
│   ├── shelf-check/                # Shelf & LUT sanity checks
│   └── testflight/                 # upload.sh, asc.sh, ExportOptions.plist
├── m0/                             # Early prototype / LUT bake validation harness
├── reference/                      # Upstream reference checkouts (spektrafilm, spektrafilm-rs, negs, SpektraCam)
├── project.yml                     # XcodeGen project specification
└── LICENSE                         # GNU General Public License v3.0
```

---

## Getting Started

### Requirements
- **Xcode 27.2+** with the **iOS 27.1+ SDK**
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`)
- A physical iPhone (or iPhone Duo / Device Hub) for live camera capture, Metal viewfinder, and RAW 9 Neural Engine decoding

### Generate & Build

```zsh
# Generate Emulsion.xcodeproj from project.yml
xcodegen generate

# Build Emulsion + EmulsionEditing for iOS
xcodebuild -project Emulsion.xcodeproj \
  -scheme Emulsion \
  -destination 'generic/platform=iOS' \
  build
```

Open `Emulsion.xcodeproj` in Xcode, select your development team, and run on device.

### TestFlight Upload

[`tools/testflight/upload.sh`](tools/testflight/upload.sh) regenerates the project, stamps a monotonic timestamp build number (`yyyyMMddHHmm`), archives `Emulsion` (and its embedded `EmulsionEditing` extension) in `Release`, and uploads to App Store Connect:

```zsh
# Using an App Store Connect API key (~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8)
ASC_KEY_ID=<key_id> ASC_ISSUER_ID=<issuer_id> ./tools/testflight/upload.sh

# Or using the Apple Account signed into Xcode › Settings › Accounts
./tools/testflight/upload.sh
```

### Verification & Data Tooling

- **Spectral parity checks:** [`tools/spectral/check/run.sh`](tools/spectral/check/run.sh) and [`tools/spectral/full-check/run.sh`](tools/spectral/full-check/run.sh)
- **Develop pipeline checks on macOS:** [`tools/develop-check/main.swift`](tools/develop-check/main.swift)
- **Catalogue baking:** [`tools/catalogue/bake_catalogue.py`](tools/catalogue/bake_catalogue.py)

---

## Design System

See [`Emulsion/README.md`](Emulsion/README.md) for the brand voice, dark/light colour tokens, SF Pro / SF Mono typography, spacing, iconography, and accessibility standards.

---

## License & Attribution

- **Source code:** Licensed under the **GNU General Public License v3.0** — see [`LICENSE`](LICENSE).
- **Film stock profiles:** Derived from [`spektrafilm`](https://github.com/andreavolpato/spektrafilm) (Andrea Volpato) and Fotufilm (MUAStudio, via [`Negs`](https://github.com/noahhaasis/negs)) under **CC BY-SA 4.0**.
- **Trademarks:** Film stock names and emulsion references are used strictly for descriptive simulation purposes; Emulsion is not affiliated with or endorsed by Eastman Kodak, Fujifilm, Ilford, Lomography, or any film manufacturer.
