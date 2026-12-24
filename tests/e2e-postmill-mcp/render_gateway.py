"""Isole la route claude-cloud de la vraie configuration mcp-gateway pour le banc d'essai.

Usage : render_gateway.py <config.yaml> <sortie.yaml> <hash de la cle de banc> [--strict|--atelier]
Avec --atelier (atelier.sh), seul l'amont video (atelier) reste, a son adresse du depot, et une panne est visible.
Seuls changent : la cle d'entree, l'adresse de Postmill, et avec --strict les autres amonts sont
retires et une panne de Postmill devient visible (failClosed). Listes, gardes et transformations
restent celles du depot.
"""

import sys
from pathlib import Path

import yaml

src, dst, key_hash = sys.argv[1:4]
strict = "--strict" in sys.argv
cfg = yaml.safe_load(Path(src).read_text())
listener = cfg["binds"][0]["listeners"][0]
route = next(r for r in listener["routes"] if r["name"] == "claude-cloud")
listener["routes"] = [route]
route["policies"]["apiKey"]["keys"][0]["keyHash"] = "sha256:" + key_hash
backend = route["backends"][0]["mcp"]
for target in backend["targets"]:
    if target["name"] == "postmill":
        target["mcp"]["host"] = "http://postmill:5000/api/mcp"
if "--atelier" in sys.argv:
    backend["targets"] = [t for t in backend["targets"] if t["name"] == "video"]
    backend["failureMode"] = "failClosed"
if strict:
    backend["targets"] = [t for t in backend["targets"] if t["name"] == "postmill"]
    backend["failureMode"] = "failClosed"
Path(dst).write_text(yaml.safe_dump(cfg, sort_keys=False, width=100000))
