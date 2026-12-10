#!/usr/bin/env bash
# Builds the app's FilmDeveloper for macOS and renders DNGs through every stock.
# Usage: m0/harness/run.sh [dng...]   (defaults to the Negs sample DNGs)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="$ROOT/build/harness"; mkdir -p "$BUILD"
xcrun -sdk macosx metal -c "$ROOT/App/Film/FilmDevelop.metal" -o "$BUILD/FilmDevelop.air"
xcrun -sdk macosx metal -c "$ROOT/App/Film/Spectral/SpectralStages.metal" -o "$BUILD/SpectralStages.air"
xcrun -sdk macosx metallib "$BUILD/FilmDevelop.air" "$BUILD/SpectralStages.air" -o "$BUILD/FilmDevelop.metallib"
xcrun -sdk macosx swiftc -O -swift-version 6 -o "$BUILD/develop" \
  "$ROOT/App/Film/FilmDeveloper.swift" "$ROOT/App/Film/Spectral/SpectralRenderer.swift" "$ROOT/App/Film/Spectral/SpectralPipeline.swift" "$ROOT/App/Film/CubeLUT.swift" "$ROOT/App/Film/Stock.swift" "$ROOT/App/Film/FilmLook.swift" \
  "$ROOT/m0/harness/main.swift" 2>&1 | grep -v "^$" || true
[ $# -gt 0 ] || set -- "$ROOT"/reference/negs/web/sample/IMG_0316.dng "$ROOT"/reference/negs/web/sample/DSC_6377.dng
"$BUILD/develop" "$BUILD/FilmDevelop.metallib" "$ROOT/App/Resources/Stocks" "$ROOT/m0/harness/out" "$@"
