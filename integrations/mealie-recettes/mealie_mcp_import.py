#!/usr/bin/env python3
"""Importe les recettes par la route MCP « cuisine » de la passerelle, avec le compte de la personne connectée.

Aucune clé collée : la personne se connecte et autorise elle-même dans son navigateur (Authentik, PKCE).

  1. python3 -I mealie_mcp_import.py start            affiche l'adresse d'autorisation ; garde le vérificateur PKCE (fichier 0600)
  2. la personne ouvre l'adresse, se connecte, autorise ; la page de rappel affiche une adresse contenant ?code=…
  3. python3 -I mealie_mcp_import.py run '<adresse de rappel>' 'recettes/*.json'
     échange le code, appelle tools/list, puis readRecipe → createRecipe → updateRecipe ; ne supprime rien ; aucun jeton affiché.
"""
import hashlib, base64, json, os, secrets, stat, sys, urllib.parse, urllib.request, urllib.error

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mealie_import as mi  # noqa: E402

AK = os.environ.get("AUTHENTIK_URL", "https://auth.smadja.dev")
MCP = os.environ.get("MCP_BASE", "https://mcp.smadja.dev") + "/cuisine/mcp"
CLIENT, REDIRECT, SCOPES = "mcp-cuisine", "https://ai.smadja.dev/mcp/oauth/callback", "openid offline_access cuisine"
STATE_FILE = os.path.join(os.environ.get("TMPDIR", "/tmp"), "mealie-mcp-pkce.json")
UA = "mealie-mcp-import/1"


def b64(b):
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def start():
    verifier, state = b64(secrets.token_bytes(32)), secrets.token_hex(8)
    fd = os.open(STATE_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, stat.S_IRUSR | stat.S_IWUSR)
    with os.fdopen(fd, "w") as f:
        json.dump({"verifier": verifier, "state": state}, f)
    q = urllib.parse.urlencode({"response_type": "code", "client_id": CLIENT, "redirect_uri": REDIRECT, "scope": SCOPES,
                                "state": state, "code_challenge": b64(hashlib.sha256(verifier.encode()).digest()),
                                "code_challenge_method": "S256"})
    print(f"{AK}/application/o/authorize/?{q}")


def post(url, data=None, headers=None, js=None):
    h = {"user-agent": UA, **(headers or {})}
    body = urllib.parse.urlencode(data).encode() if data is not None else json.dumps(js).encode()
    if js is not None:
        h.update({"content-type": "application/json", "accept": "application/json, text/event-stream"})
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=body, headers=h), timeout=90) as r:
            return r.status, r.read().decode(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(), e.headers


class Mcp:
    def __init__(self, tok):
        self.tok, self.rid, self.sid = tok, 0, None
        self.call_raw("initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
                                     "clientInfo": {"name": "mealie-mcp-import", "version": "1"}})

    def call_raw(self, method, params):
        self.rid += 1
        h = {"authorization": "Bearer " + self.tok}
        if self.sid:
            h["mcp-session-id"] = self.sid
        st, txt, hd = post(MCP, headers=h, js={"jsonrpc": "2.0", "id": self.rid, "method": method, "params": params})
        self.sid = self.sid or hd.get("mcp-session-id")
        data = [l[5:].strip() for l in txt.splitlines() if l.startswith("data:")]
        try:
            body = json.loads(data[-1] if data else txt)
        except ValueError:
            body = None
        return st, body

    def tool(self, name, args):
        st, b = self.call_raw("tools/call", {"name": name, "arguments": args})
        res = (b or {}).get("result", {})
        text = "".join(c.get("text", "") for c in res.get("content", []))
        return st < 400 and not (b or {}).get("error") and not res.get("isError"), text


def run(redirect_url, files):
    st = json.load(open(STATE_FILE))
    q = urllib.parse.parse_qs(urllib.parse.urlparse(redirect_url).query)
    if q.get("state", [""])[0] != st["state"] or "code" not in q:
        sys.exit("adresse de rappel invalide (état ou code absent)")
    s, txt, _ = post(f"{AK}/application/o/token/", data={"grant_type": "authorization_code", "code": q["code"][0],
                     "client_id": CLIENT, "redirect_uri": REDIRECT, "code_verifier": st["verifier"]})
    tok = (json.loads(txt) if s == 200 else {}).get("access_token")
    os.remove(STATE_FILE)
    if not tok:
        sys.exit(f"échange du code refusé ({s})")
    m = Mcp(tok)
    _, b = m.call_raw("tools/list", {})
    names = {t["name"]: t["name"] for t in (b or {}).get("result", {}).get("tools", [])}
    pick = lambda n: next((x for x in names if x.endswith(n)), None)
    need = {n: pick(n) for n in ("readRecipe", "createRecipe", "updateRecipe")}
    if not all(need.values()):
        sys.exit(f"outils absents : {[n for n, v in need.items() if not v]} ; présents : {sorted(names)}")
    stats = {"créées": 0, "ignorées": 0, "échecs": []}
    for r in mi.load(files):
        slug = mi.slugify(r["name"])
        ok, _ = m.tool(need["readRecipe"], {"path": {"slug": slug}})
        if ok:
            stats["ignorées"] += 1
            continue
        ok, txt = m.tool(need["createRecipe"], {"body": {"name": r["name"]}})
        if not ok:
            stats["échecs"].append((r["name"], "createRecipe"))
            continue
        got = txt.strip().strip('"')
        slug = got if got and all(c.isalnum() or c in "-_" for c in got) else slug
        patch, _ = mi.build_patch(r)
        ok, _ = m.tool(need["updateRecipe"], {"path": {"slug": slug}, "body": patch})
        if ok:
            stats["créées"] += 1
        else:
            stats["échecs"].append((r["name"], "updateRecipe"))
    print(json.dumps(stats, ensure_ascii=False))
    return 1 if stats["échecs"] else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["start"]:
        start()
    elif sys.argv[1:2] == ["run"] and len(sys.argv) >= 4:
        sys.exit(run(sys.argv[2], sys.argv[3:]))
    else:
        sys.exit(__doc__)
