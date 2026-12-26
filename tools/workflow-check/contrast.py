"""Check opaque UI token pairs in both themes. Image overlays need separate visual tests."""
import json
from pathlib import Path
import re

root = Path(__file__).resolve().parents[2]
design = (root / "App/Design/Emulsion.swift").read_text()
palette = json.loads((root / "Emulsion/tokens.json").read_text())["color"]["tokens"]
colors = {token["name"]: token["value"] for token in palette}


def luminance(hex_color):
    def linear(channel):
        v = int(channel, 16) / 255
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4

    channels = [linear(hex_color[i:i + 2]) for i in (1, 3, 5)]
    return sum(c * w for c, w in zip(channels, (0.2126, 0.7152, 0.0722)))


pairs = [
    ("amber-ink", "amber-soft", 4.5),
    ("amber-ink", "surface", 4.5),
    ("amber", "bg", 4.5),
    ("on-amber", "amber", 4.5),
    ("danger", "bg", 4.5),
]
for surface in ("bg", "surface", "surface-raised"):
    pairs.extend([("ink", surface, 4.5), ("ink-muted", surface, 4.5), ("line-strong", surface, 3)])

for token in {name for a, b, _ in pairs for name in (a, b)}:
    swift = re.sub(r"-(\w)", lambda m: m.group(1).upper(), token)
    values = ", ".join(colors[token][theme].replace("#", "0x") for theme in ("dark", "light"))
    if f"let {swift} = color({values})" not in design:
        raise SystemExit(f"Check Swift and JSON values for {token}")

for theme in ("dark", "light"):
    for fg, bg, minimum in pairs:
        low, high = sorted(luminance(colors[name][theme]) for name in (fg, bg))
        ratio = (high + 0.05) / (low + 0.05)
        if ratio < minimum:
            raise SystemExit(f"{theme} {fg} on {bg} {ratio:.2f} below {minimum}")
    print(f"{theme} passed {len(pairs)} opaque contrast pairs")
