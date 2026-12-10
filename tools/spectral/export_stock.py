"""Export one stock's precomputed spectral tables and per-stage fixtures (M4.2).

spektrafilm does a lot of per-stock setup (spectral upsampling, sensitivity balancing,
mid-grey print balancing, filters). Rather than port that to Swift, we export its
results; the GPU then only runs the per-pixel maths. Each stage is checked twice:
  1. here, in NumPy, using only the exported data  → proves the export is complete;
  2. on the GPU (Swift harness)                     → proves the Metal port.

Layout of OUT_DIR/<stock_id>/:
  manifest.json            scalars, shapes, file names
  *.f32                    little-endian float32 arrays (row-major, shapes in manifest)
  fixtures/<tap>.f32       pipeline tap values for fixtures/input.f32 (H×W×3)

Usage: <spektrafilm venv python> -I export_stock.py OUT_DIR FILM PAPER [IMAGE]
"""
import json
import sys
from pathlib import Path

import colour
import numpy as np

from spektrafilm.runtime.params_builder import digest_params, init_params
from spektrafilm.runtime.pipeline import SimulationPipeline
from spektrafilm.utils.spectral_upsampling import _illuminant_to_xy

INPUT_SPACE = "ACEScct"  # AP1 primaries; values are scene-linear (cctf decoding off)


def build_pipeline(film: str, paper: str) -> SimulationPipeline:
    """Same configuration as the capture-LUT bake: per-pixel (lut_mode), linear AP1 in."""
    params = init_params(film_profile=film, print_profile=paper)
    params.debug.lut_mode = True
    params.io.input_color_space = INPUT_SPACE
    params.io.input_cctf_decoding = False
    params.io.output_color_space = "Display P3"
    params.io.output_cctf_encoding = True
    params.camera.auto_exposure = False
    return SimulationPipeline(digest_params(params))


def fixture_image(image_path: Path | None) -> np.ndarray:
    """Small AP1-linear test image: a real photo plus hard cases (greys, saturated, dark, bright)."""
    rows = []
    greys = 0.18 * 2.0 ** np.linspace(-8, 8, 64)
    rows.append(np.repeat(greys[:, None], 3, axis=1))
    rng = np.random.default_rng(7)
    for _ in range(15):  # random colours over a wide exposure range, some out of gamut-ish
        rgb = rng.uniform(0, 1, (64, 3)) ** 3 * 2.0 ** rng.uniform(-6, 5, (64, 1))
        rows.append(rgb)
    synth = np.stack(rows)  # 16×64×3
    if image_path is None:
        return synth
    import OpenImageIO as oiio
    buf = oiio.ImageBuf(str(image_path))
    roi = oiio.ROI(0, 64, 0, 48, 0, 1, 0, 3)
    small = oiio.ImageBufAlgo.resize(buf, roi=roi).get_pixels(oiio.FLOAT)[..., :3].astype(np.float64)
    photo = colour.RGB_to_RGB(small, "ProPhoto RGB", "ACEScg", chromatic_adaptation_transform="Bradford")
    return np.concatenate([synth, photo], axis=0)  # 64×64×3


def write_f32(path: Path, array: np.ndarray) -> dict:
    path.parent.mkdir(parents=True, exist_ok=True)
    a = np.ascontiguousarray(array, dtype="<f4")
    a.tofile(path)
    return {"file": path.name, "shape": list(a.shape)}


# ----------------------------------------------------------------------------------
# Stage 1 — filming.expose: AP1 linear → log10 film exposure (LOG_E_FILM)

def export_stage1(pipeline: SimulationPipeline, out: Path) -> dict:
    stage = pipeline._filming_stage
    film = stage._film
    if stage._settings.rgb_to_raw_method != "hanatos2025":
        raise SystemExit("only hanatos2025 spectral upsampling is exported")
    if stage._camera.filter_uv[0] > 0 or stage._camera.filter_ir[0] > 0:
        raise SystemExit("UV/IR band-pass filters are not exported yet")

    sensitivity = np.nan_to_num(10 ** film.data.log_sensitivity)
    tc_lut = stage._lut_service.get_filming_tc_lut(sensitivity)  # L×L×3

    # RGB → XYZ (CAT16 to the film's reference illuminant) is linear: read it off a basis.
    illu_xy = _illuminant_to_xy(film.info.reference_illuminant)
    rgb_to_xyz = colour.RGB_to_XYZ(np.eye(3), colourspace=INPUT_SPACE, apply_cctf_decoding=False,
                                   illuminant=illu_xy, chromatic_adaptation_transform="CAT16").T  # 3×3, xyz = M @ rgb

    exposure_scale = 2.0 ** stage._camera.exposure_compensation_ev
    exposure_scale *= stage._color_reference_service.black_white_filming_exposure_correction()
    return {
        "tc_lut": write_f32(out / "tc_lut.f32", tc_lut),
        "rgb_to_xyz": rgb_to_xyz.tolist(),
        "exposure_scale": float(exposure_scale),
        "highlight_boost_ev": float(stage._film_render.halation.boost_ev),
    }


def mitchell(t: np.ndarray, b: float = 1 / 3, c: float = 1 / 3) -> np.ndarray:
    x = np.abs(t)
    near = ((12 - 9 * b - 6 * c) * x**3 + (-18 + 12 * b + 6 * c) * x**2 + (6 - 2 * b)) / 6
    far = ((-b - 6 * c) * x**3 + (6 * b + 30 * c) * x**2 + (-12 * b - 48 * c) * x + (8 * b + 24 * c)) / 6
    return np.where(x < 1, near, np.where(x < 2, far, 0.0))


def cubic_2d(lut: np.ndarray, tc: np.ndarray) -> np.ndarray:
    """Vectorised port of fast_interp_lut._cubic_interp_lut_at_2d (Mitchell, mirrored edges)."""
    size = lut.shape[0]

    def base_frac(coord):
        coord = np.clip(coord, 0.0, size - 1.0)
        base = np.floor(coord).astype(int)
        frac = coord - base
        at_end = coord >= size - 1
        return np.where(at_end, size - 2, base), np.where(at_end, 1.0, frac)

    def mirror(i):
        return np.where(i < 0, -i, np.where(i >= size, 2 * (size - 1) - i, i))

    xb, xf = base_frac(tc[..., 0] * (size - 1))
    yb, yf = base_frac(tc[..., 1] * (size - 1))
    out = np.zeros(tc.shape[:-1] + (lut.shape[2],))
    total = np.zeros(tc.shape[:-1])
    for i in range(4):
        wx = mitchell(xf - (i - 1))
        xi = mirror(xb - 1 + i)
        for j in range(4):
            w = wx * mitchell(yf - (j - 1))
            out += w[..., None] * lut[xi, mirror(yb - 1 + j)]
            total += w
    return out / np.where(total != 0, total, 1)[..., None]


def stage1_numpy(data: dict, out: Path, rgb: np.ndarray) -> np.ndarray:  # film_expose
    """Re-implementation from exported data only (what the Metal kernel will do)."""
    tc_lut = np.fromfile(out / data["tc_lut"]["file"], dtype="<f4").reshape(data["tc_lut"]["shape"]).astype(np.float64)
    xyz = rgb @ np.array(data["rgb_to_xyz"]).T
    b = xyz.sum(-1)
    xy = xyz[..., :2] / np.fmax(b, 1e-10)[..., None]
    tx, ty = xy[..., 0], xy[..., 1]
    tc = np.stack([np.clip((1 - tx) ** 2, 0, 1), np.clip(ty / np.fmax(1 - tx, 1e-10), 0, 1)], -1)
    raw = cubic_2d(tc_lut, tc) * np.nan_to_num(b)[..., None]
    raw *= data["exposure_scale"]
    return np.log10(np.fmax(raw, 0.0) + 1e-10)


# ----------------------------------------------------------------------------------
# Shared helpers

def interp_uniform(x: np.ndarray, axis: np.ndarray, curves: np.ndarray) -> np.ndarray:
    """Per-channel linear interpolation on a uniform axis, clamped at both ends (= fast_interp)."""
    out = np.empty_like(x)
    for c in range(3):
        out[..., c] = np.interp(x[..., c], axis[:, c] if axis.ndim == 2 else axis, curves[:, c])
    return out


def load(out: Path, entry: dict) -> np.ndarray:
    return np.fromfile(out / entry["file"], dtype="<f4").reshape(entry["shape"]).astype(np.float64)


def spectral_density_tables(channel_density, base_density, weights):
    """spektrafilm's density_to_light sets NaN transmittance to 0, so a wavelength with any
    unmeasured (NaN) channel or base density contributes no light. Equivalent NaN-free form:
    zero that wavelength's weights and replace the NaNs with 0."""
    cd, base, w = (np.array(x, dtype=float) for x in (channel_density, base_density, weights))
    missing = np.isnan(cd).any(axis=1) | np.isnan(base)
    w[missing] = 0.0
    return np.nan_to_num(cd), np.nan_to_num(base), w, int(missing.sum())


def check_uniform(axis: np.ndarray, name: str) -> dict:
    step = np.diff(axis)
    if np.ptp(step) > 1e-9 * abs(step.mean()):
        raise SystemExit(f"{name}: axis is not uniform; the GPU lookup assumes it is")
    return {"start": float(axis[0]), "step": float(step.mean()), "count": int(axis.size)}


# ----------------------------------------------------------------------------------
# Stage 2 — filming.develop: log E → film CMY density (CMY_FILM). No grain, no diffusion.

def export_film_develop(pipeline: SimulationPipeline, out: Path) -> dict:
    from spektrafilm.model.couplers import compute_density_curves_before_dir_couplers, compute_dir_couplers_matrix
    stage = pipeline._filming_stage
    film, render = stage._film, stage._film_render
    gamma = np.broadcast_to(np.asarray(render.density_curve_gamma, dtype=float), (3,))
    curves = np.asarray(film.data.density_curves)
    curves_norm = curves - np.nanmin(curves, axis=0)
    positive = film.info.type == "positive"
    couplers = render.dir_couplers
    if couplers.active:
        matrix = compute_dir_couplers_matrix(couplers) * couplers.amount
        curves_before = compute_density_curves_before_dir_couplers(curves_norm, film.data.log_exposure, matrix, positive=positive)
    else:
        matrix, curves_before = np.zeros((3, 3)), curves_norm
    return {
        "log_exposure": check_uniform(np.asarray(film.data.log_exposure), "film log_exposure"),
        "gamma": gamma.tolist(),
        "curves": write_f32(out / "film_curves.f32", curves_norm),             # N×3, after couplers
        "curves_before_couplers": write_f32(out / "film_curves_0.f32", curves_before),  # N×3
        "couplers_matrix": matrix.tolist(),                                    # row = donor layer
        "couplers_active": bool(couplers.active),
        "density_max": np.nanmax(curves_norm, axis=0).tolist(),
        "positive": positive,
    }


def film_develop_numpy(d: dict, out: Path, log_e: np.ndarray) -> np.ndarray:
    ax = d["log_exposure"]
    axis = (ax["start"] + ax["step"] * np.arange(ax["count"]))[:, None] / np.array(d["gamma"])[None, :]
    dens = interp_uniform(log_e, axis, load(out, d["curves"]))
    if not d["couplers_active"]:
        return dens
    silver = np.array(d["density_max"]) - dens if d["positive"] else dens
    log_e0 = log_e - silver @ np.array(d["couplers_matrix"])
    return interp_uniform(log_e0, axis, load(out, d["curves_before_couplers"]))


# ----------------------------------------------------------------------------------
# Stage 3 — printing.expose: film CMY → log E on the paper (LOG_E_PRINT)

def export_print_expose(pipeline: SimulationPipeline, out: Path) -> dict:
    from spektrafilm.model.illuminants import standard_illuminant
    stage = pipeline._printing_stage
    if stage._settings.use_enlarger_lut:
        raise SystemExit("use_enlarger_lut must be off for an exact export")
    if stage._enlarger.diffusion_filter.active:
        raise SystemExit("enlarger diffusion filter is spatial; not exported")
    film, paper = stage._film, stage._print
    sensitivity = np.nan_to_num(10 ** paper.data.log_sensitivity)          # Λ×3
    lamp = standard_illuminant(stage._enlarger.illuminant)
    light = stage._enlarger_service.enlarger_filtered_illuminant(lamp)     # Λ
    factor = np.asarray(stage._compute_exposure_factor_midgray(sensitivity, light)).reshape(-1)
    factor = np.broadcast_to(factor, (3,))
    # raw_c = Σλ 10^(−D(λ)) · light(λ) · sens(λ, c) · factor_c  → fold the constants into one Λ×3 table.
    weights = light[:, None] * sensitivity * factor[None, :]
    preflash = np.broadcast_to(np.asarray(stage._compute_raw_preflash(lamp, sensitivity)).reshape(-1), (3,))
    scale = stage._enlarger.print_exposure * stage._color_reference_service.black_white_printing_exposure_correction()
    cd, base, weights, missing = spectral_density_tables(film.data.channel_density, film.data.base_density, weights)
    return {
        "channel_density": write_f32(out / "film_channel_density.f32", cd),   # Λ×3
        "base_density": write_f32(out / "film_base_density.f32", base),       # Λ
        "weights": write_f32(out / "print_expose_weights.f32", weights),      # Λ×3
        "unmeasured_wavelengths": missing,
        "preflash": preflash.tolist(),
        "exposure_scale": float(scale),
    }


def export_enlarger(pipeline: SimulationPipeline, out: Path) -> dict:
    """Ingredients to rebuild the print-exposure weights on device for other filtrations
    (Develop screen's Lab drawer): lamp, dichroic filters, neutral filter settings, paper
    sensitivity and the mid-grey negative used for print-exposure normalisation."""
    from spektrafilm.model.color_filters import custom_dichroic_filters
    from spektrafilm.model.illuminants import standard_illuminant
    stage = pipeline._printing_stage
    e = stage._enlarger
    if e.preflash_exposure > 0:
        raise SystemExit("preflash not exported")
    if e.print_exposure_compensation:
        raise SystemExit("print exposure compensation not exported")
    lamp = standard_illuminant(e.illuminant)
    sensitivity = np.nan_to_num(10 ** stage._print.data.log_sensitivity)
    midgray = np.asarray(stage._enlarger_service.density_spectral_midgray).reshape(-1)
    return {
        "lamp": write_f32(out / "enlarger_lamp.f32", lamp),
        "filters": write_f32(out / "enlarger_filters.f32", custom_dichroic_filters.filters),  # Λ×3 (C, M, Y) transmittance
        "neutral_cc": [float(e.c_filter_neutral), float(e.m_filter_neutral), float(e.y_filter_neutral)],
        "paper_sensitivity": write_f32(out / "paper_sensitivity.f32", sensitivity),
        # NaN where unmeasured: those wavelengths contribute no light (density_to_light).
        "midgray_density": write_f32(out / "midgray_density.f32", midgray),
        # 1 where the film's spectral density is measured; others pass no light.
        "wavelength_mask": write_f32(out / "film_wavelength_mask.f32", (
            ~(np.isnan(np.asarray(stage._film.data.channel_density)).any(axis=1)
              | np.isnan(np.asarray(stage._film.data.base_density)))).astype(float)),
        "normalize": bool(e.normalize_print_exposure),
        "print_exposure": float(e.print_exposure),
    }


def print_weights_numpy(en: dict, pe: dict, out: Path, y_shift: float = 0, m_shift: float = 0) -> np.ndarray:
    """Rebuild print_expose weights (Λ×3) from the enlarger ingredients — what the app does."""
    c, m, y = en["neutral_cc"]
    cc = np.array([c, m + m_shift, y + y_shift])
    filters = load(out, en["filters"])
    light = load(out, en["lamp"]) * np.prod(1 - (1 - filters) * (1 - 10 ** (-cc / 100)), axis=1)
    sens = load(out, en["paper_sensitivity"])
    factor = 1.0
    if en["normalize"]:
        transmitted = np.nan_to_num(10 ** -load(out, en["midgray_density"]) * light)
        raw_mid = np.fmax(transmitted @ sens, 1e-10)
        factor = 1 / np.exp(np.mean(np.log(raw_mid)))
    return light[:, None] * sens * factor * load(out, en["wavelength_mask"])[:, None]


def print_expose_numpy(d: dict, out: Path, cmy: np.ndarray) -> np.ndarray:
    density = cmy @ load(out, d["channel_density"]).T + load(out, d["base_density"])   # …×Λ
    raw = (10.0 ** -density) @ load(out, d["weights"]) + np.array(d["preflash"])
    raw = 10 ** np.log10(np.fmax(raw, 0.0) + 1e-10)
    raw *= d["exposure_scale"]
    return np.log10(np.fmax(raw, 0.0) + 1e-10)


# ----------------------------------------------------------------------------------
# Stage 4 — printing.develop: paper log E → print CMY density (CMY_PRINT)

def export_print_develop(pipeline: SimulationPipeline, out: Path) -> dict:
    from spektrafilm.utils.morph_curves import apply_print_curves_morph
    stage = pipeline._printing_stage
    paper = stage._print
    curves = apply_print_curves_morph(paper.data.log_exposure, paper.data.density_curves_model,
                                      stage._print_render.density_curves_morph, profile_type=paper.info.type)
    return {
        "log_exposure": check_uniform(np.asarray(paper.data.log_exposure), "paper log_exposure"),
        "curves": write_f32(out / "print_curves.f32", np.asarray(curves)),    # N×3
    }


def print_develop_numpy(d: dict, out: Path, log_e: np.ndarray) -> np.ndarray:
    ax = d["log_exposure"]
    axis = ax["start"] + ax["step"] * np.arange(ax["count"])
    return interp_uniform(log_e, axis, load(out, d["curves"]))


# ----------------------------------------------------------------------------------
# Stage 5 — scanning: print CMY → output RGB (before output gamut compression)

def export_scan(pipeline: SimulationPipeline, out: Path) -> dict:
    from spektrafilm.config import STANDARD_OBSERVER_CMFS
    from spektrafilm.model.illuminants import standard_illuminant
    stage = pipeline._scanning_stage
    if stage._io.scan_film:
        raise SystemExit("direct film scan is not exported yet")
    if stage._settings.use_scanner_lut or stage._scanner.white_correction or stage._scanner.black_correction:
        raise SystemExit("scanner LUT / white-black correction not exported yet")
    if stage._print_render.glare.active:
        raise SystemExit("glare not exported yet")
    paper = stage._print
    light = standard_illuminant(paper.info.viewing_illuminant)
    cmfs = np.asarray(STANDARD_OBSERVER_CMFS[:])
    normalization = np.sum(light * cmfs[:, 1])
    weights = light[:, None] * cmfs / normalization                     # Λ×3 → XYZ
    illuminant_xy = colour.XYZ_to_xy(light @ cmfs / normalization)
    space = stage._io.output_color_space
    xyz_to_rgb = colour.XYZ_to_RGB(np.eye(3), colourspace=space, apply_cctf_encoding=False,
                                   illuminant=illuminant_xy).T          # rgb = M @ xyz
    cd, base, weights, missing = spectral_density_tables(paper.data.channel_density, paper.data.base_density, weights)
    return {
        "channel_density": write_f32(out / "print_channel_density.f32", cd),
        "base_density": write_f32(out / "print_base_density.f32", base),
        "weights": write_f32(out / "scan_weights.f32", weights),
        "unmeasured_wavelengths": missing,
        "xyz_to_rgb": xyz_to_rgb.tolist(),
        "output_space": space,
        "encoding": "sRGB transfer (Display P3)",
    }


def scan_numpy(d: dict, out: Path, cmy: np.ndarray) -> np.ndarray:
    density = cmy @ load(out, d["channel_density"]).T + load(out, d["base_density"])
    xyz = (10.0 ** -density) @ load(out, d["weights"])
    xyz = 10 ** np.log10(np.fmax(xyz, 0.0) + 1e-10)
    rgb = xyz @ np.array(d["xyz_to_rgb"]).T
    return colour.cctf_encoding(rgb, function="sRGB")


# ----------------------------------------------------------------------------------
# Spatial effects and the scan table (full render, M4.2)

EXP_GAUSSIAN_FIT_3 = [[0.1633, 0.5360], [0.6496, 1.5236], [0.1870, 2.7684]]  # fast_exponential_filter, n=3
SCAN_LUT_SIZE = 65
LAYER_TABLE_SIZE = 1024


def export_spatial(pipeline: SimulationPipeline, out: Path) -> dict:
    """Spatial-effect parameters (in µm on the film) and the per-layer density table for grain."""
    from spektrafilm.utils.fast_gaussian_filter import _EXPONENTIAL_GAUSSIAN_FITS
    if not np.allclose(_EXPONENTIAL_GAUSSIAN_FITS[3], EXP_GAUSSIAN_FIT_3):
        raise SystemExit("spektrafilm changed its exponential-filter fit; update EXP_GAUSSIAN_FIT_3")
    fs = pipeline._filming_stage
    film, render = fs._film, fs._film_render
    h, g, c = render.halation, render.grain, render.dir_couplers
    if h.boost_ev != 0:
        raise SystemExit("highlight boost not exported")
    if g.active and not g.sublayers_active:
        raise SystemExit("single-layer grain not exported")

    # Grain splits each pixel's total density among 3 sub-layers. spektrafilm interpolates the layer
    # curves against the (normalised, monotonic) total curve; resample onto an even density grid.
    curves = np.asarray(film.data.density_curves)
    total = curves - np.nanmin(curves, axis=0)                      # N×3, as passed to apply_grain
    layers = np.asarray(film.data.density_curves_layers)            # N×3(layer)×3(channel)
    positive = film.info.type == "positive"
    dmax = np.nanmax(total, axis=0)
    grid = np.linspace(0, 1, LAYER_TABLE_SIZE)
    table = np.zeros((LAYER_TABLE_SIZE, 3, 3))                      # [i, layer, channel]
    for ch in range(3):
        d = grid * dmax[ch]
        for layer in range(3):
            if positive:
                table[:, layer, ch] = np.interp(-d, -total[:, ch], layers[:, layer, ch])
            else:
                table[:, layer, ch] = np.interp(d, total[:, ch], layers[:, layer, ch])
    density_max_layers = np.nanmax(layers, axis=0)                  # [layer, channel]

    return {
        "film_format_mm": float(fs._camera.film_format_mm),
        "halation": {
            "active": bool(h.active),
            "scatter_amount": float(h.scatter_amount),
            "scatter_core_um": (np.asarray(h.scatter_core_um) * h.scatter_spatial_scale).tolist(),
            "scatter_tail_um": (np.asarray(h.scatter_tail_um) * h.scatter_spatial_scale).tolist(),
            "scatter_tail_weight": list(h.scatter_tail_weight),
            "strength": (np.asarray(h.halation_strength) * h.halation_amount).tolist(),
            "first_sigma_um": (np.asarray(h.halation_first_sigma_um) * h.halation_spatial_scale).tolist(),
            "bounces": int(h.halation_n_bounces),
            "bounce_decay": float(h.halation_bounce_decay),
            "renormalize": bool(h.halation_renormalize),
        },
        "couplers_diffusion": {
            "size_um": float(c.diffusion_size_um) if c.active else 0.0,
            "tail_um": float(c.diffusion_tail_um) if c.active else 0.0,
            "tail_weight": float(c.diffusion_tail_weight),
        },
        "exp_gaussian_fit": EXP_GAUSSIAN_FIT_3,
        "grain": {
            "active": bool(g.active),
            "particle_area_um2": float(g.particle_area_um2),
            "particle_scale": list(g.particle_scale),
            "particle_scale_layers": list(g.particle_scale_layers),
            "density_min": list(g.density_min),
            "uniformity": list(g.uniformity),
            "blur_px": float(g.blur),
            "blur_dye_clouds": float(g.blur_dye_clouds_um),
            "density_max_layers": density_max_layers.tolist(),
            "layer_table": write_f32(out / "grain_layers.f32", table),
            "layer_table_density_max": dmax.tolist(),
        },
    }


def export_scan_lut(pipeline: SimulationPipeline, out: Path) -> dict:
    """Print CMY density → linear output RGB, including output gamut compression.

    The scan stage is per-pixel and its input is bounded by the paper's density curves, so a
    table over print density is near-exact; spektrafilm does the same (`use_scanner_lut`).
    Glare is left out: at its default (0.03 % veiling light) it is below one 8-bit level."""
    stage = pipeline._scanning_stage
    paper = stage._print
    curves = np.asarray(paper.data.density_curves)
    lo, hi = np.nanmin(curves, axis=0), np.nanmax(curves, axis=0)
    axes = [np.linspace(lo[c], hi[c], SCAN_LUT_SIZE) for c in range(3)]
    b, g, r = np.meshgrid(axes[2], axes[1], axes[0], indexing="ij")   # red fastest in memory
    grid = np.stack([r, g, b], axis=-1).reshape(SCAN_LUT_SIZE, SCAN_LUT_SIZE**2, 3)
    glare = stage._print_render.glare.active
    stage._print_render.glare.active = False
    rgb = stage._density_to_rgb(grid, use_lut=False).reshape(SCAN_LUT_SIZE**3, 3)
    stage._print_render.glare.active = glare
    sigma, amount = stage._scanner.unsharp_mask
    # The scan depends only on the paper, so films printed on the same paper share one table.
    shared = write_f32(out.parent / "_shared" / f"scan_lut_{paper.info.stock}.f32", rgb)
    shared["file"] = f"../_shared/{shared['file']}"
    return {
        "table": shared,                                                # size³×3, red fastest
        "size": SCAN_LUT_SIZE,
        "density_min": lo.tolist(),
        "density_max": hi.tolist(),
        "unsharp_sigma_px": float(sigma),
        "unsharp_amount": float(amount),
        "lens_blur_px": float(stage._scanner.lens_blur),
    }


def full_fixture(film: str, paper: str, out: Path, image: Path) -> dict:
    """Full render (spatial effects on, grain and glare off, no auto-exposure) of a 1024 px image,
    on a film format shrunk so pixels are phone-sized (6 µm): the blurs are tested at real scale."""
    import OpenImageIO as oiio
    buf = oiio.ImageBuf(str(image))
    spec = buf.spec()
    scale = 1024 / max(spec.width, spec.height)
    roi = oiio.ROI(0, round(spec.width * scale), 0, round(spec.height * scale), 0, 1, 0, 3)
    rgb = oiio.ImageBufAlgo.resize(buf, roi=roi).get_pixels(oiio.FLOAT)[..., :3].astype(np.float64)
    ap1 = colour.RGB_to_RGB(rgb, "ProPhoto RGB", "ACEScg", chromatic_adaptation_transform="Bradford")
    pixel_um = 6.0
    params = init_params(film_profile=film, print_profile=paper)
    params.io.input_color_space = INPUT_SPACE
    params.io.input_cctf_decoding = False
    params.io.output_color_space = "Display P3"
    params.io.output_cctf_encoding = True
    params.camera.auto_exposure = False
    params.camera.film_format_mm = pixel_um * max(ap1.shape[:2]) / 1000
    params.film_render.grain.active = False
    params.print_render.glare.active = False
    pipeline = SimulationPipeline(digest_params(params))
    taps = {"full_input": ap1}
    for tap in ("log_e_film", "cmy_film", "rgb_out"):
        taps[f"full_{tap}"] = pipeline.process(ap1, collect=tap)
    files = {k: write_f32(out / f"fixtures/{k}.f32", v) for k, v in taps.items()}
    return {"pixel_um": pixel_um, "files": files}


def grain_fixture(film: str, paper: str, out: Path) -> dict:
    """Grain statistics on flat grey patches at 6 µm pixels: mean and RMS of film density."""
    pixel_um, side = 6.0, 192
    greys = 0.18 * 2.0 ** np.array([-4, -2, 0, 2, 4])
    image = np.concatenate([np.full((side, side, 3), g) for g in greys], axis=1)
    stats = {}
    for grain_on in (False, True):
        params = init_params(film_profile=film, print_profile=paper)
        params.io.input_color_space = INPUT_SPACE
        params.io.input_cctf_decoding = False
        params.camera.auto_exposure = False
        params.camera.film_format_mm = pixel_um * image.shape[1] / 1000
        params.film_render.grain.active = grain_on
        params.film_render.halation.active = False
        params.film_render.dir_couplers.diffusion_size_um = 0
        cmy = SimulationPipeline(digest_params(params)).process(image, collect="cmy_film")
        patches = [cmy[16:-16, i * side + 16:(i + 1) * side - 16] for i in range(len(greys))]
        stats["grain" if grain_on else "clean"] = {
            "mean": [p.reshape(-1, 3).mean(0).tolist() for p in patches],
            "rms": [p.reshape(-1, 3).std(0).tolist() for p in patches],
        }
    return {"pixel_um": pixel_um, "patch_px": side, "scene_greys": greys.tolist(), **stats}


def main(out_root: Path, film: str, paper: str, image: Path | None) -> None:
    out = out_root / film
    pipeline = build_pipeline(film, paper)
    rgb = fixture_image(image)

    stages = {
        "film_expose": export_stage1(pipeline, out),
        "film_develop": export_film_develop(pipeline, out),
        "print_expose": export_print_expose(pipeline, out),
        "print_develop": export_print_develop(pipeline, out),
        "scan": export_scan(pipeline, out),
    }
    stages["enlarger"] = export_enlarger(pipeline, out)
    if stages["film_expose"]["highlight_boost_ev"] != 0:
        raise SystemExit("highlight boost is not exported yet")
    full = build_pipeline(film, paper)  # spatial parameters come from the non-lut_mode defaults
    full_params = init_params(film_profile=film, print_profile=paper)
    full_params.io.input_color_space = INPUT_SPACE
    full_params.io.output_color_space = "Display P3"
    full_pipeline = SimulationPipeline(digest_params(full_params))
    manifest = {"film": film, "paper": paper, "input_space": "linear AP1 (ACEScg)", "stages": stages,
                "spatial": export_spatial(full_pipeline, out),
                "scan_lut": export_scan_lut(full_pipeline, out)}
    if image is not None:
        manifest["full_fixture"] = full_fixture(film, paper, out, image)
    manifest["grain_fixture"] = grain_fixture(film, paper, out)

    # Fixtures: every tap for the same input, plus the output without gamut compression
    # (the scan stage is checked against that; gamut compression is its own stage).
    taps = {"input": rgb}
    for tap in ("log_e_film", "cmy_film", "log_e_print", "cmy_print", "rgb_out"):
        taps[tap] = pipeline.process(rgb, collect=tap)
    from spektrafilm.utils.gamut_compression import OutputGamutCompressSpec
    no_compress = build_pipeline(film, paper)
    no_compress._scanning_stage._io.output_gamut_compress = OutputGamutCompressSpec(algorithm="off")
    taps["rgb_uncompressed"] = no_compress._scanning_stage.scan(taps["cmy_print"])
    manifest["fixtures"] = {k: write_f32(out / f"fixtures/{k}.f32", v) for k, v in taps.items()}
    taps = {k: load(out / "fixtures", {"file": f"{k}.f32", "shape": list(v.shape)}) for k, v in taps.items()}

    # NumPy from exported data vs the pipeline taps, each stage fed its own tap input.
    checks = [
        ("film_expose", stage1_numpy, "input", "log_e_film"),
        ("film_develop", film_develop_numpy, "log_e_film", "cmy_film"),
        ("print_expose", print_expose_numpy, "cmy_film", "log_e_print"),
        ("print_develop", print_develop_numpy, "log_e_print", "cmy_print"),
        ("scan", scan_numpy, "cmy_print", "rgb_uncompressed"),
    ]
    manifest["checks"] = {}
    rebuilt = print_weights_numpy(stages["enlarger"], stages["print_expose"], out)
    exported = load(out, stages["print_expose"]["weights"])
    rel = np.abs(rebuilt - exported).max() / np.abs(exported).max()
    manifest["checks"]["enlarger_rebuild_rel"] = float(rel)
    print(f"{film}: print weights rebuilt from enlarger ingredients  max rel error {rel:.2e}")
    for name, fn, src, dst in checks:
        err = np.abs(fn(stages[name], out, taps[src]) - taps[dst])
        manifest["checks"][name] = {"numpy_max_abs": float(err.max()), "numpy_mean_abs": float(err.mean())}
        print(f"{film}: {name:14s} NumPy vs tap  max {err.max():.2e}  mean {err.mean():.2e}")

    (out / "manifest.json").write_text(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main(Path(sys.argv[1]), sys.argv[2], sys.argv[3], Path(sys.argv[4]) if len(sys.argv) > 4 else None)
