#!/usr/bin/env bash
# Une graine lue en variable d'environnement doit redémarrer la passerelle quand elle arrive après elle. Reloader ignore
# les créations : le Secret est donc déclaré vide, avant son ExternalSecret, qui y fusionne la valeur (une mise à jour).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import glob, re, yaml
base = "k8s/applications/platform/mcp-gateway"
kust = yaml.safe_load(open(f"{base}/kustomization.yaml"))
docs = [d for r in kust["resources"] for d in yaml.safe_load_all(open(f"{base}/{r}")) if d]
deployment = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "mcp-gateway")
reloaded = deployment["metadata"]["annotations"]["secret.reloader.stakater.com/reload"].split(",")
env = [e for c in deployment["spec"]["template"]["spec"]["containers"] for e in c.get("env", [])]
seeds = {e["name"]: e["valueFrom"]["secretKeyRef"] for e in env if re.fullmatch(r"\w+_ASSISTANT_SEED", e["name"])}
assert len(seeds) >= 3, seeds
wave = lambda d: int(d["metadata"].get("annotations", {}).get("argocd.argoproj.io/sync-wave", "0"))
for name, ref in seeds.items():
    secret_name = ref["name"]
    assert ref.get("optional") is True, f"{name}: une graine absente ne doit fermer que son application"
    assert secret_name in reloaded, f"{name}: absent de l'annotation Reloader"
    source = [d for d in docs if d["kind"] == "ExternalSecret" and d["spec"]["target"]["name"] == secret_name]
    empty = [d for d in docs if d["kind"] == "Secret" and d["metadata"]["name"] == secret_name]
    assert len(source) == 1 and len(empty) == 1, f"{name}: un ExternalSecret et un Secret déclaré"
    assert source[0]["spec"]["target"]["creationPolicy"] == "Merge", f"{name}: creationPolicy Merge"
    assert "data" not in empty[0] and "stringData" not in empty[0], f"{name}: aucune valeur dans Git"
    assert wave(empty[0]) < wave(source[0]) < wave(deployment), f"{name}: ordre des vagues"
print(f"MCP_GATEWAY_SEED_ARRIVAL=PASS graines={len(seeds)}")
PY
