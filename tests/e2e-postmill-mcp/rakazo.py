"""PLT-1085 : la route paul-agent-postmill du depot, jouee par la vraie passerelle epinglee.

Usage : rakazo.py <image agentgateway> <config.yaml>. Exige Docker sur Linux (--network host), jamais sur le Mac.
Seuls changent dans la route : la source des cles publiques OAuth (emetteur de test local, meme issuer, meme
audience), l'adresse de Postmill (amont MCP factice) et le fichier de cle (valeur tiree au hasard).
Aucun secret reel, aucun service reel.
"""

import base64
import copy
import json
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import yaml

ROUTE = "paul-agent-postmill"
CLIENT = "mcp-paul-agent-postmill"
ISSUER = "https://auth.smadja.dev/application/o/{}/"
PUBLIC_URL = "https://images.example.com/a.png"
DRAFT = {"socialPost": [{"type": "draft"}]}
# Liste revue, ecrite ici : elle ne se deduit pas de la configuration verifiee.
ADMITTED = {
    **{
        name: {}
        for name in [
            "integrationList",
            "integrationSchema",
            "listPosts",
            "getPost",
            "analyticsOverview",
            "analyticsPost",
            "bestTime",
            "recommendations",
            "watchlist",
            "filesSearch",
            "generatePostContent",
            "generateImageTool",
            "brandProfile",
            "brandMemorySearch",
            "campaignDashboard",
            "campaignCreate",
            "runContentPipeline",
            "designerDesign",
        ]
    },
    "campaignTag": {"action": "tag", "entityType": "post"},
    "integrationSchedulePostTool": DRAFT,
}
EXCLUDED = [
    "deletePost",
    "approveDraft",
    "publishPost",
    "reschedulePost",
    "commentReply",
    "triggerTool",
    "campaignUpdate",
    "stockSearch",
    "ask_postmill",
    "uploadFromUrlTool",
]
# (outil, arguments, motif du refus attendu) : les refus de la garde des brouillons.
GUARDED = [
    *(
        ("designerDesign", arguments, "creates a new design only")
        for arguments in ({"designId": "x"}, {"doc": {"src": PUBLIC_URL}}, {"doc": '{"src":"x"}'})
    ),
    ("campaignTag", {"action": "untag", "entityType": "post"}, "only attaches a post"),
    ("campaignTag", {"action": "tag", "entityType": "file"}, "only attaches a post"),
    ("campaignCreate", {"utmEnabled": True}, "does not take utmEnabled"),
    ("integrationSchedulePostTool", {"socialPost": [{"type": "now"}]}, "only drafts"),
    (
        "integrationSchedulePostTool",
        {"socialPost": [{"type": "draft"}, {"type": "schedule"}]},
        "only drafts",
    ),
    # Postmill reconvertit une chaine JSON en tableau : la garde doit la refuser. Sur une chaine, l'expression
    # echoue et la passerelle ferme (autre motif).
    ("integrationSchedulePostTool", {"socialPost": '[{"type": "now"}]'}, "guardrail check failed"),
    ("integrationSchedulePostTool", {"socialPost": '[{"type": "draft"}]'}, "guardrail check failed"),
    ("integrationSchedulePostTool", {"socialPost": [{}]}, "only drafts"),
    ("integrationSchedulePostTool", {"socialPost": [{"type": "Draft"}]}, "only drafts"),
    ("integrationSchedulePostTool", {"socialPost": []}, "only drafts"),
]
RECEIVED = []  # (outil, arguments, en-tete Authorization) recus par l'amont factice


class Upstream(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "id" not in message:
            self.send_response(202)
            self.end_headers()
            return
        method, result = message["method"], {}
        if method == "initialize":
            result = {
                "protocolVersion": message["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "factice", "version": "1"},
            }
        elif method == "tools/list":
            result = {
                "tools": [
                    {"name": n, "inputSchema": {"type": "object"}}
                    for n in [*ADMITTED, *EXCLUDED]
                ]
            }
        elif method == "tools/call":
            params = message["params"]
            RECEIVED.append(
                (
                    params["name"],
                    params.get("arguments"),
                    self.headers.get("Authorization"),
                )
            )
            result = {"content": [{"type": "text", "text": "ok"}]}
        body = json.dumps(
            {"jsonrpc": "2.0", "id": message["id"], "result": result}
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def openssl(*args, data=None):
    return subprocess.run(
        ["openssl", *args], input=data, capture_output=True, check=True
    ).stdout


def new_key(path):
    openssl("genrsa", "-out", str(path), "2048")
    return path


def jwks(key):
    modulus = openssl("rsa", "-in", str(key), "-noout", "-modulus").decode()
    raw = bytes.fromhex(modulus.strip().split("=", 1)[1])
    return {
        "keys": [
            {
                "kty": "RSA",
                "kid": "banc",
                "alg": "RS256",
                "use": "sig",
                "n": b64(raw),
                "e": "AQAB",
            }
        ]
    }


def token(key, client=CLIENT, **changes):
    claims = {
        "iss": ISSUER.format(client),
        "aud": client,
        "sub": "banc",
        "exp": int(time.time()) + 600,
        **changes,
    }
    header = {"alg": "RS256", "kid": "banc", "typ": "JWT"}
    signed = ".".join(
        b64(json.dumps(part).encode())
        for part in (header, {k: v for k, v in claims.items() if v is not None})
    )
    signature = openssl("dgst", "-sha256", "-sign", str(key), data=signed.encode())
    return f"{signed}.{b64(signature)}"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def rpc(url, bearer, method, params):
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2025-06-18",
    }
    if bearer:
        headers["Authorization"] = f"Bearer {bearer}"
    body = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
    request = urllib.request.Request(url, json.dumps(body).encode(), headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            status, text = response.status, response.read().decode()
    except urllib.error.HTTPError as error:
        status, text = error.code, error.read().decode()
    raw = next(
        (line[5:] for line in text.splitlines() if line.startswith("data:")), text
    )
    try:
        return status, json.loads(raw), text
    except ValueError:
        return status, {}, text


def render(config, work, port, upstream):
    """La seule route paul-agent-postmill de la configuration, avec les trois substitutions du banc."""
    cfg = copy.deepcopy(config)
    listener = cfg["binds"][0]["listeners"][0]
    route = copy.deepcopy(next(r for r in listener["routes"] if r["name"] == ROUTE))
    listener["routes"] = [route]
    cfg["binds"][0]["port"] = port
    route["policies"]["mcpAuthentication"]["jwks"] = {"file": "/secrets/jwks.json"}
    (target,) = route["backends"][0]["mcp"]["targets"]
    target["mcp"]["host"] = f"http://127.0.0.1:{upstream}/mcp"
    target["policies"]["backendAuth"]["key"]["value"] = {"file": "/secrets/api-key"}
    path = work / f"{port}.yaml"
    path.write_text(yaml.safe_dump(cfg, sort_keys=False, width=100000))
    path.chmod(0o644)
    return path


def play(image, config, work, upstream, key, other_key, upstream_key):
    """Joue tous les cas sur une passerelle neuve et rend la liste des ecarts."""
    errors, port = [], free_port()
    path = render(config, work, port, upstream)
    name = f"banc-rakazo-{secrets.token_hex(4)}"
    subprocess.run(
        [
            *("docker", "run", "-d", "--name", name, "--network", "host"),
            *("-v", f"{path}:/config/config.yaml:ro"),
            *("-v", f"{work}/secrets:/secrets:ro"),
            *(image, "-f", "/config/config.yaml"),
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    url = f"http://127.0.0.1:{port}/{ROUTE}/mcp"
    good = token(key)
    try:
        for _ in range(60):
            try:
                rpc(url, good, "tools/list", {})
                break
            except OSError:
                time.sleep(0.5)
        status, data, text = rpc(url, good, "tools/list", {})
        listed = {t["name"] for t in data.get("result", {}).get("tools", [])}
        expected = {f"postmill_{n}" for n in ADMITTED}
        if listed != expected:
            errors.append(
                f"liste : HTTP {status}, ecart {sorted(listed ^ expected)} {text[:300]}"
            )

        def call(tool, arguments, bearer=good):
            before = len(RECEIVED)
            status, data, text = rpc(
                url,
                bearer,
                "tools/call",
                {"name": f"postmill_{tool}", "arguments": arguments},
            )
            refused = (
                status >= 400
                or "error" in data
                or data.get("result", {}).get("isError") is True
            )
            return RECEIVED[before:], refused, status, text

        for tool, arguments in ADMITTED.items():
            received, refused, status, text = call(tool, arguments)
            if refused or received != [(tool, arguments, f"Bearer {upstream_key}")]:
                errors.append(f"admis non transmis : {tool} HTTP {status} {text[:300]}")
        for tool in EXCLUDED:
            # Arguments valides pour le televersement : seul le retrait de la liste le refuse.
            arguments = {"url": PUBLIC_URL} if tool == "uploadFromUrlTool" else {}
            received, refused, _, _ = call(tool, arguments)
            if received or not refused:
                errors.append(f"exclu non refuse : {tool}")
        for tool, arguments, reason in GUARDED:
            received, refused, _, text = call(tool, arguments)
            if received or not refused or reason not in text:
                errors.append(f"garde absente : {tool} {arguments} {text[:300]}")

        bad = {
            "absent": None,
            "autre client": token(key, client="mcp-paul-agent"),
            "autre audience": token(key, aud="mcp-paul-agent"),
            "autre emetteur": token(key, iss=ISSUER.format("mcp-paul-agent")),
            "signature inconnue": token(other_key),
            "expire": token(key, exp=int(time.time()) - 3600),
            "sans sub": token(key, sub=None),
        }
        for label, bearer in bad.items():
            received, _, status, _ = call("listPosts", {}, bearer)
            if received or status != 401:
                errors.append(f"jeton {label} : HTTP {status}, 401 attendu")
        if errors:
            logs = subprocess.run(
                ["docker", "logs", name], check=False, capture_output=True, text=True
            )
            print((logs.stdout + logs.stderr)[-3000:], file=sys.stderr)
    finally:
        subprocess.run(
            ["docker", "rm", "-f", name], check=False, stdout=subprocess.DEVNULL
        )
    return errors


def widened(config):
    """Contre-epreuve : la meme configuration avec un outil exclu ajoute a la liste."""
    cfg = copy.deepcopy(config)
    routes = cfg["binds"][0]["listeners"][0]["routes"]
    route = copy.deepcopy(next(r for r in routes if r["name"] == ROUTE))
    routes[:] = [route]
    rules = route["policies"]["mcpAuthorization"]["rules"]
    last = '"integrationSchedulePostTool"]'
    assert sum(r["allow"].count(last) for r in rules) == 1, (
        "regle d'ecriture introuvable"
    )
    for rule in rules:
        rule["allow"] = rule["allow"].replace(
            last, '"integrationSchedulePostTool", "deletePost"]'
        )
    return cfg


def main():
    image, source = sys.argv[1:3]
    config = yaml.safe_load(Path(source).read_text())
    server = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        work.chmod(0o755)
        (work / "secrets").mkdir(mode=0o755)
        key, other_key = new_key(work / "cle.pem"), new_key(work / "autre.pem")
        upstream_key = secrets.token_hex(24)
        for filename, content in (
            ("jwks.json", json.dumps(jwks(key))),
            ("api-key", upstream_key),
        ):
            (work / "secrets" / filename).write_text(content)
            (work / "secrets" / filename).chmod(0o644)
        args = (work, server.server_address[1], key, other_key, upstream_key)
        errors = play(image, config, *args)
        print("== Contre-epreuve : deletePost ajoute a la liste (echec attendu)")
        counter = play(image, widened(config), *args)
        for line in counter:
            print("attendu :", line)
        if not any("exclu non refuse : deletePost" in e for e in counter) or not any(
            e.startswith("liste :") for e in counter
        ):
            errors.append("contre-epreuve : un outil exclu ajoute n'est pas detecte")
    server.shutdown()
    for error in errors:
        print("FAIL", error)
    print(f"BANC_RAKAZO={'FAIL' if errors else 'PASS'}")
    sys.exit(bool(errors))


if __name__ == "__main__":
    main()
