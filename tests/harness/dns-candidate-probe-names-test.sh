#!/usr/bin/env bash
# PLT-149: offline contract for selecting the generated candidate hostname set
# in the read-only runtime parity probe and retaining Hermes from the root
# Application. No DNS, cluster, or network access.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 -I - "$repo_root/scripts/plt149/check_resolver_nodata.py" <<'PY'
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import tempfile

spec = importlib.util.spec_from_file_location("check_resolver_nodata", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

def load(contents):
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as handle:
        handle.write(contents)
        path = handle.name
    try:
        return module.names_from_candidate(path)
    finally:
        os.unlink(path)

valid = """schemaVersion: 1
privateHostnames:
- auth.smadja.dev
- media.smadja.dev
publicExceptions:
- hostname: smadja.dev
- hostname: tv.smadja.dev
"""
assert load(valid) == ["auth.smadja.dev", "media.smadja.dev"]
current = module.names_from_candidate(module.CANDIDATE)
assert len(current) == 37
assert current == sorted(current)
assert "hermes-engineering.smadja.dev" in current

repo = Path(sys.argv[1]).resolve().parents[2]
root_manifest = repo / "k8s/bootstrap/argocd-root/hermes-engineering-application.yaml"
root_kustomization = (repo / "k8s/bootstrap/argocd-root/kustomization.yaml").read_text()
assert re.search(r"(?m)^\s*-\s+hermes-engineering-application\.yaml\s*$", root_kustomization)
app = json.loads(root_manifest.read_text())
assert app["metadata"]["name"] == "hermes-engineering"
routes = [r for r in app["spec"]["source"]["helm"]["valuesObject"]["extraResources"]
          if r.get("kind") == "HTTPRoute"
          and "hermes-engineering.smadja.dev" in r.get("spec", {}).get("hostnames", [])]
assert len(routes) == 1
assert any(p.get("name") == "internal" and p.get("namespace") == "gateway"
           for p in routes[0]["spec"].get("parentRefs", []))

for invalid in (
    "schemaVersion: 1\npublicExceptions: []\n",
    "privateHostnames:\n- media.smadja.dev\n- media.smadja.dev\n",
    "privateHostnames:\n- smadja.dev\n",
    "privateHostnames:\n- tv.smadja.dev\n",
    "privateHostnames:\n- *.smadja.dev\n",
):
    try:
        load(invalid)
    except SystemExit:
        continue
    raise AssertionError("invalid candidate hostname list was accepted")

print("DNS_CANDIDATE_PROBE_NAMES_TEST=PASS")
PY
