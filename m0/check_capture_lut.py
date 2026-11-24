"""M4 check: how close is the capture path (ACEScct → 65³ LUT) to full spektrafilm?

Feeds the same scene-linear AP1 image to
  A. the app's path: ACEScct encode → trilinear 65³ LUT → Display P3
  B. spektrafilm per-pixel (lut_mode: what the LUT was baked from)  → isolates LUT sampling error
  C. spektrafilm full, spatial effects on but grain off, no auto-exposure → what the LUT leaves out
and reports ΔE2000 (Display P3 → Lab, D65).

Usage: <spektrafilm venv python> -I check_capture_lut.py LUT_DIR [IMAGE]
"""
import sys
from pathlib import Path

import colour
import numpy as np
import OpenImageIO as oiio

from spektrafilm.runtime.params_builder import digest_params, init_params
from spektrafilm.runtime.pipeline import SimulationPipeline
from spektrafilm_lut_creator import color_spaces as cs

STOCKS = {
    "portra400": ("kodak_portra_400", "kodak_portra_endura"),
    "ektar100": ("kodak_ektar_100", "kodak_portra_endura"),
    "gold200": ("kodak_gold_200", "kodak_portra_endura"),
    "vision3_500t": ("kodak_vision3_500t", "kodak_2383"),
}
REF = Path(__file__).resolve().parent.parent / "reference" / "spektrafilm"
DEFAULT_IMAGE = REF / "img/test/portrait_leaves_32bit_linear_prophoto_rgb.tif"


def load_ap1(path: Path, long_side: int = 512) -> np.ndarray:
    """Linear ProPhoto TIFF → linear AP1 (ACEScg), downsampled."""
    buf = oiio.ImageBuf(str(path))
    spec = buf.spec()
    scale = long_side / max(spec.width, spec.height)
    roi = oiio.ROI(0, int(spec.width * scale), 0, int(spec.height * scale), 0, 1, 0, 3)
    small = oiio.ImageBufAlgo.resize(buf, roi=roi)
    rgb = small.get_pixels(oiio.FLOAT)[..., :3].astype(np.float64)
    return colour.RGB_to_RGB(rgb, "ProPhoto RGB", "ACEScg", chromatic_adaptation_transform="Bradford")


def spektrafilm(ap1: np.ndarray, film: str, paper: str, *, lut_mode: bool) -> np.ndarray:
    params = init_params(film_profile=film, print_profile=paper)
    params.debug.lut_mode = lut_mode
    params.io.input_color_space = "ACEScct"  # AP1 primaries; values are linear
    params.io.input_cctf_decoding = False
    params.io.output_color_space = "Display P3"
    params.io.output_cctf_encoding = True
    params.camera.auto_exposure = False
    params.film_render.grain.active = False
    params = digest_params(params)
    return np.clip(SimulationPipeline(params).process(ap1), 0, 1)


def delta_e(a_p3: np.ndarray, b_p3: np.ndarray) -> np.ndarray:
    def lab(p3):
        xyz = colour.RGB_to_XYZ(p3, "Display P3", apply_cctf_decoding=True)
        return colour.XYZ_to_Lab(xyz, colour.CCS_ILLUMINANTS["CIE 1931 2 Degree Standard Observer"]["D65"])
    return colour.delta_E(lab(a_p3), lab(b_p3), method="CIE 2000")


def main(lut_dir: Path, image: Path) -> None:
    ap1 = load_ap1(image)
    acescct = cs.encode_cctf(np.clip(ap1, 0, None), "ACEScct")
    print(f"image {image.name} {ap1.shape[1]}×{ap1.shape[0]}, mid-grey ACEScct {cs.encode_cctf(np.array([0.18]), 'ACEScct')[0]:.3f}")
    print(f"{'stock':14s} {'LUT vs per-pixel':>22s} {'LUT vs full (no grain)':>26s}")
    for name, (film, paper) in STOCKS.items():
        lut = colour.read_LUT(str(lut_dir / f"{name}_capture.cube"))
        a = np.clip(lut.apply(acescct), 0, 1)
        b = spektrafilm(ap1, film, paper, lut_mode=True)
        c = spektrafilm(ap1, film, paper, lut_mode=False)
        e_ab, e_ac = delta_e(a, b), delta_e(a, c)
        print(f"{name:14s} mean {e_ab.mean():5.2f} p95 {np.percentile(e_ab, 95):5.2f}    "
              f"mean {e_ac.mean():5.2f} p95 {np.percentile(e_ac, 95):5.2f}")


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]) if len(sys.argv) > 2 else DEFAULT_IMAGE)
