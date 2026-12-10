"""Merge tools/catalogue/curation.json (feel groups, taglines, W/C/G scales, chip names) into
App/Resources/Stocks/catalogue.json. Fails if any stock is missing curation.
Usage: python3 apply_curation.py [catalogue.json]"""
import json
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
catalogue_path = Path(sys.argv[1]) if len(sys.argv) > 1 else here.parent.parent / "App/Resources/Stocks/catalogue.json"
curation = json.loads((here / "curation.json").read_text())
catalogue = json.loads(catalogue_path.read_text())
missing = [s["id"] for s in catalogue["stocks"] if s["id"] not in curation["stocks"]]
extra = sorted(set(curation["stocks"]) - {s["id"] for s in catalogue["stocks"]})
if missing:
    raise SystemExit(f"no curation for: {missing}")
for stock in catalogue["stocks"]:
    c = curation["stocks"][stock["id"]]
    stock["group"] = c["group"]
    stock["tagline"] = c["tagline"]
    stock["scales"] = {"warmth": c["w"], "contrast": c["c"], "grain": c["g"]}
    if "short" in c:
        stock["chipName"] = c["short"]
catalogue["groups"] = curation["groups"]
catalogue_path.write_text(json.dumps(catalogue, indent=1))
counts = {g: sum(s["group"] == g for s in catalogue["stocks"]) for g in curation["groups"]}
print(f"curated {len(catalogue['stocks'])} stocks: {counts}" + (f"; unused curation: {extra}" if extra else ""))
