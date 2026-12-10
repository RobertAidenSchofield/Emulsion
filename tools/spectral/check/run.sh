#!/usr/bin/env bash
# Compares the Metal spectral stages with spektrafilm fixtures on this Mac.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BUILD="$ROOT/build/spectral-check"; mkdir -p "$BUILD"
xcrun -sdk macosx metal -c "$ROOT/App/Film/Spectral/SpectralStages.metal" -o "$BUILD/SpectralStages.air"
xcrun -sdk macosx metallib "$BUILD/SpectralStages.air" -o "$BUILD/SpectralStages.metallib"
xcrun -sdk macosx swiftc -O -swift-version 6 -o "$BUILD/spectral-check" \
  "$ROOT/App/Film/Spectral/SpectralPipeline.swift" "$ROOT/App/Film/FilmDeveloper.swift" "$ROOT/App/Film/Spectral/SpectralRenderer.swift" \
  "$ROOT/App/Film/CubeLUT.swift" "$ROOT/App/Film/Stock.swift" "$ROOT/App/Film/FilmLook.swift" "$ROOT/App/Camera/ShelfPreviews.swift" "$ROOT/App/Preview/LivePreviewRenderer.swift" "$ROOT/tools/spectral/check/main.swift"
"$BUILD/spectral-check" "$BUILD/SpectralStages.metallib" $(ls -d "$ROOT"/tools/spectral/data/*/ | grep -v _shared)
