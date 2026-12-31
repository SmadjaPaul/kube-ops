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
# PLT-1084 : images. Le modele est a la cle postmill et aux cles des personnes (PLT-1115), sur un seul chemin, et la reecriture de la reponse
# reste sur son backend : sur la route commune, lire le corps retient tous les flux de texte.
if any(m == "chatgpt-image-latest" or "*" in m
       for k in auth["keys"] if k is not key[0] and k["metadata"].get("owner") != "personne" for m in k.get("allowedModels", ["*"])):
    errors.append("chatgpt-image-latest : la cle postmill et les personnes seulement (aucune cle sans liste, aucun joker)")
image = next((m for m in config["llm"]["models"] if m["name"] == "chatgpt-image-latest"), {})
rule = " ".join(str(r.get("require")) for r in image.get("authorization", {}).get("rules", []))
# Chaque borne de cout est une clause de la regle : la retirer fait echouer le test.
for clause, what in [
    ('apiKey.owner in ["postmill", "personne"] &&', "cle postmill ou cle d'une personne"),
    ('request.path == "/v1/images/generations" &&', "chemin de generation"),
    ('json(request.body).all(k, k in ["model", "prompt", "n", "size", "response_format", "user"]) &&', "liste fermee de champs (stream refuse)"),
    ('(!has(json(request.body).n) || json(request.body).n == 1) &&', "une image"),
    ('has(json(request.body).size) &&', "taille obligatoire"),
    ('json(request.body).size in ["1024x1024", "1536x1024", "1024x1536"]', "trois tailles"),
]:
    if clause not in rule:
        errors.append("modele image, regle d'admission : " + what)
if "||" in rule.replace('(!has(json(request.body).n) || json(request.body).n == 1)', ""):
    errors.append("modele image : aucune autre alternative dans la regle d'admission")
# La route image (CEL, ciblage du backend, ordre des regles) n'est prouvee que sur cette image de passerelle. La
# changer demande de rejouer ces essais, puis de mettre cette valeur a jour.
proven = "cr.agentgateway.dev/agentgateway:v1.7.0@sha256:60216aafb03d37f94e952ff3d51d2f630a65b10ecaebdc0a864882f92610c45b"
deployed = [c["image"] for d in resources if d["kind"] == "Deployment" and d["metadata"]["name"] == "agentgateway"
            for c in d["spec"]["template"]["spec"]["containers"]]
if deployed != [proven]:
    errors.append("image de la passerelle changee : rejouer les essais de la route image (PLT-1084) sur %s" % deployed)
body = " ".join(p["policy"]["transformations"]["response"]["body"] for p in config.get("policies", [])
                if "response" in p["policy"].get("transformations", {}))
for magic, mime in [("/9j/", "jpeg"), ("iVBOR", "png"), ("UklGR", "webp")]:
    if 'd.b64_json.startsWith("%s") ? d.merge({"b64_json": "data:image/%s;base64,"' % (magic, mime) not in body:
        errors.append("reponse image : le type %s vient du debut du base64" % mime)
limits = [p for p in config.get("policies", []) if "localRateLimit" in p["policy"]]
if [p["policy"]["localRateLimit"] for p in limits] != [{"conditional": [{
        "condition": 'request.path == "/v1/images/generations" && apiKey.name == "postmill"',
        "type": "requests", "maxTokens": 100, "tokensPerFill": 100, "fillInterval": "24h"}, {
        "condition": 'request.path == "/v1/images/generations" && apiKey.owner == "personne"', "key": "apiKey.name",
        "type": "requests", "maxTokens": 20, "tokensPerFill": 20, "fillInterval": "24h"}, {
        "condition": 'request.path in ["/v1/images/generations", "/v1/images/edits"] && apiKey.name == "rakazo-famille"',
        "type": "requests", "maxTokens": 40, "tokensPerFill": 40, "fillInterval": "24h"}]}]:
    errors.append("images : 100 requetes par 24 h pour la cle postmill, 20 pour chaque personne, 40 pour Rakazo")
if len(image.get("authorization", {}).get("rules", [])) != 1 \
        or image.get("transformation") != {"model": '"MiniMax-H3-Image"', "response_format": '"b64_json"'}:
    errors.append("modele image : /v1/images/generations seulement, renomme en MiniMax-H3-Image, reponse en base64")
if "transformations" in config["llm"]["policies"]:
    errors.append("llm.policies.transformations : retient les flux de tous les modeles")
shapers = [p for p in config.get("policies", []) if "transformations" in p["policy"]]
backend = {"backend": {"backend": {"name": "llm:model:" + str(image.get("id")), "namespace": ""}}}
if [p["target"] for p in shapers] != [backend]:
    errors.append("transformation de reponse : sur le backend du modele image seulement")
# PLT-1084 : le modele mettait sa reflexion dans content et Postmill la publiait. Separee pour sa cle seule, sans
# desactiver la reflexion : la regle reste valable si le modele derriere text/strong change.
strong = next(m for m in config["llm"]["models"] if m["name"] == "text/strong")
if strong.get("finalTransformation") != {"reasoning_split": 'apiKey.owner in ["postmill", "personne"] ? true : llmRequest.reasoning_split'}:
    errors.append("text/strong : reflexion hors de content pour la cle postmill et les personnes, les autres requetes inchangees")
research = next(m for m in config["llm"]["models"] if m["name"] == "text/research")
if research.get("finalTransformation") != {"reasoning_split": "true"}:
    errors.append("text/research : reflexion hors de content")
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
