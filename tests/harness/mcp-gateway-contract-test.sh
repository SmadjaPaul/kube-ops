#!/usr/bin/env bash
# PLT-769 : contrat de la passerelle MCP des agents.
#
#   bash tests/harness/mcp-gateway-contract-test.sh
#
# Refuse : une route sans authentification stricte ; une liste d'outils ou une garde differente
# de celles ecrites ici ; une sortie reseau heritee ; une audience partagee entre profils ;
# un profil sans client Authentik lie au seul groupe de son proprietaire ; une route
# publique ; une image sans digest ; un secret litteral.
# Statique : aucun reseau, aucune ecriture, aucun port.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import re, sys, yaml

class Loader(yaml.SafeLoader):
    pass
Loader.add_multi_constructor("!", lambda l, s, n: (
    l.construct_sequence(n) if isinstance(n, yaml.SequenceNode) else l.construct_scalar(n)))

app = "k8s/applications/platform/mcp-gateway"
config = yaml.safe_load(open(f"{app}/config.yaml"))
blueprint = yaml.load(open("k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml"), Loader)
errors = []
# Exact allowlists: widening a right must change this file too, in the same review.
READ = {"ha": {"homeassistant__GetLiveContext", "llm__GetDateTime", "todo__get_items", "media_player__search_media"}}
WRITE = {"ha": {"intent__HassTurnOn", "intent__HassTurnOff", "light__HassLightSet",
                "todo__HassListAddItem", "todo__HassListCompleteItem",
                "media_player__HassMediaPause", "media_player__HassMediaUnpause",
                "media_player__HassMediaNext", "media_player__HassMediaPrevious",
                "media_player__HassSetVolume", "media_player__HassSetVolumeRelative",
                "media_player__HassMediaPlayerMute", "media_player__HassMediaPlayerUnmute",
                "vacuum__HassVacuumStart", "vacuum__HassVacuumReturnToBase", "vacuum__HassVacuumCleanArea",
                "script__maison_musique_jouer", "script__maison_musique_pause",
                "script__maison_musique_reprendre", "script__maison_musique_transferer",
                "script__maison_musique_volume"}}
PLAIN = r'''r"^[^\[\]{}(),:/\\]{1,200}$"'''
GUARDRAILS = [" ".join(g.split()) for g in (
    """(mcp.params.name.endsWith("intent__HassTurnOn") ||
      mcp.params.name.endsWith("intent__HassTurnOff")) &&
      !(has(mcp.params.arguments) && has(mcp.params.arguments.domain) &&
      size(mcp.params.arguments.domain) > 0 &&
      mcp.params.arguments.domain.all(d, d in ["light", "fan", "media_player"]))""",
    """mcp.params.name.endsWith("script__maison_musique_jouer") &&
      !(has(mcp.params.arguments) && has(mcp.params.arguments.recherche) &&
      mcp.params.arguments.recherche.matches(PLAIN))""",
    """mcp.params.name.endsWith("media_player__search_media") &&
      has(mcp.params.arguments) && (has(mcp.params.arguments.within_media_content_id) ||
      (has(mcp.params.arguments.search_query) &&
      !mcp.params.arguments.search_query.matches(PLAIN)))""",
    """mcp.params.name.contains("script__maison_musique_") &&
      !(has(mcp.params.arguments) && has(mcp.params.arguments.enceinte) &&
      mcp.params.arguments.enceinte.matches("^media_player[.][a-z0-9_]+$") &&
      (!has(mcp.params.arguments.source) || mcp.params.arguments.source == "" ||
      mcp.params.arguments.source.matches("^media_player[.][a-z0-9_]+$")))""")]
GUARDRAILS = [g.replace("PLAIN", PLAIN) for g in GUARDRAILS]
RULE = re.compile(r'^mcp\.tool\.target == "([a-z]+)" && mcp\.tool\.name in \[\s*((?:"[A-Za-z0-9_]+",?\s*)+)\]$')
REDIRECTS = {"mcp-paul-claude-code": "http://localhost:8456/callback", "mcp-paul-hermes": "http://127.0.0.1:8457/callback"}

if set(config) != {"config", "frontendPolicies", "binds"}:
    errors.append("section de configuration non controlee")
routes = [r for b in config["binds"] for l in b["listeners"] for r in l["routes"]]
audiences = []
for route in routes:
    name, pol = route["name"], route["policies"]
    auth = pol.get("mcpAuthentication") or {}
    if auth.get("mode") != "strict":
        errors.append(f"{name}: authentification stricte absente")
    aud = auth.get("audiences") or []
    if aud != [f"mcp-{name}"] or auth.get("clientId") != f"mcp-{name}" \
            or auth.get("issuer") != f"https://auth.smadja.dev/application/o/mcp-{name}/":
        errors.append(f"{name}: audience, client ou issuer ne designent pas le profil")
    audiences += aud
    rules = (pol.get("mcpAuthorization") or {}).get("rules") or []
    allowed = {}
    for rule in rules:
        match = RULE.match(" ".join(rule.get("allow", "").split()))
        if set(rule) != {"allow"} or not match:
            errors.append(f"{name}: seule la forme allow cible && liste d'outils est admise")
            continue
        allowed.setdefault(match[1], set()).update(re.findall(r'"([A-Za-z0-9_]+)"', match[2]))
    if allowed != {t: READ[t] | WRITE[t] for t in READ}:
        errors.append(f"{name}: liste d'outils differente de la liste revue")
    processors = (pol.get("mcpGuardrails") or {}).get("processors") or []
    if [" ".join(g.get("condition", "").split()) for g in processors] != GUARDRAILS \
            or any(g.get("kind") != "expression" or g.get("methods") != {"tools/call": "request"} or not g.get("reject")
                   for g in processors):
        errors.append(f"{name}: garde sur les arguments absente ou modifiee")
    for target in (t for be in route["backends"] for t in be["mcp"]["targets"]):
        value = target.get("policies", {}).get("backendAuth", {}).get("key", {}).get("value")
        if not isinstance(value, dict) or set(value) != {"file"}:
            errors.append(f"{name}: credential amont non lu d'un fichier ({target['name']})")
if len(audiences) != len(set(audiences)):
    errors.append("audience partagee entre profils")

entries = blueprint["entries"]
for route in routes:
    client = f"mcp-{route['name']}"
    providers = [e for e in entries if e["model"].endswith("oauth2provider") and e["attrs"].get("client_id") == client]
    apps = [e for e in entries if e["model"] == "authentik_core.application" and e["identifiers"].get("slug") == client]
    if len(providers) != 1 or len(apps) != 1:
        errors.append(f"{client}: provider ou application Authentik absent")
        continue
    attrs = providers[0]["attrs"]
    if attrs.get("client_type") != "public" or attrs.get("access_token_validity") != "minutes=5":
        errors.append(f"{client}: client public et jeton de 5 minutes exiges")
    if attrs.get("redirect_uris") != [{"matching_mode": "strict", "url": REDIRECTS.get(client)}]:
        errors.append(f"{client}: redirection differente de la boucle locale revue")
    if set(attrs.get("grant_types") or []) - {"authorization_code", "refresh_token"}:
        errors.append(f"{client}: grant non admis")
    bindings = [e for e in entries if e["model"].endswith("policybinding") and e["identifiers"]["target"] == apps[0]["id"]]
    if len(bindings) != 1 or bindings[0]["identifiers"].get("group") != "mcp_owner_paul":
        errors.append(f"{client}: lie au seul groupe du proprietaire")

def load(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]

http_route = load(f"{app}/http-route.yaml")
parents = [(p.get("name"), p.get("namespace")) for d in http_route for p in d["spec"]["parentRefs"]]
if parents != [("internal", "gateway")]:
    errors.append("la route doit rester sur la seule gateway interne")
if not re.search(r"image: \S+@sha256:[0-9a-f]{64}", open(f"{app}/deployment.yaml").read()):
    errors.append("image sans digest")

clusterwide = load("k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml")[0]
excluded = [v for e in clusterwide["spec"]["endpointSelector"]["matchExpressions"]
            if e["key"] == "k8s:io.kubernetes.pod.namespace" and e["operator"] == "NotIn" for v in e["values"]]
if "mcp-gateway" not in excluded:
    errors.append("la passerelle herite de la sortie clusterwide 10.0.0.0/8")

role = [d for d in load("k8s/applications/automation/hassio/eso-k8s-reader-rbac.yaml") if d["kind"] == "Role"]
if [r.get("resourceNames") for d in role for r in d["rules"]] != [["eso-k8s-sentinel-none", "ha-mcp-token"]]:
    errors.append("le lecteur Home Assistant doit nommer le seul jeton agent")
for error in errors:
    print(f"FAIL {error}", file=sys.stderr)
print("MCP_GATEWAY_CONTRACT=" + ("FAIL" if errors else f"PASS routes={len(routes)}"))
sys.exit(1 if errors else 0)
PY
