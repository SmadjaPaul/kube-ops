#!/usr/bin/env bash
# Cible `unifi` de la passerelle MCP (route plateforme-admin-ia, PLT-705) : lecture seule, TLS verifie, aucune
# reponse ne laisse sortir un secret (phrase de passe Wi-Fi, cle, jeton). Joue la vraie route de config.yaml sur la
# vraie passerelle (AGENTGATEWAY_BIN, version de deployment.yaml) avec un faux UniFi en TLS ; sans binaire :
# NOT_TESTED (echec si AGENTGATEWAY_REQUIRED=1). Aucun secret reel, aucun port fixe, rien d'ecrit dans le depot.
set -euo pipefail
cd "$(dirname "$0")/../.."
exec python3 -I - "$@" <<'PY'
import copy, http.server, json, os, shutil, socket, ssl, subprocess, sys, tempfile, threading, time, urllib.request, yaml
LABEL = "UNIFI_MCP_FILTER"
app = "k8s/applications/platform/mcp-gateway"
binary = os.environ.get("AGENTGATEWAY_BIN", "")
if not binary or not os.access(binary, os.X_OK) or not shutil.which("openssl"):
    print(f"{LABEL}=NOT_TESTED reason=agentgateway ou openssl absent")
    sys.exit(1 if os.environ.get("AGENTGATEWAY_REQUIRED") == "1" else 0)
errors = []
config = yaml.safe_load(open(f"{app}/config.yaml"))
routes = {r["name"]: r for b in config["binds"] for l in b["listeners"] for r in l.get("routes", [])}
# 1. Statique : une seule route atteint `unifi`, et l'OpenAPI ne porte que des GET.
for name, r in routes.items():
    targets = [t["name"] for b in r.get("backends", []) for t in b.get("mcp", {}).get("targets", [])]
    allows = json.dumps(r.get("policies", {}).get("mcpAuthorization", {}))
    if ("unifi" in targets or '"unifi"' in allows) != (name == "plateforme-admin-ia"):
        errors.append(f"{name}: la cible unifi doit etre sur la route admin IA, et seulement elle")
spec = json.load(open(f"{app}/unifi-openapi.json"))
methods = {m for item in spec["paths"].values() for m in item}
if methods != {"get"}:
    errors.append(f"unifi-openapi.json: methodes autres que GET : {sorted(methods)}")
work = tempfile.mkdtemp(prefix="unifi-mcp-")
def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0)); return s.getsockname()[1]
def run(*cmd):
    subprocess.run(cmd, check=True, capture_output=True, cwd=work)
# 2. Faux UniFi en TLS, comme le vrai controleur : un certificat auto-signe pour unifi.local (ni CA, ni IP dans le SAN),
# pose lui-meme comme autorite de la passerelle.
run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "srv.key", "-subj", "/CN=unifi.local", "-days", "2",
    "-addext", "subjectAltName=DNS:unifi.local,DNS:localhost", "-addext", "keyUsage=digitalSignature,keyEncipherment",
    "-addext", "extendedKeyUsage=serverAuth", "-addext", "basicConstraints=CA:FALSE", "-out", "srv.crt")
shutil.copy(f"{work}/srv.crt", f"{work}/ca.crt")
run("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "autre.key",
    "-subj", "/CN=autre-ca", "-days", "2", "-addext", "basicConstraints=critical,CA:TRUE", "-out", "autre.crt")
KEY = "cle-d-essai-unifi"
SECRETS = ["WIFI-PASS-xyz", "psk-secret-1", "apikey-secret-2", "token-secret-3", "radius-secret-4", "AA:BB:SECRET-MAC"]
LEAK = {"passphrase": SECRETS[0], "psk": SECRETS[1], "apiKey": SECRETS[2], "token": SECRETS[3], "radiusSecret": SECRETS[4]}
SID = "1b4e28ba-2fa1-11d2-883f-0016d3cca427"
def page(items): return {"offset": 0, "limit": 25, "count": len(items), "totalCount": len(items), "data": items}
ANSWERS = {
    "/v1/info": {"applicationVersion": "9.0.1", **LEAK},
    "/v1/sites": page([{"id": SID, "name": "Default", "internalReference": "default", **LEAK}]),
    f"/v1/sites/{SID}/devices": page([{"id": SID, "name": "UCG", "model": "UCG-Fiber", "state": "ONLINE", "ipAddress": "10.0.20.1",
                                       "macAddress": "00:00:00:00:00:01", "firmwareVersion": "5.0", "sshPassword": SECRETS[0], **LEAK}]),
    f"/v1/sites/{SID}/clients": page([{"id": SID, "name": "mac", "type": "WIRED", "ipAddress": "10.0.20.9", "macAddress": "00:00:00:00:00:02",
                                       "connectedAt": "2026-12-29T10:00:00Z", **LEAK}]),
    f"/v1/sites/{SID}/networks": page([{"id": SID, "name": "LAN", "enabled": True, "vlanId": 20, "management": "GATEWAY",
                                        "dhcpGuarding": {"token": SECRETS[3]}, **LEAK}]),
    f"/v1/sites/{SID}/wifi/broadcasts": page([{"id": SID, "name": "La_Citadelle", "enabled": True, "type": "STANDARD",
                                               "securityConfiguration": {"type": "WPA2_PERSONAL", "passphrase": SECRETS[0],
                                                                         "psk": SECRETS[1]}, **LEAK}]),
}
hostile = {"mode": None}  # reponse piegee : un objet a la place d'un texte
seen = []
class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        path = self.path.split("?")[0].removeprefix("/proxy/network/integration")
        seen.append((self.command, self.path, self.headers.get("x-api-key")))
        body = copy.deepcopy(ANSWERS.get(path))
        if body is not None and hostile["mode"] and "data" in body:
            body["data"][0]["name"] = {"nested": SECRETS[5], **LEAK}
        code = 200 if body is not None else 404
        raw = json.dumps(body or {"error": "no"}).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
    do_POST = do_PUT = do_DELETE = do_PATCH = lambda self: (seen.append((self.command, self.path, None)), self.send_error(405))
upstream = free_port()
server = http.server.ThreadingHTTPServer(("127.0.0.1", upstream), Fake)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(f"{work}/srv.crt", f"{work}/srv.key")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
threading.Thread(target=server.serve_forever, daemon=True).start()
# 3. La vraie route admin IA, sans authentification ni limite de debit (verifiees ailleurs), sur le seul faux UniFi.
def gateway(root, sans=None):
    route = copy.deepcopy(routes["plateforme-admin-ia"])
    del route["matches"]
    for k in ("mcpAuthentication", "localRateLimit"):
        route["policies"].pop(k, None)
    unifi = next(t for b in route["backends"] for t in b["mcp"]["targets"] if t["name"] == "unifi")
    unifi["openapi"]["host"] = f"https://127.0.0.1:{upstream}"  # une IP, comme 10.0.20.1
    unifi["openapi"]["schema"] = {"file": os.path.abspath(f"{app}/unifi-openapi.json")}
    unifi["policies"]["backendTLS"]["root"] = root
    if sans: unifi["policies"]["backendTLS"]["subjectAltNames"] = sans
    route["backends"] = [{"mcp": {**route["backends"][0]["mcp"], "targets": [unifi]}}]
    port = free_port()
    path = f"{work}/gw-{port}.json"
    json.dump({"config": {f"{n}Addr": f"127.0.0.1:{free_port()}" for n in ("admin", "stats", "readiness")},
               "binds": [{"port": port, "listeners": [{"routes": [route]}]}]}, open(path, "w"))
    log = open(f"{path}.log", "w+"); LOGS.append(log.name)
    proc = subprocess.Popen([binary, "-f", path], stdout=log, stderr=subprocess.STDOUT,
                            env={**os.environ, "UNIFI_MCP_API_KEY": KEY, "IPV6_ENABLED": "false", "NO_PROXY": "127.0.0.1,localhost"})
    return proc, port
def rpc(port, method, params=None):
    request = urllib.request.Request(f"http://127.0.0.1:{port}/mcp", method="POST",
        data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}).encode(),
        headers={"Content-Type": "application/json", "Accept": "application/json, text/event-stream", "MCP-Protocol-Version": "2025-06-18"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        raw = opener.open(request, timeout=20).read().decode()
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
    raw = raw.split("\ndata: ")[-1] if raw.startswith("event:") or "data: " in raw else raw
    try: return json.loads(raw.removeprefix("data: ").strip())
    except ValueError: return {"error": raw[:300]}
def text(answer):
    result = answer.get("result", {})
    return result, "".join(c.get("text", "") for c in result.get("content", []))
procs = []; LOGS = []
try:
    proc, port = gateway(f"{work}/ca.crt"); procs.append(proc)
    for _ in range(100):
        time.sleep(0.2)
        try: rpc(port, "tools/list"); break
        except OSError: pass
    listed = sorted(t["name"] for t in rpc(port, "tools/list").get("result", {}).get("tools", []))
    want = sorted(f"unifi_{n}" for n in "getInfo listSites listDevices listClients listNetworks listWifiBroadcasts".split())
    if listed != want:
        errors.append(f"outils listes : {listed}")
    CALLS = [("getInfo", {}, ["applicationVersion"]), ("listSites", {}, ["id", "name"]),
             ("listDevices", {"path": {"siteId": SID}}, ["id", "name", "model", "state", "ipAddress", "macAddress", "firmwareVersion"]),
             ("listClients", {"path": {"siteId": SID}}, ["id", "name", "type", "ipAddress", "macAddress", "connectedAt"]),
             ("listNetworks", {"path": {"siteId": SID}}, ["id", "name", "enabled", "vlanId", "management"]),
             ("listWifiBroadcasts", {"path": {"siteId": SID}}, ["id", "name", "enabled", "type", "security"])]
    for tool, args, fields in CALLS:
        result, body = text(rpc(port, "tools/call", {"name": f"unifi_{tool}", "arguments": args}))
        leaked = [s for s in SECRETS if s in body] + [k for k in LEAK if f'"{k}"' in body] + [k for k in ("sshPassword", "internalReference", "securityConfiguration", "dhcpGuarding") if k in body]
        if result.get("isError") or leaked:
            errors.append(f"{tool}: erreur ou fuite {leaked} : {body[:200]}")
            continue
        try: data = json.loads(body)
        except ValueError:
            errors.append(f"{tool}: reponse non JSON : {body[:200]}"); continue
        found = set(data) if tool == "getInfo" else set(data["items"][0])
        if found != set(fields):
            errors.append(f"{tool}: champs {sorted(found)} au lieu de {sorted(fields)}")
    if ("GET", f"/proxy/network/integration/v1/sites/{SID}/wifi/broadcasts", KEY) not in seen:
        errors.append("la cle n'est pas envoyee dans X-API-KEY, ou le chemin de l'API d'integration est different")
    if ("WPA2_PERSONAL" not in text(rpc(port, "tools/call", {"name": "unifi_listWifiBroadcasts", "arguments": {"path": {"siteId": SID}}}))[1]):
        errors.append("listWifiBroadcasts: le type de securite doit rester visible")
    # Reponse piegee : un objet a la place du nom (porteur de secrets) : refusee, rien ne sort.
    hostile["mode"] = True
    for tool in ("listSites", "listWifiBroadcasts"):
        args = {} if tool == "listSites" else {"path": {"siteId": SID}}
        raw = json.dumps(rpc(port, "tools/call", {"name": f"unifi_{tool}", "arguments": args}))
        if any(s in raw for s in SECRETS) or '"nested"' in raw:
            errors.append(f"{tool}: une reponse piegee a laisse passer un secret")
    hostile["mode"] = None
    # Ni ecriture ni outil inconnu ; chemin d'identifiant ferme.
    before = len(seen)
    for name, args in (("unifi_deleteSite", {}), ("unifi_listClients", {"path": {"siteId": "../../x"}}),
                       ("unifi_listClients", {"path": {"siteId": SID}, "query": {"limit": 1000}})):
        raw = json.dumps(rpc(port, "tools/call", {"name": name, "arguments": args}))
        if "error" not in raw.lower() and '"isError": true' not in raw:
            errors.append(f"{name} {args}: accepte")
    if [s for s in seen[before:] if s[0] != "GET"] or any("x" == p.rsplit("/", 1)[-1] for _, p, _ in seen[before:]):
        errors.append("une requete interdite est arrivee a UniFi")
    # TLS verifie : avec une autre CA, aucun appel n'atteint UniFi et la cle n'est pas envoyee.
    bad, bad_port = gateway(f"{work}/autre.crt"); procs.append(bad)
    for _ in range(100):
        time.sleep(0.2)
        try: rpc(bad_port, "tools/list"); break
        except OSError: pass
    before = len(seen)
    raw = json.dumps(rpc(bad_port, "tools/call", {"name": "unifi_listSites", "arguments": {}}))
    if len(seen) != before or any(s in raw for s in SECRETS):
        errors.append("TLS: un certificat non reconnu a ete accepte")
except Exception:
    for l in LOGS: print(open(l).read()[-1500:], file=sys.stderr)
    raise
    # Le nom attendu est verifie : une autre identite que unifi.local est refusee, meme avec la bonne autorite.
    wrong, wrong_port = gateway(f"{work}/ca.crt", ["autre.local"]); procs.append(wrong)
    for _ in range(100):
        time.sleep(0.2)
        try: rpc(wrong_port, "tools/list"); break
        except OSError: pass
    before = len(seen)
    raw = json.dumps(rpc(wrong_port, "tools/call", {"name": "unifi_listSites", "arguments": {}}))
    if len(seen) != before or any(s in raw for s in SECRETS):
        errors.append("TLS: un nom de serveur different de celui attendu a ete accepte")
finally:
    if errors:
        for l in LOGS: print("\n".join(ln[-260:] for ln in open(l).read().splitlines() if "tls" in ln.lower() or "certificate" in ln.lower())[-1500:], file=sys.stderr)
    for p in procs: p.terminate()
    server.shutdown(); shutil.rmtree(work, ignore_errors=True)
for e in errors: print("FAIL", e)
print(f"{LABEL}={'FAIL' if errors else 'PASS'} outils=6 lecture_seule=oui tls_verifie=oui secrets_filtres=oui (faux UniFi ; certificat reel du controleur NOT_PROVEN)")
sys.exit(1 if errors else 0)
PY
