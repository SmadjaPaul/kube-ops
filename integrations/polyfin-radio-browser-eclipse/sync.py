#!/usr/bin/env python3
"""Génère k8s/applications/media/polyfin-radio/configmap.yaml depuis server.mjs et main.mjs."""
import pathlib

here = pathlib.Path(__file__).resolve().parent
out = here.parents[1] / "k8s/applications/media/polyfin-radio/configmap.yaml"

def block(name, text):
    body = "".join(("    " + l if l.strip() else "") + "\n" for l in text.rstrip("\n").split("\n"))
    return f"  {name}: |\n{body}"

doc = (
    "# Généré par integrations/polyfin-radio-browser-eclipse/sync.py : ne pas modifier à la main.\n"
    "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: polyfin-radio-code\n  namespace: media\n"
    "  labels:\n    app.kubernetes.io/name: polyfin-radio\ndata:\n"
    + block("server.mjs", (here / "server.mjs").read_text())
    + block("main.mjs", (here / "main.mjs").read_text())
)
out.write_text(doc)
print(out)
