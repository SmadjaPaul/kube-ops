#!/usr/bin/env bash
# PLT-1075 : contrat de la route HTTPS interne de la passerelle LLM (llm.smadja.dev).
#
#   bash tests/harness/agentgateway-llm-route-test.sh
#
# Refuse : une autre Gateway que `internal` ; un autre nom ou un chemin hors de la liste ; un autre
# port que 4000 ; une cle qui n'est plus stricte ; une cle `postmill` avec un autre alias ou sans
# budget ; une entree reseau depuis la Gateway sur un autre port que 4000 ; Postmill sans sortie
# vers ce pod (Cilium juge aussi le pod servi derriere la VIP).
# Statique : aucun reseau, aucune ecriture, aucun port.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import sys, yaml
app = "k8s/applications/platform/agentgateway"
errors = []
def docs(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]
route = docs(f"{app}/http-route.yaml")
resources = docs(f"{app}/resources.yaml")
if len(route) != 1 or route[0]["kind"] != "HTTPRoute":
    errors.append("une seule HTTPRoute attendue")
spec = route[0]["spec"]
if spec["parentRefs"] != [{"name": "internal", "namespace": "gateway"}] or spec["hostnames"] != ["llm.smadja.dev"]:
    errors.append("route : Gateway interne et llm.smadja.dev seulement")
matches = [(m["path"]["type"], m["path"]["value"], m.get("method")) for r in spec["rules"] for m in r["matches"]]
if matches != [("Exact", "/v1/models", "GET"), ("Exact", "/v1/chat/completions", "POST"), ("Exact", "/v1/responses", "POST"),
               ("Exact", "/v1/images/generations", "POST")]:
    errors.append(f"route : chemins differents de la liste revue : {matches}")
if any(set(r) - {"matches", "timeouts", "backendRefs"} or r["backendRefs"] != [{"name": "agentgateway", "port": 4000}]
       for r in spec["rules"]):
    errors.append("route : backend agentgateway:4000 seulement, sans filtre")
service = next(d for d in resources if d["kind"] == "Service")
if [p["port"] for p in service["spec"]["ports"]] != [4000]:
    errors.append("Service : le port 4000 seulement (les statistiques ne sortent pas)")
config = yaml.safe_load(next(d for d in resources if d["kind"] == "ConfigMap")["data"]["config.yaml"])
auth = config["llm"]["policies"]["apiKey"]
if auth["mode"] != "strict":
    errors.append("llm : apiKey strict exige, la route y aboutit")
key = [k for k in auth["keys"] if k["metadata"]["name"] == "postmill"]
if len(key) != 1 or key[0]["key"] != "$POSTMILL_AGENTGATEWAY_KEY" \
        or key[0]["allowedModels"] != ["text/fast", "text/strong", "chatgpt-image-latest"] \
        or key[0]["budgets"] != [{"name": "postmill-daily-tokens", "limit": {"unit": "Tokens", "amount": 2000000},
                                  "window": {"rolling": "24h"}, "onBudgetExceeded": "Block"}]:
    errors.append("cle postmill : text/fast, text/strong et chatgpt-image-latest, 2000000 jetons par 24 h, Block")
# PLT-1084 : images. Le modele est a la cle postmill seule, sur un seul chemin, et la reecriture de la reponse
# reste sur son backend : sur la route commune, lire le corps retient tous les flux de texte.
if any("chatgpt-image-latest" in k.get("allowedModels", ["chatgpt-image-latest"]) for k in auth["keys"] if k is not key[0]):
    errors.append("chatgpt-image-latest : la cle postmill seule (aucune cle sans liste)")
image = next((m for m in config["llm"]["models"] if m["name"] == "chatgpt-image-latest"), {})
if image.get("authorization") != {"rules": [{"require": 'request.path == "/v1/images/generations"'}]} \
        or image.get("transformation") != {"model": '"MiniMax-H3-Image"'}:
    errors.append("modele image : /v1/images/generations seulement, renomme en MiniMax-H3-Image")
if "transformations" in config["llm"]["policies"]:
    errors.append("llm.policies.transformations : retient les flux de tous les modeles")
shapers = [p for p in config.get("policies", []) if "transformations" in p["policy"]]
backend = {"backend": {"backend": {"name": "llm:model:" + str(image.get("id")), "namespace": ""}}}
if [p["target"] for p in shapers] != [backend]:
    errors.append("transformation de reponse : sur le backend du modele image seulement")
# PLT-1084 : MiniMax-M3 mettait sa reflexion dans content et Postmill la publiait. Desactivee pour sa cle seule.
strong = next(m for m in config["llm"]["models"] if m["name"] == "text/strong")
if strong.get("finalTransformation") != {"thinking": 'apiKey.name == "postmill" ? {"type": "disabled"} : llmRequest.thinking'}:
    errors.append("text/strong : reflexion desactivee pour la cle postmill seule, les autres requetes inchangees")
policy = next(d for d in resources if d["kind"] == "CiliumNetworkPolicy")
entities = [r for r in policy["spec"]["ingress"] if "fromEntities" in r]
if entities != [{"fromEntities": ["ingress"], "toPorts": [{"ports": [{"port": "4000", "protocol": "TCP"}]}]}]:
    errors.append("reseau : depuis la Gateway, le port 4000 seulement")
client = next(d for d in docs("k8s/applications/catalog/postmill/networkpolicy.yaml") if d["metadata"]["name"] == "postmill-app")
gateway = {"k8s:io.kubernetes.pod.namespace": "agentgateway", "app": "agentgateway"}
exits = [r["toPorts"] for r in client["spec"]["egress"] if {"matchLabels": gateway} in r.get("toEndpoints", [])]
if exits != [[{"ports": [{"protocol": "TCP", "port": "4000"}]}]]:
    errors.append("reseau : Postmill doit sortir vers le pod agentgateway, port 4000 seulement")
if errors:
    print("agentgateway llm route contract: FAIL\n" + "\n".join(errors))
    sys.exit(1)
print("agentgateway llm route contract: PASS (internal only, strict key, 4 paths, image model on its own path)")
PY
