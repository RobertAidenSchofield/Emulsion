#!/usr/bin/env bash
# Copies exported spectral stocks (manifest + tables, no fixtures) into the app bundle's data.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
rm -rf "$ROOT/App/Resources/Spectral" && mkdir -p "$ROOT/App/Resources/Spectral"
cp -R "$ROOT/tools/spectral/data/_shared" "$ROOT/App/Resources/Spectral/"
for dir in "$ROOT"/tools/spectral/data/*/; do
  [ "$(basename "$dir")" = "_shared" ] && continue
  stock=$(basename "$dir")
  mkdir -p "$ROOT/App/Resources/Spectral/$stock"
  find "$dir" -maxdepth 1 -type f \( -name '*.f32' -o -name 'manifest.json' \) -exec cp {} "$ROOT/App/Resources/Spectral/$stock/" \;
done
du -sh "$ROOT/App/Resources/Spectral"
