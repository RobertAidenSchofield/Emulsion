"""Bake the viewfinder LUTs (Display P3 in → Display P3 out, 33³) with exposure gain 1.0.

Why the Python API and not `spektrafilm-lut build`: in spektrafilm 0.3.4 the CLI's
--stops-above-gray flag is ignored, so every SDR bake gets the "auto" 4 stops
(gain 2.88), which makes mid-grey ~1.5 stops too bright and crushes highlights.
Apple's video frames are already tone-mapped, so gain 1.0 (white at the input's
native log2(1/0.18) ≈ 2.47 stops) keeps mid-grey at mid-grey.

Usage: <spektrafilm venv python> -I bake_viewfinder_luts.py OUT_DIR [--capture]
"""
import math
import sys
from pathlib import Path

from spektrafilm_lut_creator.builders import BundleBuilder
from spektrafilm_lut_creator.bundles import BundleSpec

STOCKS = {  # film profile → (paper, app LUT name)
    "kodak_portra_400": ("kodak_portra_endura", "portra400"),
    "kodak_ektar_100": ("kodak_portra_endura", "ektar100"),
    "kodak_gold_200": ("kodak_portra_endura", "gold200"),
    "kodak_vision3_500t": ("kodak_2383", "vision3_500t"),
}
NATIVE_STOPS = math.log2(1 / 0.18)  # gain 1.0 for display-encoded input


def bake_capture_luts(out_dir: Path) -> None:
    """65³ ACEScct in → Display P3 out, for the full-resolution render on capture (M4.1).

    ACEScct is a camera-log encoding, so "auto" exposure resolves to identity gain:
    scene-linear 0.18 (AP1) maps straight to the film's mid-grey.
    """
    out_dir.mkdir(parents=True, exist_ok=True)
    for film, (paper, app_name) in STOCKS.items():
        spec = BundleSpec(
            film_profile=film,
            print_profiles=(paper,),
            input_color_space="ACEScct",
            output_color_space="Display P3",
            resolution=65,
            qa=True,
            name=f"capture_{app_name}_acescct_65",
        )
        builder = BundleBuilder(spec)
        bundle_dir = Path(builder.write(builder.build()))
        cube = next(bundle_dir.glob("*.cube"))
        (out_dir / f"{app_name}_capture.cube").write_bytes(cube.read_bytes())
        print(f"{app_name}_capture.cube  ← {bundle_dir}")


def main(out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    for film, (paper, app_name) in STOCKS.items():
        spec = BundleSpec(
            film_profile=film,
            print_profiles=(paper,),
            input_color_space="Display P3",
            output_color_space="Display P3",
            resolution=33,
            stops_above_midgray=NATIVE_STOPS,
            qa=True,
            name=f"viewfinder_{app_name}_p3_gain1",
        )
        builder = BundleBuilder(spec)
        bundle_dir = Path(builder.write(builder.build()))
        cube = next(bundle_dir.glob("*.cube"))
        (out_dir / f"{app_name}.cube").write_bytes(cube.read_bytes())
        print(f"{app_name}.cube  ← {bundle_dir}")


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[2] == "--capture":
        bake_capture_luts(Path(sys.argv[1]))
    else:
        main(Path(sys.argv[1]))
