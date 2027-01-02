#!/usr/bin/env bash
# Une graine lue en variable d'environnement doit redémarrer la passerelle quand elle arrive après elle. Reloader ignore
# les créations : le Secret est donc créé d'abord (générateur local), puis le store y fusionne la graine (une mise à jour).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import glob, re, yaml
base = "k8s/applications/platform/mcp-gateway"
kust = yaml.safe_load(open(f"{base}/kustomization.yaml"))
docs = [d for r in kust["resources"] if r.endswith(".yaml") for d in yaml.safe_load_all(open(f"{base}/{r}")) if d]  # hors dossiers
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
    target = [d for d in docs if d["kind"] == "ExternalSecret" and d["spec"]["target"]["name"] == secret_name]
    source = [d for d in target if "secretStoreRef" in d["spec"]]
    slot = [d for d in target if "secretStoreRef" not in d["spec"]]
    assert len(source) == 1 and len(slot) == 1, f"{name}: un emplacement et un ExternalSecret lu dans le store"
    assert source[0]["spec"]["target"]["creationPolicy"] == "Merge", f"{name}: creationPolicy Merge"
    assert [k["secretKey"] for k in source[0]["spec"]["data"]] == [ref["key"]], f"{name}: clé de la graine"
    # L'emplacement ne dépend d'aucun autre namespace et ne se rejoue jamais (CreatedOnce + Orphan).
    assert slot[0]["spec"]["refreshPolicy"] == "CreatedOnce" and slot[0]["spec"]["target"]["creationPolicy"] == "Orphan"
    ref_generator = slot[0]["spec"]["dataFrom"][0]["sourceRef"]["generatorRef"]
    generator = [d for d in docs if d["kind"] == "Password" and d["metadata"]["name"] == ref_generator["name"]]
    assert len(generator) == 1 and ref["key"] not in generator[0]["spec"]["secretKeys"], f"{name}: générateur local"
    assert wave(generator[0]) < wave(slot[0]) < wave(source[0]) < wave(deployment), f"{name}: ordre des vagues"
assert not [d for d in docs if d["kind"] == "Secret"], "aucun Secret dans Git"
externals = [d for d in docs if d["kind"] == "ExternalSecret"]
# Un emplacement (Orphan) remplace toutes les clés de sa cible : jamais un Secret déjà en production.
legacy = {f"mcp-gateway-{n}-assistant" for n in ("paperless", "miniflux")}
assert not legacy & {d["spec"]["target"]["name"] for d in externals if "secretStoreRef" not in d["spec"]}
assert not legacy & {s["name"] for s in seeds.values()}
# Les Secrets en production ne sont ni supprimés ni réécrits : leurs ExternalSecrets restent tels quels.
assert legacy == {d["metadata"]["name"] for d in externals
                  if d["metadata"]["name"] in legacy and d["spec"]["target"] == {"name": d["metadata"]["name"], "creationPolicy": "Owner"}}
print(f"MCP_GATEWAY_SEED_ARRIVAL=PASS graines={len(seeds)}")
PY
