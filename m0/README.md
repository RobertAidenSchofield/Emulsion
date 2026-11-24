# M0 — ground truth

Rebuild everything with `./m0/build_m0.sh`.

## What's here

| Path | What | Made with |
| --- | --- | --- |
| `luts/spektrafilm_v034_*_applelog_displayp3/` | 33³ viewfinder LUTs, Apple Log in → Display P3 out, with QA report. **Not usable:** Apple Log disables photo capture; kept for reference | Python spektrafilm 0.3.4, `spektrafilm-lut` |
| `luts/spektrafilm_v034_*_displayp3_displayp3/` | Same, Display P3 (display-encoded) in — the viewfinder LUTs to use for now | same |
| `luts/negs_hp5plus_mgrc2_srgb_srgb/` | HP5 Plus on Multigrade grade 2, sRGB in/out | Negs `export-lut` |
| `renders/<image>__<stock>.png` | Full pipeline (incl. grain, halation), 16-bit Display P3 | Negs `process` (GPU, matches f64 reference) |
| `contact_sheet.jpg` | All renders at a glance | — |

Stock → paper (each film's `target_print`):

| Stock | Paper |
| --- | --- |
| kodak_portra_400 | kodak_portra_endura |
| kodak_ektar_100 | kodak_portra_endura |
| kodak_gold_200 | kodak_portra_endura |
| kodak_vision3_500t | kodak_2383 |
| ilford_hp5_plus | ilford_mgrc_deluxe_grade2 |

## Viewfinder LUTs (current)

The app's LUTs live in `App/Resources/LUTs/` and are made by `bake_viewfinder_luts.py` (colour stocks) and Negs `export-lut` (HP5).

**Exposure fix (M3):** the original bakes in `luts/spektrafilm_*` used spektrafilm's "auto" 4 stops above grey (gain 2.88): mid-grey came out ~1.5 stops bright and highlights crushed into 0.84–0.85. `spektrafilm-lut build --stops-above-gray` is ignored in 0.3.4, so the script uses the Python API with gain 1.0. Grey 0.5 now maps to ≈0.50 for every stock. The old `luts/spektrafilm_*` folders are kept for reference only.

## Tools

- `reference/` holds shallow clones of spektrafilm, spektrafilm-rs, Negs and SpektraCam.
- Python spektrafilm in `reference/spektrafilm/.venv` (Python 3.13 via uv).
- spektrafilm-rs: `target/release/spektrafilm` (f32 GPU) and `spektrafilm-f64` (CPU reference).
- Negs: `reference/negs/target/release/spektrafilm` (run from `reference/negs` or pass `--data-dir`).

## Notes for later milestones

- **HP5 is Negs-only.** Python spektrafilm and spektrafilm-rs have no B&W channel model; Negs profiles add `channel_model: bw` and development times. Use the Negs engine as the reference for HP5.
- **HP5 LUT is sRGB-in only.** Negs' exporter (`crates/spektrafilm-core/src/lut_export.rs`) has no input-space option; patch it for P3 or HLG input at M3.
- **Your own photos.** Put iPhone Duo DNGs in `m0/inputs/` and re-run the script. Needed for M3's "close to M0" check.
