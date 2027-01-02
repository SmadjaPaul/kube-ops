#!/usr/bin/env bash
# PLT-985 : contrat de l'alias `personal/rakazo` (DeepSeek-Flash d'abord, Claude si le quota MiniMax est epuise).
#
#   bash tests/harness/agentgateway-rakazo-route-test.sh
#
# Le contrat refuse :
#   - une cle `rakazo` qui admet un autre alias, un alias admis par une autre cle, un budget absent ;
#   - PLT-1057 : une cle `rakazo-famille` qui admet autre chose que `personal/famille`, un autre fournisseur que
#     MiniMax puis Muse en secours (PLT-1208), un autre plafond que 10 M de jetons par 24 h, ou un modele par defaut de Rakazo autre que `personal/famille` ;
#   - une cible du repli visible des clients, un ordre autre que DeepSeek-Flash puis Claude ;
#   - une bascule sur une erreur d'authentification ou une requete invalide ;
#   - une politique commune qui lit le corps des reponses : elle retiendrait le flux de toutes les cles ;
#   - sur une route MCP de Rakazo, toute cible non declaree plus bas ($mine) : la route plateforme ne sert aucun
#     service personnel, la route personnelle aucun outil de plateforme (D-2026-12-23-05) ;
#   - une route MCP inconnue : une nouvelle route s'ajoute ici apres relecture ;
#   - l'identite d'un agent de Rakazo sur la route d'un autre agent, ou d'un autre domaine.
# La bascule elle-meme s'essaie avec scripts/agentgateway-failover-drill.sh.
#
# Statique : aucun reseau, aucune ecriture dans le depot. Le dernier bloc joue les refus croises des deux cles sur
# la vraie passerelle, en local seulement (version affichee, a comparer a l image epinglee) :
#   AGENTGATEWAY_BIN=/chemin/agentgateway bash tests/harness/agentgateway-rakazo-route-test.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

gateway="k8s/applications/platform/agentgateway/resources.yaml"
mcp="${MCP_CONFIG:-k8s/applications/platform/mcp-gateway/config.yaml}"
work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-rakazo.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' "$gateway" \
  | yq -o=json '.' >"$work/config.json"
yq -o=json 'explode(.)' "$mcp" >"$work/mcp.json"

jq -rn --slurpfile config "$work/config.json" --slurpfile mcp "$work/mcp.json" '
  def check($ok; $msg): if $ok then empty else $msg end;
  # Routes of the other agents, each with its own identity. The only other routes are those of $mine, by exact name.
  ["paul-claude-code", "optio", "claude-cloud", "claude-runner", "engineering"] as $others
  # Routes of Rakazo: OAuth client and admitted upstreams. An upstream belongs to one domain only.
  | ["ha", "http://10.0.20.60:8123/api/mcp/assist"] as $ha
  | {"paul-agent": {client: "mcp-paul-agent", targets: [$ha,
       ["sf", "http://sparkyfitness-server.wellness.svc.cluster.local:3010/mcp"],
       ["pl", "http://paperless-mcp.paperless.svc.cluster.local:3000/mcp"],
       ["bookorbit", "http://bookorbit-mcp.media.svc.cluster.local:8000/mcp"],
       ["calendar", "http://calendar-mcp.mcp-gateway.svc.cluster.local:3000/mcp"],
       ["romm", "http://romm-mcp.romm.svc.cluster.local:8000/mcp"],
       ["immich", "http://immich-mcp.immich.svc.cluster.local:3000/mcp"],
       ["mail", "http://mail-mcp.mcp-gateway.svc.cluster.local:8000/mcp"],
       ["contacts", "http://contacts-mcp.mcp-gateway.svc.cluster.local:3000/mcp"],
       ["trek", "https://voyages.smadja.dev/mcp"],
       ["sure", "https://sure.smadja.dev/mcp"],
       ["grist", "https://grist.smadja.dev/api/mcp"],
       ["karakeep", "http://web.karakeep.svc.cluster.local:3000"],
       ["mealie", "https://mealie.smadja.dev"],
       ["miniflux", "http://miniflux.miniflux.svc.cluster.local:80"],
       ["web", "https://api.tavily.com"],
       ["accueil", "http://127.0.0.1:3001"], ["etat", "http://kube-prometheus-stack-prometheus.monitoring.svc:9090"]]},
     # PLT-1190: choice question on invented data, single target, its own client.
     "essai-cartes": {client: "mcp-essai-cartes", targets: [["essai", "http://essai-cartes-mcp.mcp-gateway.svc.cluster.local:3000/mcp"]]},
     # Agents of the relatives (D-2026-12-25-02): Home Assistant only.
     "maureen-agent": {client: "mcp-maureen-agent", targets: [$ha]},
     "maison-agent": {client: "mcp-maison-agent", targets: [$ha]},
     "plateforme-rakazo": {client: "mcp-plateforme-rakazo", targets: [
       ["linear", "https://mcp.linear.app/mcp/readonly"], ["linearwrite", "https://mcp.linear.app/mcp"],
       ["argo", "http://argocd-mcp.agent-observers.svc.cluster.local:3000/mcp"],
       ["github", "https://api.githubcopilot.com/mcp/"],
       ["ghactions", "https://api.githubcopilot.com/mcp/x/actions/readonly"],
       ["optio", "http://optio-api.optio.svc.cluster.local:4000/api/mcp"],
       ["rhdh", "http://rhdh-poc-developer-hub.rhdh-poc.svc.cluster.local:7007/api/mcp-actions/v1"],
       ["memoire", "http://hindsight-api.hindsight-personal.svc.cluster.local:8888/mcp/agents-homelab/"],
       ["graf", "http://grafana-mcp.agent-observers.svc.cluster.local:8000/mcp"],
       ["highwater", "http://highwater.highwater.svc.cluster.local/mcp"]]},
     "plateforme-admin-ia": {client: "mcp-plateforme-admin-ia", targets: [
       ["linear", "https://mcp.linear.app/mcp/readonly"], ["linearwrite", "https://mcp.linear.app/mcp"],
       ["argo", "http://argocd-mcp.agent-observers.svc.cluster.local:3000/mcp"],
       ["github", "https://api.githubcopilot.com/mcp/"],
       ["ghactions", "https://api.githubcopilot.com/mcp/x/actions/readonly"],
       ["optio", "http://optio-api.optio.svc.cluster.local:4000/api/mcp"],
       ["rhdh", "http://rhdh-poc-developer-hub.rhdh-poc.svc.cluster.local:7007/api/mcp-actions/v1"],
       ["memoire", "http://hindsight-api.hindsight-personal.svc.cluster.local:8888/mcp/agents-homelab/"],
       ["graf", "http://grafana-mcp.agent-observers.svc.cluster.local:8000/mcp"],
       ["highwater", "http://highwater.highwater.svc.cluster.local/mcp"],
       ["unifi", "https://10.0.20.1"]]},
     "recettes": {client: "mcp-recettes", targets: [["recettes", "https://mealie.smadja.dev"]]},
     "budget": {client: "mcp-budget", targets: [["budget", "https://sure.smadja.dev"], ["abonnements", "http://vie-courante-mcp.mcp-gateway.svc.cluster.local:3000/abonnements/mcp"], ["gain", "http://vie-courante-mcp.mcp-gateway.svc.cluster.local:3000/gain/mcp"]]},
     "cuisine": {client: "mcp-cuisine", targets: [["cuisine", "http://mealie-assistant.mealie.svc.cluster.local:8080"]]},
     "galerie": {client: "mcp-galerie", targets: [["galerie", "https://photos.smadja.dev"]]},
     "musique": {client: "mcp-musique", targets: [["musique", "https://tv.smadja.dev"]]},
     "livres": {client: "mcp-livres", targets: [["livres", "http://bookorbit-traducteur.media.svc.cluster.local:8080"]]},
     "jeux": {client: "mcp-jeux", targets: [["jeux", "https://jeux.smadja.dev"]]},
     "favoris": {client: "mcp-favoris", targets: [["favoris", "http://web.karakeep.svc.cluster.local:3000"]]},
     "tableaux": {client: "mcp-tableaux", targets: [["tableaux", "https://grist.smadja.dev"]]},
     "taches": {client: "mcp-taches", targets: [["taches", "https://tasks.smadja.dev"], ["echeances", "http://vie-courante-mcp.mcp-gateway.svc.cluster.local:3000/echeances/mcp"]]},
     "podcasts": {client: "mcp-podcasts", targets: [["podcasts", "https://podcasts.smadja.dev"]]},
     "messagerie": {client: "mcp-messagerie", targets: [["messagerie", "https://matrix.smadja.dev"]]},
     "brouillons": {client: "mcp-brouillons", targets: [["postmill", "http://postmill.postmill.svc.cluster.local/api/mcp"]]},
     "photos": {client: "mcp-photos", targets: [["photos", "https://photos.smadja.dev"]]},
     "photos-albums": {client: "mcp-photos-albums", targets: [["albums", "https://photos.smadja.dev"]]},
     # PLT-1075 (D-2026-12-22-09): Postmill drafts for the personal agent, its own client.
     "paul-agent-postmill": {client: "mcp-paul-agent-postmill", targets: [
       ["postmill", "http://postmill.postmill.svc.cluster.local/api/mcp"]]},
     # PLT-1112: folder « Agent » of the person: three reads (GET, PROPFIND) and one creation (PUT, never a replacement).
     "fichiers": {client: "mcp-fichiers", targets: [["fichiers", "http://opencloud.opencloud.svc.cluster.local"]],
       tools: ["mcp.tool.target == \"fichiers\" && mcp.tool.name in [\"list_fichiers\", \"list_sous_dossier\", \"read_fichier\"] && jwt.fichiers == true",
               "mcp.tool.target == \"fichiers\" && mcp.tool.name in [\"write_fichier\"] && jwt.fichiers == true && jwt.fichiers_ecriture == true"],
       method: "request.method == \"PUT\" ? \"PUT\" : request.path.endsWith(\"/\") ? \"PROPFIND\" : \"GET\""},
     "sante": {client: "mcp-sante", targets: [["sante", "http://sparkyfitness-server.wellness.svc.cluster.local:3010/mcp"]]},
     "voyages": {client: "mcp-voyages", targets: [["trek", "https://voyages.smadja.dev/mcp"]]},
     "fantomes": {client: "mcp-fantomes", targets: [["fantomes", "http://fantomes.fantomes.svc.cluster.local:80/mcp"]]},
     "modifier": {client: "mcp-modifier", targets: [["documents", "http://paperless-mcp.paperless.svc.cluster.local:3000/mcp"],
       ["actualites", "http://miniflux.miniflux.svc.cluster.local:80"]]},
     "famille-demandes": {client: "mcp-famille-demandes", targets: [["demandes", "https://mcp.linear.app/mcp"],
       ["accueil", "http://127.0.0.1:3001"], ["etat", "http://kube-prometheus-stack-prometheus.monitoring.svc:9090"],
       ["documents", "http://paperless-mcp.paperless.svc.cluster.local:3000/mcp"],
       ["actualites", "http://miniflux.miniflux.svc.cluster.local:80"],
       ["recettes", "http://mealie-assistant.mealie.svc.cluster.local:8080"]]}} as $mine
  | $config[0] as $c | $c.llm as $llm
  | $llm.policies.apiKey.keys as $keys
  | [$keys[] | select(.metadata.name == "rakazo")] as $rakazo
  | ([$llm.virtualModels[]? | select(.name == "personal/rakazo")][0].routing.failover.targets // []) as $targets
  | ([$llm.models[] | select(.name == "personal/rakazo-claude")][0] // {}) as $claude
  | ([$llm.models[] | select(.name == "personal/rakazo-minimax")][0] // {}) as $minimax
  | "response.code == 400 && string(response.body).matches(\"You have reached your specified (workspace )?API usage limits|credit balance is too low\")" as $spent
  | ([$c.policies[]? | select(.name.name == "rakazo-retry")][0].policy.retry // {}) as $retry
  | check(($rakazo | length) == 1 and $rakazo[0].allowedModels == ["personal/rakazo"];
      "the rakazo key must exist once and admit personal/rakazo only"),
    check(($rakazo[0].budgets | map(del(.name))) == [{limit: {unit: "Tokens", amount: 10000000},
        window: {rolling: "24h"}, onBudgetExceeded: "Block"}];
      "the rakazo key must have one blocking budget of 10,000,000 tokens per rolling 24 h"),
    check([$keys[] | select((.allowedModels // []) | any(startswith("personal/rakazo"))) | .metadata.name] == ["rakazo"];
      "personal/rakazo must be admitted by the rakazo key only"),
    check(($targets | sort_by(.priority) | map(.model)) == ["personal/rakazo-minimax", "personal/rakazo-claude"]
        and ($targets | map(.priority) | unique | length) == 2;
      "personal/rakazo must try DeepSeek-Flash (MiniMax subscription) first, then Claude"),
    check(($minimax.health.unhealthyExpression // "" | gsub("\\s+"; " ") | sub(" $"; ""))
        == "response.code == 429 || response.code == 402";
      "only 429 and 402 may evict the DeepSeek-Flash target"),
    check($claude.visibility == "internal" and $minimax.visibility == "internal"; "both targets must stay internal"),
    check($claude.provider == "anthropic" and $claude.params.apiKey == "${ANTHROPIC_UPSTREAM_API_KEY:-}";
      "the Claude target (second) must reuse the existing Anthropic credential"),
    check($minimax.params.apiKey == "$MINIMAX_API_KEY" and $minimax.params.baseUrl == "https://api.minimax.io/v1";
      "the DeepSeek-Flash target (first) must reuse the existing MiniMax credential"),
    check((($claude.health.unhealthyExpression // "") | gsub("\\s+"; " ") | sub(" $"; ""))
        == "response.code == 429 || response.code == 402 || (\($spent))";
      "only 429, 402 and the two budget messages may evict Claude"),
    check(($retry.codes | sort) == [402, 429] and ($retry | has("condition") | not)
        and $retry.precondition == "apiKey.name == \"rakazo\" || (apiKey.name == \"rakazo-famille\" && request.path == \"/v1/chat/completions\")";
      "the retry must use the codes 429 and 402 only, for the rakazo key and the chat of the rakazo-famille key only"),
    # A policy on the backend of one model is not shared: only the image backend of Postmill (PLT-1084), which
    # never streams, may read the body. llm.policies applies to every route.
    check([[$c.policies[]? | select(.target != {backend: {backend: {name: "llm:model:postmill-image", namespace: ""}}})],
        $llm.policies | tostring | select(contains("response.body"))] == [];
      "a shared policy must not read the response body: it would hold back the streams of every key"),
    check([$keys[] | select(.metadata.name == "rakazo-famille") | [.key, .allowedModels]]
        == [["$RAKAZO_FAMILLE_AGENTGATEWAY_KEY", ["personal/famille", "images/rakazo"]]];
      "the rakazo-famille key must exist once and admit personal/famille and images/rakazo only"),
    check([$keys[] | select(.metadata.name == "rakazo-famille") | .budgets[] | del(.name)]
        == [{limit: {unit: "Tokens", amount: 10000000}, window: {rolling: "24h"}, onBudgetExceeded: "Block"}];
      "the rakazo-famille key must have one blocking budget of 10,000,000 tokens per 24 h window"),
    check([$keys[] | select((.allowedModels // []) | index("personal/famille")) | .metadata.name] == ["rakazo-famille"];
      "personal/famille must be admitted by the rakazo-famille key only"),
    check([$keys[] | select((.allowedModels // ["images/rakazo"]) | any(. == "images/rakazo" or contains("*"))) | .metadata.name] == ["rakazo-famille"];
      "images/rakazo must be admitted by the rakazo-famille key only"),
    check([$c.policies[]?.policy.localRateLimit?.conditional[]? | select(.condition | contains("rakazo-famille")) | del(.condition)]
        == [{type: "requests", maxTokens: 40, tokensPerFill: 40, fillInterval: "24h"}];
      "the images of Rakazo must have one cap of 40 requests per 24 h"),
    # PLT-1208: MiniMax first; Muse Ember of OpenCode Go only when the MiniMax quota is exhausted.
    check([$llm.virtualModels[]? | select(.name == "personal/famille") | .routing.failover.targets[] | [.model, .priority]]
        == [["personal/famille-minimax", 0], ["personal/famille-muse", 1]];
      "personal/famille must try DeepSeek-Flash first, then Muse, and nothing else"),
    check([$llm.models[] | select(.name == "personal/famille-minimax" or .name == "personal/famille-muse")
           | [.visibility, .params.baseUrl, .params.model, .params.apiKey]]
        == [["internal", "https://api.minimax.io/v1", "DeepSeek-Flash", "$MINIMAX_API_KEY"],
            ["internal", "https://opencode.ai/inference/go/openai/v1", "muse-ember-1.1", "${OPENCODE_GO_API_KEY:-}"]];
      "the targets of personal/famille must be internal: MiniMax DeepSeek-Flash, then Muse Ember 1.1 (not a Contributor model)"),
    check((([$llm.models[] | select(.name == "personal/famille-minimax") | .health.unhealthyExpression] | first // "")
        | gsub("\\s+"; " ") | sub(" $"; "")) == "response.code == 429 || response.code == 402";
      "only 429 and 402 may send a family request to Muse"),
    check($mcp[0] | has("mcp") | not; "MCP targets must be declared on a named route"),
    ( $mcp[0] | .. | objects | select(has("backends")) | . as $r | .name as $route
    | if ($others | index($route)) != null then
        select(tostring | test("mcp-paul-agent|rakazo"; "i"))
        | "the MCP route \($route) must not admit the identity of a Rakazo agent"
      elif ($mine | has($route)) then
        check($r.policies.mcpAuthentication.audiences == [$mine[$route].client];
          "the MCP route \($route) must admit the client \($mine[$route].client) only"),
        check(($mine[$route] | has("tools") | not) or ($r.policies | .mcpAuthentication.mode == "strict"
            and [.mcpAuthorization.rules[].allow] == ([$mine[$route].tools] | flatten))
            and [$r.backends[].mcp.targets[].policies.transformations.request.set[":method"]] == [$mine[$route].method];
          "the MCP route \($route) must keep its declared tools and methods"),
        ( .backends[] | if .mcp.targets then .mcp.targets[] else . end
        | [.name, (.mcp.host // .openapi.host)] as $target
        | select($mine[$route].targets | index([$target]) == null)
        | "the MCP route \($route) serves \(.name // "another backend"): not declared for this route" )
      else "the MCP route \($route) is unknown: declare it in this test" end )
' >"$work/errors.txt"

if [[ -s "$work/errors.txt" ]]; then
  echo "agentgateway personal/rakazo contract: FAIL" >&2
  sed 's/^/  - /' "$work/errors.txt" >&2
  exit 1
fi
# Le modele par defaut est celui de la cle `rakazo-famille` ; la seule connexion privee ouverte est la passerelle.
jq -e '.data | .PI_DEFAULT_MODEL == "personal/famille" and .RAKAZO_LOCAL_MODELS == "personal/famille" and .RAKAZO_LOCAL_VISION_MODELS == "personal/famille"
    and .RAKAZO_OPENAI_COMPAT_PRIVATE_HOSTS == "agentgateway.agentgateway.svc.cluster.local"' \
  <(yq -o=json '.' k8s/applications/ai/rakazo/configmap.yaml) >/dev/null \
  || { echo "agentgateway personal/famille default: FAIL: Rakazo default model must be personal/famille with image input, private model host the gateway only" >&2; exit 1; }
echo "agentgateway personal/rakazo contract: PASS (DeepSeek-Flash then Claude, rakazo key only, quota and budget errors only)"

# Les deux cles sur la vraie passerelle : configuration livree, fournisseurs factices, cles jetables.
pinned="$(sed -nE 's#.*image: cr\.agentgateway\.dev/agentgateway:v([0-9.]+)@.*#\1#p' "$gateway")"
bin="${AGENTGATEWAY_BIN:-}"
if [[ ! -x "$bin" ]]; then
  echo "RAKAZO_KEY_GUARD=NOT_TESTED (agentgateway v$pinned attendu dans AGENTGATEWAY_BIN)"
  exit 0
fi
[[ "$bin" == /* ]] || bin="$PWD/$bin"
version="$("$bin" --version | jq -r .version)"
AGW_BIN="$bin" AGW_WORK="$work" AGW_VERSIONS="binary=$version pinned=$pinned" python3 - <<'PY'
import json, os, secrets, socket, subprocess, sys, threading, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
work, binary = os.environ["AGW_WORK"], os.environ["AGW_BIN"]

class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))))
        if "/chat/completions" in self.path:
            answer = {"id": "c1", "object": "chat.completion", "created": 1, "model": body["model"], "choices": [
                {"index": 0, "message": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}
        else:
            answer = {"id": "m1", "type": "message", "role": "assistant", "model": body["model"],
                "content": [{"type": "text", "text": "ok"}], "stop_reason": "end_turn", "stop_sequence": None,
                "usage": {"input_tokens": 1, "output_tokens": 1}}
        data = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=fake.serve_forever, daemon=True).start()
held = [socket.create_server(("127.0.0.1", 0)) for _ in range(4)]
llm, admin, stats, ready = (s.getsockname()[1] for s in held)
for s in held: s.close()
config = json.load(open(f"{work}/config.json"))
config["config"].update(adminAddr=f"127.0.0.1:{admin}", statsAddr=f"127.0.0.1:{stats}",
                        readinessAddr=f"127.0.0.1:{ready}")
for gw in config["gateways"].values(): gw.update(port=llm, bindAddress="127.0.0.1")
config.pop("frontendPolicies", None)
run = secrets.token_hex(16)
for key in config["llm"]["policies"]["apiKey"]["keys"]: key["key"] = f"{run}-{key['metadata']['name']}"
for model in config["llm"]["models"]:
    suffix = "" if model["provider"] == "anthropic" else "/v1"
    model["params"].update(apiKey="test", baseUrl=f"http://127.0.0.1:{fake.server_port}{suffix}")
json.dump(config, open(f"{work}/gateway.yaml", "w"))

def ask(name, alias):
    request = urllib.request.Request(f"http://127.0.0.1:{llm}/v1/chat/completions",
        json.dumps({"model": alias, "messages": [{"role": "user", "content": "hi"}]}).encode(),
        {"authorization": f"Bearer {run}-{name}", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=20) as response: return response.status
    except urllib.error.HTTPError as error:
        return error.code

errors = []
with open(f"{work}/gateway.log", "w") as log:
    gateway = subprocess.Popen([binary, "-f", "gateway.yaml"], cwd=work, stdout=log, stderr=log)
    try:
        for _ in range(100):
            try: urllib.request.urlopen(f"http://127.0.0.1:{ready}", timeout=1); break
            except urllib.error.HTTPError: break
            except OSError: time.sleep(0.1)
        for name, alias, allowed in (("rakazo-famille", "personal/famille", True), ("rakazo", "personal/rakazo", True),
                                     ("rakazo-famille", "personal/rakazo", False),
                                     ("rakazo", "images/rakazo", False),
                                     ("rakazo-famille", "personal/rakazo-claude", False),
                                     ("rakazo-famille", "personal/rakazo-minimax", False),
                                     ("rakazo-famille", "personal/famille-minimax", False),
                                     ("rakazo-famille", "personal/famille-muse", False),
                                     ("rakazo", "personal/famille", False)):
            status = ask(name, alias)
            # A refused alias answers 4xx; a 5xx or a success would not be a refusal.
            if (status != 200) if allowed else not 400 <= status < 500:
                errors.append(f"{name} on {alias}: status {status}, expected {'200' if allowed else 'a refusal'}")
    finally:
        gateway.terminate(); gateway.wait(timeout=20); fake.shutdown()
if errors:
    print("RAKAZO_KEY_GUARD=FAIL " + "; ".join(errors), file=sys.stderr)
    sys.exit(1)
print(f"RAKAZO_KEY_GUARD=PASS {os.environ['AGW_VERSIONS']}")
PY
