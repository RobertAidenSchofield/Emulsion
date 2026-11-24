#!/usr/bin/env bash
# M0 — rebuild the reference LUTs and renders from scratch.
# Run from anywhere: ./m0/build_m0.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REF="$ROOT/reference"
OUT="$ROOT/m0"
PY_LUT="$REF/spektrafilm/.venv/bin/spektrafilm-lut"
NEGS="$REF/negs/target/release/spektrafilm"

# --- 1. Reference repos (shallow clones) -----------------------------------
mkdir -p "$REF"
for r in andreavolpato/spektrafilm turbasvin/spektrafilm-rs noahhaasis/negs runzeni/SpektraCam; do
  [ -d "$REF/${r#*/}" ] || git clone --depth 1 "https://github.com/$r.git" "$REF/${r#*/}"
done

# --- 2. Tooling --------------------------------------------------------------
if [ ! -x "$PY_LUT" ]; then
  (cd "$REF/spektrafilm" && uv venv --python 3.13 .venv && uv pip install --python .venv/bin/python -e .)
fi
if [ ! -x "$REF/spektrafilm-rs/target/release/spektrafilm-f64" ]; then
  (cd "$REF/spektrafilm-rs" \
    && cargo build --release --features precision-f64 -p spektrafilm-cli \
    && cp target/release/spektrafilm target/release/spektrafilm-f64)
fi
# f32 build last, so target/release/spektrafilm is the f32 GPU binary.
(cd "$REF/spektrafilm-rs" && cargo build --release -p spektrafilm-cli)
# Our patch: `export-lut --input acescct` (scene-linear input for the capture LUT).
(cd "$REF/negs" && { git apply --check "$OUT/patches/negs-export-lut-acescct.patch" 2>/dev/null \
  && git apply "$OUT/patches/negs-export-lut-acescct.patch" || true; } \
  && cargo build --release -p spektrafilm-cli)

# --- 3. Viewfinder LUTs (33^3, Display P3 in/out, exposure gain 1.0) --------
# Python API, not the CLI: the CLI ignores --stops-above-gray (see the script).
# Reference bakes (Python spektrafilm); the app now uses the Negs-baked shelf below.
"$REF/spektrafilm/.venv/bin/python" -I "$OUT/bake_viewfinder_luts.py" "$OUT/luts/spektrafilm"
# HP5 Plus only exists in Negs (B&W channel model); its exporter is sRGB in/out.
(cd "$REF/negs" && "$NEGS" export-lut --film ilford_hp5_plus --paper ilford_mgrc_deluxe_grade2 \
  --size 33 -o "$OUT/luts/spektrafilm/hp5plus.cube" --data-dir data)

# --- 3b. Capture LUTs (65^3, ACEScct in → Display P3 out) for the render on capture
"$REF/spektrafilm/.venv/bin/python" -I "$OUT/bake_viewfinder_luts.py" "$OUT/luts/spektrafilm" --capture
(cd "$REF/negs" && "$NEGS" export-lut --film ilford_hp5_plus --paper ilford_mgrc_deluxe_grade2 \
  --size 65 --input acescct -o "$OUT/luts/spektrafilm/hp5plus_capture.cube" --data-dir data)
# --- 3c. The film shelf: every shootable Negs film → Stocks/catalogue.json + .flut LUTs
"$REF/spektrafilm/.venv/bin/python" -I "$ROOT/tools/catalogue/bake_catalogue.py" "$REF/negs" "$ROOT/App/Resources/Stocks"
# --- 3d. M4.2 spectral tables + fixtures for every spektrafilm negative on the shelf, then checks
for pair in fujifilm_c200:fujifilm_crystal_archive_typeii fujifilm_pro_400h:fujifilm_crystal_archive_typeii \
            fujifilm_xtra_400:fujifilm_crystal_archive_typeii kodak_ektar_100:kodak_portra_endura \
            kodak_gold_200:kodak_portra_endura kodak_portra_160:kodak_portra_endura kodak_portra_400:kodak_portra_endura \
            kodak_portra_800:kodak_portra_endura kodak_portra_800_push1:kodak_portra_endura \
            kodak_portra_800_push2:kodak_portra_endura kodak_ultramax_400:kodak_portra_endura \
            kodak_verita_200d:kodak_2383 kodak_vision3_200t:kodak_2383 kodak_vision3_250d:kodak_2383 \
            kodak_vision3_500t:kodak_2383 kodak_vision3_50d:kodak_2383; do
  (cd "$REF/spektrafilm" && .venv/bin/python -I "$ROOT/tools/spectral/export_stock.py" "$ROOT/tools/spectral/data" \
    "${pair%%:*}" "${pair##*:}" img/test/portrait_leaves_32bit_linear_prophoto_rgb.tif)
done
"$ROOT/tools/spectral/sync_app_data.sh"          # tables only → App/Resources/Spectral
"$ROOT/tools/spectral/check/run.sh"              # per-pixel stages vs Python
"$ROOT/tools/spectral/full-check/run.sh" $(ls -d "$ROOT"/tools/spectral/data/*/ | grep -v _shared)  # spatial + grain
# Accuracy check of the capture path against full spektrafilm (ΔE2000):
(cd "$REF/spektrafilm" && .venv/bin/python -I "$OUT/check_capture_lut.py" "$OUT/luts/spektrafilm")

# --- 4. Reference renders (full pipeline, 16-bit Display P3 PNG) -------------
mkdir -p "$OUT/renders"
inputs=(
  "$REF/negs/web/sample/IMG_0316.dng"
  "$REF/negs/web/sample/DSC_6377.dng"
  "$REF/spektrafilm/img/test/portrait_leaves_32bit_linear_prophoto_rgb.tif"
  "$REF/spektrafilm/img/targets/cc11.tiff"
)
# Add your own iPhone DNGs here, e.g. "$ROOT/m0/inputs/"*.dng
for i in "${inputs[@]}" "$OUT"/inputs/*.dng; do
  [ -f "$i" ] || continue
  b=$(basename "${i%.*}"); extra=()
  [[ $b == portrait* ]] && extra=(--input-colour "ProPhoto RGB" --input-linear)
  for film in kodak_portra_400 kodak_ektar_100 kodak_gold_200 kodak_vision3_500t ilford_hp5_plus; do
    (cd "$REF/negs" && "$NEGS" process "$i" -o "$OUT/renders/${b}__${film}.png" \
      --bit-depth 16 --color-space "Display P3" --film "$film" ${extra[@]+"${extra[@]}"} --data-dir data >/dev/null)
  done
done
echo "Done: App/Resources/Stocks (shelf), App/Resources/Spectral (M4.2), $OUT/renders"
