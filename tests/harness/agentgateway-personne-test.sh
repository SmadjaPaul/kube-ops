#!/usr/bin/env bash
# PLT-1115 : une cle par personne, un quota commun a ses services, sur la VRAIE passerelle (image du Deployment,
# configuration livree, faux MiniMax local, cles jetables). Aucun appel a MiniMax. CI : job `contrats`.
# Statique : la declaration (cles `owner: personne`) et tout ce qui en depend concordent. En marche : depassement
# bloque pour cette personne seule, compteur garde apres un redemarrage et un changement de niveau, images, mesure
# par personne, revocation. Temoin : deux cles differentes ne partagent PAS un budget de meme nom.
#   bash tests/harness/agentgateway-personne-test.sh   (GATEWAY_RESOURCES=<copie modifiee> pour une mutation)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
command -v docker >/dev/null 2>&1 || { echo "PERSONNE_GUARD=FAIL docker absent" >&2; exit 1; }
mkdir -p "$HOME/.cache/kube-ops" # sous $HOME : Colima ne monte pas le repertoire temporaire du systeme
work="$(mktemp -d "$HOME/.cache/kube-ops/personne.XXXXXX")"
name="personne-$(basename "$work" | cut -d. -f2)"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

GATEWAY_RESOURCES="${GATEWAY_RESOURCES:-k8s/applications/platform/agentgateway/resources.yaml}" \
  WORK="$work" NAME="$name" python3 - <<'PY'
import copy, json, os, platform, re, secrets, socket, subprocess, sys, threading, time, urllib.error, urllib.request, yaml
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

work, name, source = os.environ["WORK"], os.environ["NAME"], os.environ["GATEWAY_RESOURCES"]
app = "k8s/applications/platform/agentgateway"
docs = lambda path: [d for d in yaml.safe_load_all(open(path)) if d]
resources = docs(source)
pod = next(d for d in resources if d["kind"] == "Deployment")["spec"]["template"]["spec"]["containers"][0]
image = pod["image"]
delivered = yaml.safe_load(next(d for d in resources if d["kind"] == "ConfigMap")["data"]["config.yaml"])
errors = []


def check(ok, message):
    if not ok:
        errors.append(message)


# --- La declaration : ces cles. Le reste doit les suivre, dans les deux sens.
keys = delivered["llm"]["policies"]["apiKey"]["keys"]
persons = [k for k in keys if k["metadata"].get("owner") == "personne"]
ids = [k["metadata"]["name"] for k in persons]
levels = {int(v) for v in re.search(r"# niveaux-jetons: (.*)", open(source).read()).group(1).replace("=", " ").split()[1::2]}
check(ids and len(set(ids)) == len(ids), "au moins une personne, sans doublon")
check(max(levels) < 2000000, "un niveau atteint le plafond de la cle postmill")
check([k["metadata"]["name"] for k in keys if k["metadata"].get("owner") == "postmill"] == ["postmill"],
      "owner postmill : la cle postmill seule")
env = lambda i: f"IA_{i.upper().replace('-', '_')}_KEY"
for key in persons:
    i = key["metadata"]["name"]
    amount = key["budgets"][0]["limit"]["amount"]
    check(re.fullmatch(r"p-[0-9a-f]{12}", i) and set(key["metadata"]) == {"name", "owner"}, f"{i} : identifiant neutre seulement")
    # Dans le texte livre, guillemets compris : sans eux, un Secret absent donne `null` et la passerelle ne demarre pas.
    check(f'- key: "${{{env(i)}:-}}"\n' in open(source).read(), f"{i} : reference de cle, entre guillemets et vide par defaut")
    check(key["allowedModels"] == ["text/fast", "text/strong", "chatgpt-image-latest"], f"{i} : modeles permis")
    check(key["budgets"] == [{"name": "personne-daily-tokens", "limit": {"unit": "Tokens", "amount": amount},
                              "window": {"rolling": "24h"}, "onBudgetExceeded": "Block"}] and amount in levels,
          f"{i} : un budget Block de 24 h, au montant d'un niveau")
generated = docs(f"{app}/personnes-keys.yaml")
named = lambda kind, prefix: sorted(d["metadata"]["name"].removeprefix(prefix) for d in generated
                                    if d["kind"] == kind and d["metadata"]["name"].startswith(prefix))
own = "llm-postmill--"
rbac = next(d for d in docs(f"{app}/eso-k8s-reader-rbac.yaml") if d["kind"] == "Role")["rules"][0]["resourceNames"]
mounted = [e["secretRef"] for e in pod["envFrom"] if e["secretRef"]["name"].startswith(own + "p-")]
postmill = next(d for d in docs("k8s/applications/catalog/postmill/externalsecret.yaml")
                if d["metadata"]["name"] == "postmill-llm-personnes")["spec"]["data"]
for what, found in {
        "generateur": named("Password", own), "source": named("ExternalSecret", own),
        "envFrom": sorted(m["name"].removeprefix(own) for m in mounted),
        "droit de lecture": sorted(n.removeprefix(own) for n in rbac if n.startswith(own + "p-")),
        "ExternalSecret de Postmill": sorted(d["secretKey"] for d in postmill)}.items():
    check(found == sorted(ids), f"{what} : {found} au lieu de {sorted(ids)}")
check(all(m.get("optional") is True for m in mounted), "envFrom : le Secret d'une personne bloque la passerelle")
for d in generated:
    i, spec = d["metadata"]["name"].split("--")[1], d["spec"]
    if d["kind"] == "ExternalSecret":
        check(list(spec["target"]["template"]["data"]) == [env(i)] and spec["refreshPolicy"] == "CreatedOnce"
              and spec["dataFrom"][0]["sourceRef"]["generatorRef"]["name"] == own + i, f"{i} : cle generee une seule fois")
for d in postmill:
    check(d["remoteRef"] == {"key": own + d["secretKey"], "property": env(d["secretKey"])}, f"{d['secretKey']} : cle d'une autre personne")
if errors:
    sys.exit("PERSONNE_GUARD=FAIL " + "; ".join(errors))

# --- En marche. Chaque reponse compte 60 jetons.
LINUX = platform.system() == "Linux"
calls = []


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        calls.append(body)
        if self.path.endswith("/images/generations"):
            answer = {"created": 1, "data": [{"b64_json": "/9j/4AAQ"}]}
        elif self.path.endswith("/messages"):
            answer = {"id": "m1", "type": "message", "role": "assistant", "model": body["model"], "stop_reason": "end_turn",
                      "content": [{"type": "text", "text": "ok"}], "usage": {"input_tokens": 50, "output_tokens": 10}}
        else:
            answer = {"id": "c1", "created": 1, "model": body["model"], "object": "chat.completion",
                      "choices": [{"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": "ok"}}],
                      "usage": {"prompt_tokens": 50, "completion_tokens": 10, "total_tokens": 60}}
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(answer).encode())


def free_port():
    with socket.create_server(("127.0.0.1", 0)) as s:
        return s.getsockname()[1]


fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=fake.serve_forever, daemon=True).start()
upstream = "127.0.0.1" if LINUX else "host.docker.internal"
run = secrets.token_hex(16)
person, other = ids[0], "p-000000000000"
os.mkdir(f"{work}/data")


def start(limit, without=(), images=20, absent=False):
    """(Re)demarre la passerelle sur la meme base. `limit` : plafond des personnes, dans cette copie de test.
    `absent` : les cles des personnes gardent leur reference livree, et leur variable n'existe pas."""
    subprocess.run(["docker", "stop", "-t", "10", name], capture_output=True)
    subprocess.run(["docker", "rm", "-f", name], capture_output=True)
    config = copy.deepcopy(delivered)
    llm, admin, stats, ready = (free_port() for _ in range(4))
    address = "127.0.0.1" if LINUX else "0.0.0.0"
    config["config"].update(adminAddr=f"127.0.0.1:{admin}", statsAddr=f"{address}:{stats}", readinessAddr=f"{address}:{ready}")
    for gateway in config["gateways"].values():
        gateway.update(port=llm, bindAddress=address)
    config.pop("frontendPolicies", None)
    entries = config["llm"]["policies"]["apiKey"]["keys"]
    # Une seconde personne, et une seconde cle de la premiere (meme nom, meme nom de budget) : le temoin.
    model = next(k for k in entries if k["metadata"]["name"] == person)
    entries += [dict(copy.deepcopy(model), metadata={"name": other, "owner": "personne"}), copy.deepcopy(model)]
    for key in entries:
        if not (absent and key["metadata"]["owner"] == "personne"):
            key["key"] = f"{run}-{key['metadata']['name']}"
        if key["metadata"]["owner"] == "personne":
            key["budgets"][0]["limit"]["amount"] = limit
    if absent:  # deux personnes sans Secret, deux variables differentes ; la seconde cle n'a pas de sens ici
        entries.pop()
        entries[-1]["key"] = entries[-1]["key"].replace(env(person), env(other))
    else:
        entries[-1]["key"] = f"{run}-seconde-cle"
    config["llm"]["policies"]["apiKey"]["keys"] = [k for k in entries if k["metadata"]["name"] not in without]
    for m in config["llm"]["models"]:
        suffix = "" if m["provider"] == "anthropic" else "/v1"
        m["params"].update(apiKey="test", baseUrl=f"http://{upstream}:{fake.server_port}{suffix}")
    for policy in config["policies"]:
        for rule in policy["policy"].get("localRateLimit", {}).get("conditional", []):
            if "personne" in rule["condition"]:
                rule.update(maxTokens=images, tokensPerFill=images)
    with open(f"{work}/gateway.yaml", "w") as out:
        # YAML et guillemets, comme la livraison : en JSON, la passerelle refuse la reference vide au demarrage.
        out.write(re.sub(r"key: (\$\{\w+:-\})", r'key: "\1"', yaml.safe_dump(config)))
    network = ["--network", "host"] if LINUX else [a for p in (llm, stats, ready) for a in ("-p", f"127.0.0.1:{p}:{p}")]
    subprocess.run(["docker", "run", "-d", "--name", name, "--user", f"{os.getuid()}:{os.getgid()}", *network,
                    "-v", f"{work}:/work", "-w", "/work/data", image, "-f", "/work/gateway.yaml"],
                   check=True, stdout=subprocess.DEVNULL, timeout=300)
    for _ in range(100):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{ready}/healthz/ready", timeout=1)
            return llm, stats
        except OSError:
            time.sleep(0.2)
    sys.exit("PERSONNE_GUARD=FAIL la passerelle ne demarre pas : "
             + subprocess.run(["docker", "logs", "--tail", "15", name], capture_output=True, text=True).stderr)


def post(port, key, path="/v1/chat/completions", model="text/fast", header=None, **body):
    body = body or {"messages": [{"role": "user", "content": "hi"}]}
    request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", json.dumps({"model": model, **body}).encode(),
                                     {**({"authorization": f"Bearer {run}-{key}"} if header is None else header),
                                      "content-type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            response.read()
            status = response.status
    except urllib.error.HTTPError as error:
        status = error.code
    time.sleep(0.2)  # le compteur est debite apres la reponse
    return status


def picture(port, key, **extra):
    return post(port, key, "/v1/images/generations", "chatgpt-image-latest", prompt="x", size="1024x1024", **extra)


def others_work(port, when, absent=()):
    got = {k: post(port, k, model=m) for k, m in
           {"postmill": "text/fast", "rakazo-famille": "personal/famille", "rakazo": "personal/rakazo", other: "text/fast"}.items() if k not in absent}
    check(set(got.values()) == {200}, f"{when} : les autres cles sont touchees {got}")


left = 86400 - time.time() % 86400  # fenetre fixe, calee sur minuit UTC : ne pas la traverser
time.sleep(left + 2 if left < 180 else 0)
try:
    port, stats = start(100)
    got = [post(port, person) for _ in range(3)]
    check(got == [200, 200, 429], f"depassement : plafond de la personne {got}")
    before = len(calls)
    got = [post(port, person, model="text/strong"), picture(port, person)]
    check(got == [429, 429] and len(calls) == before, f"depassement : un autre modele ou une image passe encore {got}")
    others_work(port, "depassement")
    # Temoin : si cette ligne change avec une version de la passerelle, revoir la conception (une cle par personne).
    check(post(port, "seconde-cle") == 200, "temoin : deux cles partagent maintenant un budget de meme nom")
    metrics = urllib.request.urlopen(f"http://127.0.0.1:{stats}/metrics", timeout=5).read().decode()
    check(any("token_usage_sum" in l and f'api_key="{person}"' in l for l in metrics.splitlines()),
          "mesure : aucun jeton sous l'etiquette de la personne")
    port, _ = start(100)
    check(post(port, person) == 429, "redemarrage : le compteur est perdu")
    # Changement de niveau : la consommation du jour est gardee (120 jetons), le nouveau plafond s'applique.
    port, _ = start(170)
    got = [post(port, person), post(port, person)]
    check(got == [200, 429], f"changement de niveau : consommation perdue ou plafond ignore {got}")
    others_work(port, "changement de niveau")
    # Images : plafond propre a chaque personne ; reflexion hors de `content`.
    port, _ = start(100000, images=2)
    check(picture(port, person, n=2) == 403, "image : une demande de deux images passe")
    got = [picture(port, person) for _ in range(2)]  # le refus ci-dessus en a consomme une
    check(got == [200, 429], f"images : plafond de la personne {got}")
    got = [picture(port, k) for k in (other, "postmill")]
    check(got == [200, 200], f"images : le plafond d'une personne bloque les autres {got}")
    check(post(port, person) == 200, "images : le plafond bloque le texte")
    post(port, person, model="text/strong")
    check(calls[-1].get("reasoning_split") is True, "text/strong : reflexion dans `content`")
    # Revocation : la cle retiree est inconnue, les autres marchent.
    port, _ = start(100000, without=(person,))
    before = len(calls)
    got = [post(port, person), picture(port, person)]
    check(got == [401, 401] and len(calls) == before, f"revocation : la cle repond encore {got}")
    others_work(port, "revocation")
    # Secret absent (redemarrage avant sa copie) : la passerelle demarre, et une cle vide n'ouvre rien.
    port, _ = start(100000, absent=True)
    before = len(calls)
    got = [post(port, person)] + [post(port, None, header=h) for h in (
        {"authorization": "Bearer "}, {"authorization": "Bearer"}, {"authorization": ""}, {"x-api-key": ""}, {})]
    check(set(got) == {401} and len(calls) == before, f"Secret absent : une cle vide ou inconnue passe {got}")
    others_work(port, "Secret absent", absent=(other,))
finally:
    fake.shutdown()
if errors:
    sys.exit("PERSONNE_GUARD=FAIL " + "; ".join(errors))
print(f"PERSONNE_GUARD=PASS personnes={len(ids)} image={image}")
PY
