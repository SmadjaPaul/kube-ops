#!/usr/bin/env bash
# PLT-959 : Karakeep ne resume qu'a la demande, par la passerelle, avec un plafond.
#
#   bash tests/harness/karakeep-llm-contract-test.sh
#
# Refuse : resume, etiquetage ou indexation automatiques ; un autre point d'acces que la passerelle ;
# un identifiant avec un autre alias ou sans budget bloquant ; une sortie ou une entree reseau absente ;
# un secretKeyRef `optional` ; une sortie trop courte pour un modele qui raisonne.
# Statique : aucun reseau, aucune ecriture, aucun port.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import sys, yaml
def docs(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]
errors = []
sts = next(d for d in docs("k8s/applications/ai/karakeep/web-statefulset.yaml") if d["kind"] == "StatefulSet")
container = sts["spec"]["template"]["spec"]["containers"][0]
env = {e["name"]: e.get("value") for e in container["env"]}
ref = next((e.get("valueFrom", {}).get("secretKeyRef") for e in container["env"] if e["name"] == "OPENAI_API_KEY"), None)
if ref != {"name": "karakeep-llm", "key": "OPENAI_API_KEY"}:
    errors.append("karakeep : OPENAI_API_KEY doit venir du Secret karakeep-llm, sans optional")
if int(env.get("INFERENCE_MAX_OUTPUT_TOKENS") or 0) < 8192:
    errors.append("karakeep : INFERENCE_MAX_OUTPUT_TOKENS d'au moins 8192 (le raisonnement compte dans la sortie)")
for name in ("INFERENCE_ENABLE_AUTO_SUMMARIZATION", "INFERENCE_ENABLE_AUTO_TAGGING", "EMBEDDING_ENABLE_AUTO_INDEXING"):
    if env.get(name) != "false":
        errors.append(f"karakeep : {name} doit valoir false")
if env.get("OPENAI_BASE_URL") != "http://agentgateway.agentgateway.svc.cluster.local:4000/v1":
    errors.append("karakeep : OPENAI_BASE_URL doit viser la passerelle")
resources = docs("k8s/applications/platform/agentgateway/resources.yaml")
config = yaml.safe_load(next(d for d in resources if d["kind"] == "ConfigMap")["data"]["config.yaml"])
key = [k for k in config["llm"]["policies"]["apiKey"]["keys"] if k["metadata"]["name"] == "karakeep"]
if len(key) != 1 or key[0]["allowedModels"] != ["text/fast"] or env.get("INFERENCE_TEXT_MODEL") != "text/fast" \
        or key[0]["budgets"] != [{"name": "karakeep-daily-tokens", "limit": {"unit": "Tokens", "amount": 200000},
                                  "window": {"rolling": "24h"}, "onBudgetExceeded": "Block"}]:
    errors.append("identifiant karakeep : text/fast seulement, 200000 jetons par 24 h, Block")
ports = [{"ports": [{"port": "4000", "protocol": "TCP"}]}]
policy = next(d for d in resources if d["kind"] == "CiliumNetworkPolicy")
source = {"k8s:io.kubernetes.pod.namespace": "karakeep", "app": "karakeep-web"}
if [r["toPorts"] for r in policy["spec"]["ingress"] if {"matchLabels": source} in r.get("fromEndpoints", [])] != [ports]:
    errors.append("reseau : la passerelle doit admettre karakeep-web sur 4000")
client = docs("k8s/infrastructure/network/policies/applications/ai/karakeep/allow-karakeep-access.yaml")[0]
target = {"k8s:io.kubernetes.pod.namespace": "agentgateway", "app": "agentgateway"}
if [r["toPorts"] for r in client["spec"]["egress"] if {"matchLabels": target} in r.get("toEndpoints", [])] != [ports]:
    errors.append("reseau : karakeep-web doit sortir vers la passerelle sur 4000")
if errors:
    print("karakeep llm contract: FAIL\n" + "\n".join(errors))
    sys.exit(1)
print("karakeep llm contract: PASS (on demand only, gateway, 200000 tokens per 24 h)")
PY
