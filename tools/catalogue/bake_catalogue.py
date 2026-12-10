"""Bake the film shelf: every shootable Negs film → viewfinder + capture LUTs + catalogue.json.

For each film profile in Negs' data/profiles (excluding print stocks):
  <id>.vf.flut   33³  Display P3 in  → Display P3 out   (live viewfinder)
  <id>.cap.flut  49³  ACEScct in     → Display P3 out   (full render on capture)
Negs films are printed on their `target_print`; slide (reversal) films are scanned directly.

.flut format: raw-deflate (zlib wbits −15) of
  "FLUT" | u32 size | u32 channels=3 | u32 dtype=1 (float16) | size³×3 float16, red fastest.
49³ capture is within ΔE00 0.09 (mean) of 65³ on a real photo; see the session notes.

Usage: python3 bake_catalogue.py NEGS_DIR OUT_DIR
  NEGS_DIR needs target/release/spektrafilm built with m0/patches/negs-export-lut-acescct.patch
"""
import json
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

import numpy as np

VIEWFINDER_SIZE = 33
CAPTURE_SIZE = 49

# Print stocks: they are the paper, not something you load in a camera.
PRINT_STOCKS = {"kodak_2383", "kodak_2393", "kodak_2302", "fujifilm_eterna_cp_3513di",
                "fujifilm_eterna_cp_3514di", "fujifilm_eterna_cp_3521xd", "fujifilm_eterna_cp_3523xd"}
# Negative films without a target_print in their profile.
PAPER_OVERRIDES = {"kodak_doublex": "kodak_2302"}  # B&W cine negative → B&W print film

DEFAULT_BAG = ["kodak_portra_400", "kodak_ektar_100", "kodak_gold_200", "kodak_vision3_500t", "ilford_hp5_plus"]


def shelf_group(info: dict, flags: list[str]) -> str:
    """Technical grouping for now; the roadmap's by-feel groups need hand curation."""
    if flags:
        return "Experimental"
    if info.get("channel_model") == "bw":
        return "Black & white"
    if info.get("type") == "positive":
        return "Slide"
    if info.get("use") == "cine":
        return "Cinema"
    return "Colour negative"


def read_cube(path: Path) -> tuple[int, np.ndarray]:
    size, rows = 0, []
    for line in path.read_text().splitlines():
        parts = line.split()
        if not parts or parts[0].startswith("#"):
            continue
        if parts[0] == "LUT_3D_SIZE":
            size = int(parts[1])
        elif len(parts) == 3 and parts[0][0] in "0123456789-.":
            rows.append([float(p) for p in parts])
    table = np.asarray(rows, dtype=np.float32)
    assert table.shape == (size**3, 3), (path, table.shape)
    return size, table


def write_flut(path: Path, size: int, table: np.ndarray) -> int:
    raw = b"FLUT" + struct.pack("<III", size, 3, 1) + table.astype("<f2").tobytes()
    packer = zlib.compressobj(9, zlib.DEFLATED, -15)
    data = packer.compress(raw) + packer.flush()
    path.write_bytes(data)
    return len(data)


def export(negs: Path, film: str, paper: str | None, size: int, lut_in: str, out: Path, scan_film: bool) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        cube = Path(tmp) / "lut.cube"
        cmd = [str(negs / "target/release/spektrafilm"), "export-lut", "--film", film, "--size", str(size),
               "--input", lut_in, "--output-space", "displayp3", "-o", str(cube), "--data-dir", "data"]
        if scan_film:
            params = Path(tmp) / "params.json"
            params.write_text(json.dumps({"io": {"scan_film": True}}))
            cmd += ["--params", str(params)]
        elif paper:
            cmd += ["--paper", paper]
        result = subprocess.run(cmd, cwd=negs, capture_output=True, text=True)
        if result.returncode != 0:
            raise RuntimeError(f"{film}: {result.stderr.strip().splitlines()[-1:]}")
        write_flut(out, *read_cube(cube))


def main(negs: Path, out_dir: Path) -> None:
    lut_dir = out_dir / "LUTs"
    lut_dir.mkdir(parents=True, exist_ok=True)
    stocks, total = [], 0
    for path in sorted((negs / "data/profiles").glob("*.json")):
        profile = json.loads(path.read_text())
        info, meta = profile.get("info", {}), profile.get("metadata") or {}
        stock = info.get("stock")
        if info.get("support") != "film" or stock in PRINT_STOCKS:
            continue
        flags = [k for k in ("approximate", "experimental", "creative") if meta.get(k)]
        scan_film = info.get("type") == "positive"
        paper = None if scan_film else (info.get("target_print") or PAPER_OVERRIDES.get(stock))
        if not scan_film and not paper:
            print(f"skip {stock}: no paper")
            continue
        for suffix, size, lut_in in (("vf", VIEWFINDER_SIZE, "displayp3"), ("cap", CAPTURE_SIZE, "acescct")):
            target = lut_dir / f"{stock}.{suffix}.flut"
            export(negs, stock, paper, size, lut_in, target, scan_film)
            total += target.stat().st_size
        licence = meta.get("license", "")
        stocks.append({
            "id": stock,
            "name": info.get("name", stock),
            "group": shelf_group(info, flags),
            "type": info.get("type"),
            "use": info.get("use"),
            "channel": info.get("channel_model", "color"),
            "paper": paper,
            "scanFilm": scan_film,
            "flags": flags,
            "source": "Fotufilm (MUAStudio) via Negs" if "otufilm" in licence.lower() else "spektrafilm / Negs",
        })
        print(f"{stock:36s} {stocks[-1]['group']:16s} {paper or 'scanned'}")
    catalogue = {"version": 1, "engine": "Negs (spektrafilm-rs)", "viewfinderSize": VIEWFINDER_SIZE,
                 "captureSize": CAPTURE_SIZE, "defaultBag": DEFAULT_BAG, "stocks": stocks}
    (out_dir / "catalogue.json").write_text(json.dumps(catalogue, indent=1))
    print(f"{len(stocks)} stocks, {total / 1e6:.1f} MB of LUTs")
    # Feel groups, taglines, W/C/G scales and chip names (Emulsion design).
    import subprocess as sp
    sp.run([sys.executable, str(Path(__file__).with_name("apply_curation.py")), str(out_dir / "catalogue.json")], check=True)


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
