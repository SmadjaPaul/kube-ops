#!/usr/bin/env bash
# PLT-1185 : route /orilue/mcp preparee, pas en service (docs/operations/orilue-mcp.md).
# 1. Dormance : rien, hors de k8s/optional/orilue-mcp, ne nomme ses clients, son service ni ses dossiers.
# 2. Chaine d'identites : Paul seul, aucune connexion directe au client que lit Orilue, 10 minutes, `act` fixe.
# 3. Avec AGENTGATEWAY_BIN (version epinglee) : la route prete est jouee par la vraie passerelle, amonts factices.
#      AGENTGATEWAY_BIN=/chemin/agentgateway bash tests/harness/orilue-mcp-route-test.sh
# L'echange lui-meme, dans le vrai Authentik : scripts/orilue-agent-essai.py.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import base64, json, os, pathlib, re, shutil, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request, yaml
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DORMANT = True  # False a la mise en service : levee visible du verrou
BASE = "k8s/optional/orilue-mcp"
OWNER = "hermes-personal-t-6e91c2a8-owner"
EXCHANGE = "urn:ietf:params:oauth:grant-type:token-exchange"


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda l, s, n: [s, *l.construct_sequence(n, deep=True)] if isinstance(n, yaml.SequenceNode) else [s, l.construct_scalar(n)])


def analyze(root):
    found, base = set(), root / BASE

    def need(code, passed):
        if not passed:
            found.add(code)

    if DORMANT:
        for file in (root / "k8s").rglob("*"):
            if file.suffix in (".yaml", ".yml", ".json", ".tmpl") and base not in file.parents:
                text = file.read_text(errors="replace")
                need("wired-while-dormant", not re.search(r"orilue-mcp|mcp-orilue|mcp-gateway--orilue|orilue-agent|/orilue/mcp|optional/\*", text))
    entries = yaml.load((base / "auth/authentik-blueprint.staged.yaml").read_text(), Loader)["entries"]
    ids = {e["id"]: e for e in entries if "id" in e}
    providers = {e["attrs"]["client_id"]: e["attrs"] for e in entries if e["model"].endswith("oauth2provider")}
    need("clients", set(providers) == {"mcp-orilue", "mcp-orilue-echange", "orilue-agent"})
    person, relay, agent = (providers.get(c, {}) for c in ("mcp-orilue", "mcp-orilue-echange", "orilue-agent"))
    need("agent-grant", "grant_types" not in agent and relay.get("grant_types") == [EXCHANGE]
         and person.get("grant_types") == ["authorization_code", "refresh_token"])
    need("federation", agent.get("jwt_federation_providers") == [["KeyOf", "mcp_orilue_echange_provider"]]
         and relay.get("jwt_federation_providers") == [["KeyOf", "mcp_orilue_provider"]] and "jwt_federation_providers" not in person)
    need("secret", relay.get("client_secret") == ["Env", "MCP_ORILUE_CLIENT_SECRET"] and relay.get("client_type") == "confidential"
         and "client_secret" not in agent and agent.get("client_type") == "confidential" and person.get("client_type") == "public")
    need("lifetime", agent.get("access_token_validity") == "minutes=10" and person.get("access_token_validity") == "minutes=5")
    need("subject", {p.get("sub_mode") for p in providers.values()} == {"hashed_user_id"} and agent.get("issuer_mode") == "per_provider")
    need("actor", agent.get("include_claims_in_id_token") is True and agent.get("property_mappings") == [["KeyOf", "orilue_agent_scope"]]
         and ids["orilue_agent_scope"]["attrs"]["expression"] == 'return {"act": {"sub": "mcp-orilue"}}'
         and ids["orilue_agent_scope"]["attrs"]["scope_name"] == "orilue.read")
    bound = [(e["identifiers"]["target"][1], e["identifiers"].get("group", [])[-1:]) for e in entries if e["model"].endswith("policybinding")]
    need("owner", sorted(bound) == [(f"{a}_application", [["name", OWNER]]) for a in ("mcp_orilue", "mcp_orilue_echange", "orilue_agent")])

    route, = yaml.safe_load((base / "gateway/route.staged.yaml").read_text())
    policies, target = route["policies"], route["backends"][0]["mcp"]["targets"][0]
    need("route-auth", policies["mcpAuthentication"]["mode"] == "strict" and policies["mcpAuthentication"]["audiences"] == ["mcp-orilue"]
         and policies["mcpAuthentication"]["issuer"] == "https://auth.smadja.dev/application/o/mcp-orilue/")
    swap = target["policies"]["backendAuth"]
    need("exchange", list(swap) == ["oauthTokenExchange"] and swap["oauthTokenExchange"]["audiences"] == ["orilue-agent"]
         and swap["oauthTokenExchange"]["scopes"] == ["orilue.read"] and "actorToken" not in swap["oauthTokenExchange"]
         and swap["oauthTokenExchange"]["clientAuth"] == {"clientId": "mcp-orilue-echange", "method": "clientSecretBasic",
                                                          "clientSecret": "${MCP_ORILUE_CLIENT_SECRET:-absent}"})
    guards = " ".join(p["condition"] for p in policies["mcpGuardrails"]["processors"])
    need("guards", all(f'mcp.params.name.endsWith("{tool}")' in guards for tool in ("modifier", "annuler")))

    own, = yaml.safe_load_all((base / "networkpolicy.yaml").read_text())
    gate, = yaml.safe_load_all((base / "gateway/networkpolicy.yaml").read_text())
    port = [{"ports": [{"port": "8080", "protocol": "TCP"}]}]
    need("network", own["spec"]["ingress"] == [
        {"fromEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "mcp-gateway", "app": "mcp-gateway"}}], "toPorts": port},
        {"fromEntities": ["host"], "toPorts": port}]
        and gate["spec"] == {"endpointSelector": {"matchLabels": {"app": "mcp-gateway"}}, "egress": [
            {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "orilue", "app.kubernetes.io/name": "orilue-mcp"}}], "toPorts": port}]})
    need("network-egress", own["spec"]["egress"] == yaml.safe_load((root / "k8s/optional/orilue-api/networkpolicy.yaml").read_text())["spec"]["egress"])
    kinds = {d["kind"] for f in base.rglob("*.yaml") if "staged" not in f.name for d in yaml.safe_load_all(f.read_text())}
    need("exposed", kinds == {"Kustomization", "Service", "CiliumNetworkPolicy", "ExternalSecret", "Password"})
    return found


def refused(code, file, old, new):
    with tempfile.TemporaryDirectory() as work:
        root = pathlib.Path(work)
        for folder in (BASE, "k8s/optional/orilue-api"):
            shutil.copytree(folder, root / folder)
        path = root / file
        path.parent.mkdir(parents=True, exist_ok=True)
        text = path.read_text() if path.exists() else ""
        if old not in text:
            sys.exit(f"ORILUE_MCP_ROUTE=FAIL contre-exemple sans effet : {code}")
        path.write_text(text.replace(old, new, 1) if old else new)
        if code not in analyze(root):
            sys.exit(f"ORILUE_MCP_ROUTE=FAIL contre-exemple admis : {code} ({new})")


errors = sorted(analyze(pathlib.Path(".")))
if errors:
    sys.exit("ORILUE_MCP_ROUTE=FAIL " + " ".join(errors))
blue, staged = f"{BASE}/auth/authentik-blueprint.staged.yaml", f"{BASE}/gateway/route.staged.yaml"
if DORMANT:
    refused("wired-while-dormant", "k8s/applications/platform/orilue/kustomization.yaml", "", "resources: [../../../optional/orilue-mcp]")
    refused("wired-while-dormant", "k8s/applications/platform/mcp-gateway/config.yaml", "", "path: {exact: /orilue/mcp}")
    refused("wired-while-dormant", "k8s/infrastructure/auth/authentik/extra/blueprints/apps-orilue-agent.yaml", "", "client_id: orilue-agent")
    refused("wired-while-dormant", "k8s/bootstrap/argocd-root/x.yaml", "", "- path: k8s/optional/*")
refused("agent-grant", blue, "client_id: orilue-agent", "client_id: orilue-agent\n      grant_types: [client_credentials]")
refused("federation", blue, "[!KeyOf mcp_orilue_echange_provider]", "[!KeyOf mcp_orilue_echange_provider, !KeyOf mcp_orilue_provider]")
refused("lifetime", blue, "minutes=10", "hours=1")
refused("actor", blue, "include_claims_in_id_token: true", "include_claims_in_id_token: false")
refused("owner", blue, OWNER, "family")
refused("exchange", staged, "audiences: [orilue-agent]", "audiences: [orilue-api]")
refused("guards", staged, 'endsWith("annuler")', 'endsWith("autre")')
refused("network", f"{BASE}/networkpolicy.yaml", ", app: mcp-gateway", "")
refused("network-egress", f"{BASE}/networkpolicy.yaml", 'port: "5432"', 'port: "443"')
refused("exposed", f"{BASE}/service.yaml", "kind: Service", "kind: HTTPRoute")
print("ORILUE_MCP_ROUTE=PASS " + ("inactive" if DORMANT else "active"))

LABEL = "ORILUE_MCP_GATEWAY"
binary = os.environ.get("AGENTGATEWAY_BIN", "")
pinned = re.search(r"agentgateway:v([0-9.]+)@", open("k8s/applications/platform/mcp-gateway/deployment.yaml").read()).group(1)
if not (binary and os.access(binary, os.X_OK)) or json.loads(subprocess.check_output([binary, "--version"], timeout=30))["version"] != pinned:
    print(f"{LABEL}=NOT_TESTED (agentgateway v{pinned} attendu dans AGENTGATEWAY_BIN)")
    sys.exit(1 if os.environ.get("AGENTGATEWAY_REQUIRED") == "1" else 0)

TOOLS = {"mon_cap": True, "mesure": True, "detail": True, "modifier": False, "annuler": False, "supprimer": False}
seen, failures = [], []


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def claims_of(token):
    part = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


class Upstream(BaseHTTPRequestHandler):
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        if self.path == "/application/o/token/":  # Authentik
            form = {k: v[0] for k, v in urllib.parse.parse_qs(raw).items()}
            sub = claims_of(form.pop("subject_token"))["sub"]
            seen.append(("echange", sub, form, self.headers.get("Authorization")))
            return self.answer({"error": "invalid_grant"}, 400) if sub == "carol" else self.answer({
                "access_token": f"agent-de-{sub}", "token_type": "Bearer", "expires_in": 600,
                "issued_token_type": "urn:ietf:params:oauth:token-type:access_token"})
        call = json.loads(raw)
        seen.append((call["method"], self.headers.get("Authorization"), call.get("params")))
        if "id" not in call:
            return self.answer(None, 202)
        result = {"initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "o", "version": "1"}},
                  "tools/list": {"tools": [{"name": n, "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": r, "destructiveHint": not r}}
                                           for n, r in TOOLS.items()]}}.get(call["method"], {"content": [{"type": "text", "text": "AMONT"}]})
        self.answer({"jsonrpc": "2.0", "id": call["id"], "result": result})

    def answer(self, body, status=200):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


work = tempfile.mkdtemp(prefix="orilue-route.")
server = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
threading.Thread(target=server.serve_forever, daemon=True).start()
here, port = f"127.0.0.1:{server.server_address[1]}", free_port()


def openssl(*args, data=None):
    return subprocess.run(["openssl", *args], input=data, check=True, capture_output=True, timeout=60).stdout


pem = f"{work}/k.pem"
openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", pem)
modulus = bytes.fromhex(openssl("rsa", "-in", pem, "-noout", "-modulus").decode().strip().split("=")[1])
route, = yaml.safe_load(open(staged))
route["policies"]["mcpAuthentication"]["jwks"] = json.dumps({"keys": [{"kty": "RSA", "alg": "RS256", "use": "sig", "kid": "k", "e": "AQAB", "n": b64(modulus)}]})
target = route["backends"][0]["mcp"]["targets"][0]
target["mcp"]["host"] = f"http://{here}/mcp"
target["policies"]["backendAuth"]["oauthTokenExchange"]["host"] = here
target["policies"]["backendAuth"]["oauthTokenExchange"].pop("policies")
json.dump({"config": {k: f"127.0.0.1:{free_port()}" for k in ("adminAddr", "statsAddr", "readinessAddr")},
           "binds": [{"port": port, "listeners": [{"routes": [route]}]}]}, open(f"{work}/c.json", "w"))


def post(sub, method, params, **claims):
    body = {"iss": route["policies"]["mcpAuthentication"]["issuer"], "aud": "mcp-orilue", "exp": int(time.time()) + 300, "sub": sub, "orilue": True, **claims}
    signed = ".".join(b64(json.dumps(p).encode()) for p in ({"alg": "RS256", "typ": "JWT", "kid": "k"}, body))
    token = f"{signed}.{b64(openssl('dgst', '-sha256', '-sign', pem, data=signed.encode()))}"
    request = urllib.request.Request(f"http://127.0.0.1:{port}/orilue/mcp", method="POST", headers={
        "Content-Type": "application/json", "Accept": "application/json, text/event-stream", "MCP-Protocol-Version": "2025-06-18",
        **({"Authorization": f"Bearer {token}"} if sub else {})},
        data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode())
    try:
        with urllib.request.urlopen(request, timeout=20) as answer:
            return answer.read().decode()
    except urllib.error.HTTPError as error:
        return f"HTTP {error.code} " + error.read().decode(errors="replace")


def check(name, passed):
    if not passed:
        failures.append(name)


def call(sub, tool, arguments, **claims):
    """Reponse, et ce que l'amont a vu pendant l'appel."""
    before = len(seen)
    return post(sub, "tools/call", {"name": f"orilue_{tool}", "arguments": arguments}, **claims), [s for s in seen[before:] if s[0] == "tools/call"]


UID = "11111111-2222-3333-4444-555555555555"
amend = {"type": "element", "code": "G1", "ancien_texte": "a", "nouveau_texte": "b", "raison": "r", "version_attendue": UID}
revert = {"type": "element", "code": "G1", "version_id": UID, "version_attendue": UID, "raison": "r"}


def without(given, key):
    return {k: v for k, v in given.items() if k != key}


admitted = [("mon_cap", {}), ("mesure", {"code": "G1"}), ("detail", {"type": "element", "code": "G1"}), ("modifier", amend), ("annuler", revert),
            ("modifier", without(amend, "version_attendue") | {"ancien_texte": "", "code": "goal"}), ("modifier", amend | {"version_attendue": None}),
            ("modifier", amend | {"nouveau_texte": "é" * 6000}),
            ("modifier", amend | {"type": "state", "code": "health/" + "é" * 200, "raison": "é" * 1000})]
rejected = [("modifier", a) for a in (
    {}, [], amend | {"principal": "bob"}, without(amend, "raison"), amend | {"raison": " "}, amend | {"nouveau_texte": ""}, amend | {"nouveau_texte": "é" * 6001},
    amend | {"type": "person"}, amend | {"code": ["G1", "G2"]}, amend | {"code": ""}, amend | {"version_attendue": "x"}, amend | {"version_attendue": 1},
    amend | {"ancien_texte": None}, [amend, amend])] + [("annuler", a) for a in (
    {}, revert | {"principal": "bob"}, without(revert, "version_attendue"), revert | {"version_id": None}, revert | {"raison": ""}, revert | {"type": "person"})]

log = open(f"{work}/log", "w")
gateway = subprocess.Popen([binary, "-f", f"{work}/c.json"], stdout=log, stderr=log, env={**os.environ, "MCP_ORILUE_CLIENT_SECRET": "factice",
                                                                                                       "IPV6_ENABLED": "false"})
try:
    for _ in range(100):
        time.sleep(0.2)
        try:
            listed = post("alice", "tools/list", {})
            break
        except OSError:
            continue
    route_limit = route["policies"]["localRateLimit"][0]["maxTokens"]
    check("trop d'appels pour la limite de debit", len(admitted) + len(rejected) + 12 < route_limit)
    tools = {t["name"]: t["annotations"] for line in listed.splitlines() if '"tools"' in line for t in json.loads(line.removeprefix("data: "))["result"]["tools"]}
    check("cinq outils", set(tools) == {f"orilue_{t}" for t in TOOLS if t != "supprimer"})
    check("ecritures non marquees lecture seule", all(a["readOnlyHint"] is TOOLS[n.removeprefix("orilue_")] for n, a in tools.items()))
    for tool, arguments in admitted:
        body, reached = call("alice", tool, arguments)
        check(f"admis : {tool} {str(arguments)[:80]}", "AMONT" in body and len(reached) == 1 and reached[0][1] == "Bearer agent-de-alice"
              and reached[0][2]["arguments"] == arguments)
    for tool, arguments in rejected:
        body, reached = call("alice", tool, arguments)
        check(f"refuse : {tool} {str(arguments)[:80]}", "AMONT" not in body and not reached)
    body, reached = call("bob", "mon_cap", {})
    check("chaque personne a son jeton", [r[1] for r in reached] == ["Bearer agent-de-bob"])
    check("outil hors liste", not call("alice", "supprimer", {})[1])
    check("sans la portee nommee", not call("alice", "mon_cap", {}, orilue=None)[1] and not call("alice", "modifier", amend, orilue="true")[1])
    before = len(seen)
    check("audience d'une autre route", call("alice", "mon_cap", {}, aud="mcp-paul-agent")[0].startswith("HTTP 401") and len(seen) == before)
    check("sans jeton", call("", "mon_cap", {})[0].startswith("HTTP 401") and len(seen) == before)
    check("echange refuse par Authentik", not call("carol", "mon_cap", {})[1])
    wanted = {"grant_type": "urn:ietf:params:oauth:grant-type:token-exchange", "audience": "orilue-agent", "scope": "orilue.read",
              "subject_token_type": "urn:ietf:params:oauth:token-type:access_token"}
    basic = "Basic " + base64.b64encode(b"mcp-orilue-echange:factice").decode()
    exchanges = [s for s in seen if s[0] == "echange"]
    check("requete d'echange", exchanges and all(s[2] == wanted and s[3] == basic for s in exchanges))
    check("jeton de la route jamais transmis", all(s[1] in ("Bearer agent-de-alice", "Bearer agent-de-bob") for s in seen if s[0] != "echange"))
finally:
    gateway.terminate()
    gateway.wait(timeout=30)
    server.shutdown()
    shutil.rmtree(work)
for failure in failures:
    print(f"FAIL {failure}", file=sys.stderr)
print(f"{LABEL}=" + ("FAIL" if failures else f"PASS admis={len(admitted)} refuses={len(rejected)}"))
sys.exit(1 if failures else 0)
PY
