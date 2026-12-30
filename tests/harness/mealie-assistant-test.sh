#!/usr/bin/env bash
# Traducteur des lectures et écritures ordinaires de Mealie (catalog/mealie/assistant-foyer.py) : une clé ne désigne qu'un compte, tout le reste
# est refusé sans rien envoyer à Mealie. Le cloisonnement par foyer est celui de Mealie : recette sur Mealie réel dans
# docs/operations/recettes-assistant.md ; la passerelle réelle est jouée par mcp-gateway-contract-test.sh.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import base64, hashlib, hmac, json, os, socket, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid, yaml
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

app = "k8s/applications/catalog/mealie"
errors = []
docs = list(yaml.safe_load_all(open(f"{app}/deployment.yaml")))
containers = {c["name"]: c for c in docs[0]["spec"]["template"]["spec"]["containers"]}
env = lambda name: {e["name"]: e for e in containers[name]["env"]}
# Le traducteur dépend du schéma et de la forme du jeton de cette version : la relire avant de la changer.
if ":v3.33.0@" not in containers["mealie"]["image"]:
    errors.append("version de Mealie changée : relire users, households, core/security/tokens.py et get_current_user")
# Foyer d'attente : le même pour la création des comptes et pour le refus.
if env("mealie")["DEFAULT_HOUSEHOLD"]["value"] != env("assistant")["ASSISTANT_NEUTRAL_HOUSEHOLD"]["value"]:
    errors.append("foyer d'attente différent entre Mealie et le traducteur")
if [m for m in containers["assistant"]["volumeMounts"] if m["name"] == "data"][0].get("readOnly") is not True:
    errors.append("les données de Mealie doivent être en lecture seule pour le traducteur")
# Aucune adresse publique vers le traducteur.
for route in yaml.safe_load_all(open(f"{app}/service-route.yaml")):
    if route["kind"] == "HTTPRoute" and ("8090" in json.dumps(route) or "mealie-assistant" in json.dumps(route)):
        errors.append("le traducteur a une adresse publique")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


seen = []
methods = []


class Mealie(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def handle_any(self):
        length = int(self.headers.get("content-length") or 0)
        sent = self.rfile.read(length) if length else None
        seen.append((self.path, self.headers.get("authorization")))
        methods.append((self.command, sent, self.headers.get("content-type")))
        self.send_response(200)
        self.send_header("content-length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any


upstream = ThreadingHTTPServer(("127.0.0.1", 0), Mealie)
threading.Thread(target=upstream.serve_forever, daemon=True).start()
seed, secret = "g" * 48, "secret-factice"
work = tempfile.TemporaryDirectory()
open(f"{work.name}/.secret", "w").write(secret)
base = sqlite3.connect(f"{work.name}/mealie.db")
base.executescript("CREATE TABLE households (id TEXT, name TEXT); CREATE TABLE users (id TEXT, email TEXT, household_id TEXT);")
base.executemany("INSERT INTO households VALUES (?, ?)", [("a", "Foyer A"), ("b", "Foyer B"), ("n", "Nouveaux")])
people = {"alice@exemple.test": "a", "Bob@exemple.test": "b", "dan@exemple.test": "n", "eve@exemple.test": "a",
          "Eve@exemple.test": "b"}
ids = {}
for email, house in people.items():
    ids[email] = str(uuid.uuid4())
    base.execute("INSERT INTO users VALUES (?, ?, ?)", (uuid.UUID(ids[email]).hex, email, house))
base.commit()
base.close()


def start(**more):
    port = free_port()
    process = subprocess.Popen([sys.executable, "-I", f"{app}/assistant-foyer.py"], env={
        "MEALIE_DATA": work.name, "MEALIE_UPSTREAM": f"127.0.0.1:{upstream.server_address[1]}", "PORT": str(port),
        "ASSISTANT_KEY_SEED": seed, "ASSISTANT_NEUTRAL_HOUSEHOLD": "Nouveaux", **more})
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), 1).close()
            return process, port
        except OSError:
            time.sleep(0.05)
    raise SystemExit("MEALIE_ASSISTANT=FAIL le traducteur ne démarre pas")


def key(email, graine=seed):
    return hashlib.sha256(f"{graine}:mealie:{email}".encode()).hexdigest()


def ask(port, path, bearer, method="GET", body=None):
    request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=body)
    if body is not None:
        request.add_header("content-type", "application/json")
    if bearer is not None:
        request.add_header("authorization", f"Bearer {bearer}")
    try:
        return urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=10).status
    except urllib.error.HTTPError as error:
        return error.code


def subject(authorization):
    head, body, signature = authorization.removeprefix("Bearer ").split(".")
    expected = base64.urlsafe_b64encode(hmac.new(secret.encode(), f"{head}.{body}".encode(), hashlib.sha256).digest())
    claims = json.loads(base64.urlsafe_b64decode(body + "=="))
    assert signature == expected.rstrip(b"=").decode() and claims["iss"] == "mealie" and claims["exp"] - claims["iat"] == 60
    assert "long_token" not in claims
    return claims["sub"]


before = open(f"{work.name}/mealie.db", "rb").read()
process, port = start()
LIST = "/api/households/shopping/lists"
reads = ["/api/recipes?search=a&page=1&perPage=20", "/api/recipes/tarte", "/api/households/mealplans?start_date=2026-01-01",
         LIST, f"{LIST}/11111111-2222-3333-4444-555555555555"]
for email, sent in (("alice@exemple.test", "alice@exemple.test"), ("Bob@exemple.test", "bob@exemple.test")):
    for path in reads:
        seen.clear()
        if ask(port, path, key(sent)) != 200 or [(p, subject(t)) for p, t in seen] != [(path, ids[email])]:
            errors.append(f"{sent} {path} : refusé, ou lu avec le compte d'un autre")
seen.clear()
ask(port, "/api/recipes?queryFilter=x&search=a&cookbook=y", key("alice@exemple.test"))
if [p for p, _ in seen] != ["/api/recipes?search=a"]:
    errors.append(f"paramètres non filtrés : {seen}")
seen.clear()
refused = [(LIST, None), (LIST, ""), (LIST, "0" * 64), (LIST, key("inconnue@exemple.test")),
           (LIST, key("alice@exemple.test", "autre" * 10)), (LIST, key("dan@exemple.test")),
           (LIST, key("eve@exemple.test"))]  # deux comptes à la casse près : personne
for path, bearer in refused:
    if ask(port, path, bearer) != 401:
        errors.append(f"clé non refusée : {path} {bearer!r}"[:120])
for path in ("/api/users/self", "/api/admin/users", "/api/households/self", "/api/recipes/../users/self",
             "/api/recipes/%2e%2e/users", "/api/households/shopping/items", f"{LIST}/x"):
    if ask(port, path, key("alice@exemple.test")) != 404:
        errors.append(f"chemin non refusé : {path}")
for method in ("DELETE", "HEAD", "OPTIONS"):
    for path in (LIST, f"{LIST}/11111111-2222-3333-4444-555555555555", "/api/recipes/tarte", "/api/households/shopping/items/11111111-2222-3333-4444-555555555555"):
        if ask(port, path, key("alice@exemple.test"), method) < 400:
            errors.append(f"méthode non refusée : {method} {path}")
ITEM = "/api/households/shopping/items/11111111-2222-3333-4444-555555555555"
# Écritures : liste fermée de méthodes et de chemins ; rien d'autre n'atteint Mealie.
for method, path in (("POST", "/api/users"), ("POST", "/api/recipes"), ("POST", "/api/recipes/create/url"),
                     ("POST", "/api/admin/users"), ("POST", "/api/households/self"), ("POST", f"{LIST}/x/recipe"),
                     ("PUT", "/api/recipes/tarte"), ("PUT", "/api/users/self"), ("PUT", LIST), ("PATCH", ITEM),
                     ("PATCH", "/api/users/self"), ("POST", "/api/recipes/../users/self"), ("PUT", "/api/households/shopping/items")):
    if ask(port, path, key("alice@exemple.test"), method, b"{}") != 404:
        errors.append(f"écriture non refusée : {method} {path}")
for method, path, body in (("POST", LIST, b"x"), ("POST", LIST, b"1"), ("POST", LIST, b""),
                           ("POST", LIST, b"{" + b" " * 70000 + b"}")):
    if ask(port, path, key("alice@exemple.test"), method, body) < 400:
        errors.append(f"corps non refusé : {method} {body[:10]!r}")
if seen:
    errors.append(f"un refus a atteint Mealie : {seen}")
for method, path in (("POST", "/api/recipes/create/html-or-json"), ("POST", "/api/households/mealplans"), ("POST", LIST),
                     ("POST", "/api/households/shopping/items"), ("PUT", ITEM), ("PATCH", "/api/recipes/tarte"),
                     ("POST", f"{LIST}/11111111-2222-3333-4444-555555555555/recipe")):
    for email, sent in (("alice@exemple.test", "alice@exemple.test"), ("Bob@exemple.test", "bob@exemple.test")):
        seen.clear()
        methods.clear()
        body = json.dumps({"name": "essai"}).encode()
        if ask(port, path, key(sent), method, body) != 200 or [(p, subject(t)) for p, t in seen] != [(path, ids[email])] \
                or methods != [(method, body, "application/json")]:
            errors.append(f"{sent} {method} {path} : refusé, mal transmis, ou écrit avec le compte d'un autre")
    seen.clear()
    for bearer in (None, "0" * 64, key("dan@exemple.test"), key("eve@exemple.test")):
        if ask(port, path, bearer, method, b"{}") != 401:
            errors.append(f"écriture sans clé valide : {method} {path}")
    if seen:
        errors.append(f"une écriture refusée a atteint Mealie : {seen}")
process.terminate()
for label, more in (("graine absente", {"ASSISTANT_KEY_SEED": ""}), ("graine courte", {"ASSISTANT_KEY_SEED": "x" * 31}),
                    ("foyer d'attente non dit", {"ASSISTANT_NEUTRAL_HOUSEHOLD": ""})):
    process, port = start(**more)
    if ask(port, LIST, key("alice@exemple.test", more.get("ASSISTANT_KEY_SEED", seed))) != 401 or \
            ask(port, LIST, key("alice@exemple.test", more.get("ASSISTANT_KEY_SEED", seed)), "POST", b"{}") != 401 or seen:
        errors.append(f"{label} : lecture ou écriture ouverte")
    process.terminate()
if open(f"{work.name}/mealie.db", "rb").read() != before:
    errors.append("la base de Mealie a été écrite")
upstream.shutdown()
for error in errors:
    print("FAIL", error)
print(f"MEALIE_ASSISTANT={'FAIL' if errors else 'PASS'}")
sys.exit(1 if errors else 0)
PY
