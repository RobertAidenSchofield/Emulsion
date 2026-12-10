#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BUILD="$ROOT/build/spectral-full-check"; mkdir -p "$BUILD"
xcrun -sdk macosx metal -c "$ROOT/App/Film/Spectral/SpectralStages.metal" -o "$BUILD/s.air"
xcrun -sdk macosx metallib "$BUILD/s.air" -o "$BUILD/s.metallib"
xcrun -sdk macosx swiftc -O -swift-version 6 -o "$BUILD/full-check" \
  "$ROOT/App/Film/Spectral/SpectralRenderer.swift" "$ROOT/App/Film/Spectral/SpectralPipeline.swift" \
  "$ROOT/App/Film/FilmDeveloper.swift" "$ROOT/App/Film/CubeLUT.swift" "$ROOT/App/Film/Stock.swift" "$ROOT/App/Film/FilmLook.swift" "$ROOT/App/Camera/ShelfPreviews.swift" "$ROOT/App/Preview/LivePreviewRenderer.swift" \
  "$ROOT/tools/spectral/full-check/main.swift"
"$BUILD/full-check" "$BUILD/s.metallib" "${@:-$ROOT/tools/spectral/data/kodak_portra_400}"
