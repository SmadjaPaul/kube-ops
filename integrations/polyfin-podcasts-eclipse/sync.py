#!/usr/bin/env python3
"""Génère k8s/applications/media/polyfin-podcasts/configmap.yaml depuis server.mjs et shows.json."""
import json, pathlib, sys

here = pathlib.Path(__file__).resolve().parent
out = here.parents[1] / "k8s/applications/media/polyfin-podcasts/configmap.yaml"

def block(name, text):
    body = "".join(("    " + l if l.strip() else "") + "\n" for l in text.rstrip("\n").split("\n"))
    return f"  {name}: |\n{body}"

json.loads((here / "shows.json").read_text())
doc = (
    "# Généré par integrations/polyfin-podcasts-eclipse/sync.py : ne pas modifier à la main.\n"
    "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: polyfin-podcasts-code\n  namespace: media\n"
    "  labels:\n    app.kubernetes.io/name: polyfin-podcasts\ndata:\n"
    + block("server.mjs", (here / "server.mjs").read_text())
    + block("main.mjs", (here / "main.mjs").read_text())
    + block("shows.json", (here / "shows.json").read_text())
)
out.write_text(doc)
print(out)
