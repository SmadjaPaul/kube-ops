#!/usr/bin/env bash
# PLT-1084 : la route image de Postmill sur la VRAIE passerelle, à l'image lue dans le Deployment (version et
# digest), avec la configuration livrée, un faux MiniMax local et des clés jetables. Aucun appel à MiniMax.
# Prouve sur cette image : admission CEL du modèle image, réécriture sur le seul backend image (flux texte non
# retenu), type du data: selon le base64, plafond de requêtes, alias transmis en amont, et `reasoning_split` sur
# text/strong pour la seule clé postmill. Les clés des personnes (PLT-1115) : agentgateway-personne-test.sh. Docker ou l'image
# absents = échec, jamais un saut. CI : job `contrats` (scripts/check-contrats-ci.sh).
#   bash tests/harness/agentgateway-image-route-test.sh   (GATEWAY_RESOURCES=<copie modifiée> pour une mutation)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
command -v docker >/dev/null 2>&1 || { echo "IMAGE_ROUTE_GUARD=FAIL docker absent" >&2; exit 1; }
# Sous $HOME : sur macOS, Docker (Colima) ne monte pas le répertoire temporaire du système.
mkdir -p "$HOME/.cache/kube-ops"
work="$(mktemp -d "$HOME/.cache/kube-ops/image-route.XXXXXX")"
name="image-route-$(basename "$work" | cut -d. -f2)"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

GATEWAY_RESOURCES="${GATEWAY_RESOURCES:-k8s/applications/platform/agentgateway/resources.yaml}" \
  WORK="$work" NAME="$name" python3 - <<'PY'
import copy, json, os, platform, secrets, socket, subprocess, sys, threading, time, urllib.error, urllib.request, yaml
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

work, name = os.environ["WORK"], os.environ["NAME"]
resources = [d for d in yaml.safe_load_all(open(os.environ["GATEWAY_RESOURCES"])) if d]
image = next(d for d in resources if d["kind"] == "Deployment")["spec"]["template"]["spec"]["containers"][0]["image"]
delivered = yaml.safe_load(next(d for d in resources if d["kind"] == "ConfigMap"
                                and d["metadata"]["name"] == "agentgateway-config")["data"]["config.yaml"])
LINUX = platform.system() == "Linux"
JPEG, PNG, WEBP, GIF = "/9j/4AAQSkZJRg", "iVBORw0KGgoAAAA", "UklGRiQAAABXRUJQ", "R0lGODlhAQAB"
calls, paths, first_chunk_read, held = [], [], threading.Event(), []


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def reply(self, content_type, data):
        self.send_response(200)
        self.send_header("content-type", content_type)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        calls.append(body)
        paths.append(self.path)
        if self.path.endswith(("/images/generations", "/images/edits")):
            return self.reply("application/json", json.dumps({"created": 1, "data": [{"b64_json": body["prompt"]}]}).encode())
        answer = {"id": "c1", "created": 1, "model": body["model"]}
        if not body.get("stream"):
            # `data` : ce que la réécriture d'image toucherait si elle s'appliquait à un modèle texte.
            return self.reply("application/json", json.dumps(dict(answer, object="chat.completion", data=[{"b64_json": JPEG}],
                choices=[{"index": 0, "finish_reason": "stop", "message": {"role": "assistant",
                    "content": ("" if body.get("reasoning_split") is True else "<think>x</think>") + "ok"}}],
                usage={"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2})).encode())
        # Comme observé sur le vrai modèle : la réflexion reste dans `content` sans `reasoning_split`.
        think = "" if body.get("reasoning_split") is True else "<think>x</think>"
        chunk = lambda text: ("data: " + json.dumps(dict(answer, object="chat.completion.chunk",
            choices=[{"index": 0, "delta": {"content": text}, "finish_reason": None}])) + "\n\n").encode()
        self.reply("text/event-stream", chunk(think + "un"))
        self.wfile.flush()
        # Le second morceau part après que le client a lu le premier. Une passerelle qui retient le flux fait
        # expirer cette attente.
        held.append(not first_chunk_read.wait(5))
        self.wfile.write(chunk("deux") + b"data: [DONE]\n\n")


def free_port():
    with socket.create_server(("127.0.0.1", 0)) as s:
        return s.getsockname()[1]


fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=fake.serve_forever, daemon=True).start()
upstream = "127.0.0.1" if LINUX else "host.docker.internal"
run = secrets.token_hex(16)
errors = []


def check(ok, message):
    if not ok:
        errors.append(message)


def start(limit=None):
    subprocess.run(["docker", "rm", "-f", name], capture_output=True)
    config = copy.deepcopy(delivered)
    llm, admin, stats, ready = (free_port() for _ in range(4))
    address = "127.0.0.1" if LINUX else "0.0.0.0"
    config["config"].update(adminAddr=f"127.0.0.1:{admin}", statsAddr=f"127.0.0.1:{stats}",
                            readinessAddr=f"{address}:{ready}")
    for gateway in config["gateways"].values():
        gateway.update(port=llm, bindAddress=address)
    config.pop("frontendPolicies", None)
    for key in config["llm"]["policies"]["apiKey"]["keys"]:
        key["key"] = f"{run}-{key['metadata']['name']}"
    for model in config["llm"]["models"]:
        suffix = "" if model["provider"] == "anthropic" else "/v1"
        model["params"].update(apiKey="test", baseUrl=f"http://{upstream}:{fake.server_port}{suffix}")
    # Plafond réduit dans cette copie de test seulement ; la valeur livrée est contrôlée par llm-route.
    for policy in config["policies"]:
        for rule in policy["policy"].get("localRateLimit", {}).get("conditional", []) if limit else []:
            rule.update(maxTokens=limit, tokensPerFill=limit)
    folder = f"{work}/{llm}"
    os.mkdir(folder)
    with open(f"{folder}/gateway.yaml", "w") as out:
        json.dump(config, out)
    network = ["--network", "host"] if LINUX else ["-p", f"127.0.0.1:{llm}:{llm}", "-p", f"127.0.0.1:{ready}:{ready}"]
    subprocess.run(["docker", "run", "-d", "--name", name, "--user", f"{os.getuid()}:{os.getgid()}", *network,
                    "-v", f"{folder}:/work", "-w", "/work", image, "-f", "/work/gateway.yaml"],
                   check=True, stdout=subprocess.DEVNULL, timeout=300)
    for _ in range(100):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{ready}/healthz/ready", timeout=1)
            return llm
        except OSError:  # HTTPError comprise : la passerelle répond mais n’est pas encore prête.
            time.sleep(0.2)
    sys.exit("IMAGE_ROUTE_GUARD=FAIL la passerelle ne démarre pas : "
             + subprocess.run(["docker", "logs", "--tail", "15", name], capture_output=True, text=True).stderr)


def post(port, path, body, key="postmill", kind="application/json"):
    request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", json.dumps(body).encode(),
                                     {"authorization": f"Bearer {run}-{key}", "content-type": kind})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return response.status, json.loads(response.read() or b"null")
    except urllib.error.HTTPError as error:
        return error.code, None


def picture(port, prompt=JPEG, key="postmill", **extra):
    body = {"model": "chatgpt-image-latest", "prompt": prompt, "size": "1024x1024", **extra}
    return post(port, "/v1/images/generations", body, key)


# Ce que Rakazo v0.43.0 envoie : ni taille ni format ; une retouche ajoute `images` en data:.
PHOTO = {"image_url": "data:image/jpeg;base64," + JPEG}


def rakazo(port, edit=False, key="rakazo-famille", path=None, **extra):
    body = {"model": "images/rakazo", "prompt": JPEG, "n": 1, **({"images": [PHOTO]} if edit else {}), **extra}
    return post(port, path or f"/v1/images/{'edits' if edit else 'generations'}", body, key)


TEXT = {"model": "text/fast", "messages": [{"role": "user", "content": "hi"}]}
try:
    port = start()
    # Autorisation : la clé postmill passe, et l'alias et le format sont imposés en amont.
    status, answer = picture(port, n=1)
    check(status == 200, f"postmill refusé sur le modèle image : {status}")
    check(calls[-1:] == [{"model": "MiniMax-H3-Image", "prompt": JPEG, "size": "1024x1024", "n": 1,
                          "response_format": "b64_json"}], f"requête amont : {calls[-1:]}")
    before = len(calls)
    others = [k["metadata"]["name"] for k in delivered["llm"]["policies"]["apiKey"]["keys"]
              if k["metadata"]["owner"] not in ("postmill", "personne")]
    refused = [(f"clé {k}", {"key": k}) for k in others] + [
        ("n=2", {"n": 2}), ("taille interdite", {"size": "4096x4096"}), ("champ inconnu", {"area": "4K"}),
        ("stream", {"stream": True})]
    for what, change in refused:
        status, _ = picture(port, **change)
        check(status == 403, f"{what} : {status} au lieu de 403")
    check(len(calls) == before, f"un refus a appelé l'amont : {calls[before:]}")
    # Transformation : le type vient du début du base64.
    for start_of, mime in ((JPEG, "jpeg"), (PNG, "png"), (WEBP, "webp"), (GIF, None)):
        status, answer = picture(port, prompt=start_of)
        expected = f"data:image/{mime};base64,{start_of}" if mime else start_of
        got = (answer or {}).get("data", [{}])[0].get("b64_json")
        check(got == expected, f"image {mime or 'inconnue'} : {status} {got}")
    # Images de Rakazo : 1K et base64 imposés en amont, base64 rendu nu (Rakazo refuse le préfixe data:).
    forced = {"model": "MiniMax-H3-Image", "prompt": JPEG, "n": 1, "response_format": "b64_json", "area": "1K"}
    for edit, sent in ((False, forced), (True, dict(forced, images=[PHOTO]))):
        status, answer = rakazo(port, edit)
        check(status == 200 and answer["data"] == [{"b64_json": JPEG}], f"rakazo edit={edit} : {status} {answer}")
        check(calls[-1] == sent and paths[-1] == f"/v1/images/{'edits' if edit else 'generations'}",
              f"rakazo edit={edit}, requête amont : {paths[-1]} {calls[-1]}")
    # Une vraie photo jointe : jusqu'à 10 Mio, soit 13,4 Mo en base64.
    heavy = [{"image_url": "data:image/jpeg;base64," + "A" * 13_981_016}]
    status, _ = rakazo(port, True, images=heavy)
    check(status == 200 and calls[-1].get("images") == heavy, f"rakazo, photo de 10 Mio : {status}")
    before = len(calls)
    for what, change in [(f"clé {k['metadata']['name']}", {"key": k["metadata"]["name"]})
                         for k in delivered["llm"]["policies"]["apiKey"]["keys"] if k["metadata"]["name"] != "rakazo-famille"] + [
            ("n=2", {"n": 2}), ("area 4K", {"area": "4K"}), ("size", {"size": "4096x4096"}), ("stream", {"stream": True}),
            ("génération avec images", {"images": [PHOTO]}), ("retouche sans image", {"path": "/v1/images/edits"}), ("retouche, liste vide", {"edit": True, "images": []}),
            ("retouche, champ en plus", {"edit": True, "images": [dict(PHOTO, url="https://example.com/a.jpg")]}),
            ("retouche par URL", {"edit": True, "images": [{"image_url": "https://example.com/a.jpg"}]}),
            ("retouche, une URL parmi des photos", {"edit": True, "images": [PHOTO, {"image_url": "https://example.com/a.jpg"}]}),
            ("retouche de 5 photos", {"edit": True, "images": [PHOTO] * 5})]:
        status, _ = rakazo(port, **change)
        check(status == 403, f"rakazo, {what} : {status} au lieu de 403")
    status, _ = post(port, "/v1/images/edits", {"model": "chatgpt-image-latest", "prompt": JPEG, "size": "1024x1024"})
    check(status == 403, f"postmill sur la retouche : {status} au lieu de 403")
    status, _ = post(port, "/v1/images/generations", {"model": "images/rakazo", "prompt": JPEG, "n": 1}, "rakazo-famille", "text/plain")
    check(status != 200, f"rakazo, corps non JSON (1K non imposé) : {status}")
    check(len(calls) == before, f"rakazo, un refus a appelé l'amont : {calls[before:]}")
    # Ciblage du seul backend image : réponse texte inchangée, flux non retenu.
    status, answer = post(port, "/v1/chat/completions", TEXT)
    check(status == 200 and answer.get("data") == [{"b64_json": JPEG}], f"réponse texte modifiée : {status} {answer}")
    request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",
        json.dumps(dict(TEXT, stream=True)).encode(),
        {"authorization": f"Bearer {run}-postmill", "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as response:
        response.readline()
        first_chunk_read.set()
        response.read()
    time.sleep(0.2)
    check(held == [False], "flux texte retenu jusqu'à la fin de la réponse amont")
    # Réflexion hors de `content` : text/strong, clé postmill seule, flux compris.
    strong = dict(TEXT, model="text/strong")
    status, answer = post(port, "/v1/chat/completions", strong)
    content = status == 200 and answer["choices"][0]["message"]["content"]
    check(content == "ok" and calls[-1].get("reasoning_split") is True and "thinking" not in calls[-1],
          f"text/strong postmill : {status} {content!r}, amont {calls[-1]}")
    status, answer = post(port, "/v1/responses", {"model": "text/strong", "input": "hi"})
    check(status == 200 and "<think>" not in json.dumps(answer) and calls[-1].get("reasoning_split") is True,
          f"text/strong postmill /v1/responses : {status} {answer}")
    first_chunk_read.clear()
    del held[:]
    request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",
        json.dumps(dict(strong, stream=True)).encode(),
        {"authorization": f"Bearer {run}-postmill", "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as response:
        stream = response.readline()
        first_chunk_read.set()
        stream += response.read()
    time.sleep(0.2)
    check(held == [False] and b'"un"' in stream and b'"deux"' in stream and b"<think>" not in stream,
          f"flux text/strong postmill : retenu={held} {stream[:300]}")
    status, _ = post(port, "/v1/chat/completions", TEXT)
    check(status == 200 and "reasoning_split" not in calls[-1], f"text/fast postmill touché : {calls[-1]}")
    strong_keys = [k["metadata"]["name"] for k in delivered["llm"]["policies"]["apiKey"]["keys"]
                   if k["metadata"]["owner"] not in ("postmill", "personne") and "text/strong" in k.get("allowedModels", ["text/strong"])]
    check(strong_keys, "aucune autre clé sur text/strong : le contrôle ne prouve rien")
    for key in strong_keys:
        for extra in ({}, {"reasoning_split": False}):
            status, _ = post(port, "/v1/chat/completions", dict(strong, **extra), key)
            sent = {k: v for k, v in calls[-1].items() if k == "reasoning_split"}
            check(status == 200 and sent == extra, f"clé {key} touchée : {status} {sent} au lieu de {extra}")
    # Plafond : 3 demandes dans la copie de test. Un refus en consomme une.
    port = start(limit=3)
    statuses = [picture(port)[0], picture(port, n=2)[0], picture(port)[0]]
    before = len(calls)
    statuses.append(picture(port)[0])
    check(statuses == [200, 403, 200, 429] and len(calls) == before, f"plafond de requêtes image : {statuses}")
    check(post(port, "/v1/chat/completions", TEXT)[0] == 200, "le plafond image bloque le texte")
    # Rakazo : un seul compteur pour la génération et la retouche.
    statuses = [rakazo(port)[0], rakazo(port, True)[0], rakazo(port)[0], rakazo(port, True)[0]]
    check(statuses == [200, 200, 200, 429], f"plafond des images de Rakazo : {statuses}")
    family = dict(TEXT, model="personal/famille")
    check(post(port, "/v1/chat/completions", family, "rakazo-famille")[0] == 200, "le plafond des images de Rakazo bloque le texte")
finally:
    fake.shutdown()
if errors:
    print("IMAGE_ROUTE_GUARD=FAIL " + "; ".join(errors), file=sys.stderr)
    sys.exit(1)
print(f"IMAGE_ROUTE_GUARD=PASS keys_refused={len(others)} strong_keys_untouched={len(strong_keys)} image={image}")
PY
