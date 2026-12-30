#!/usr/bin/env python3
"""Importe les recettes par la passerelle MCP, avec le compte de la personne connectée (OAuth PKCE, aucune clé collée).

Profil par défaut `paul-agent` (variable MEALIE_PROFIL) : client Authentik `mcp-paul-agent`, rappel de bouclage
http://127.0.0.1:8459/callback (PLT-796). Un appel createRecipe par recette (nom, description, ingrédients et étapes en
texte brut ; la passerelle écrit l'objet schema.org). Idempotent (readRecipe d'abord), aucune suppression.
Profil `cuisine` : updateRecipe en plus ; son seul rappel est celui d'ai.smadja.dev, donc utilisable avec `start` et `run`.

  python3 -I mealie_mcp_import.py login 'recettes/*.json'
      ouvre la page de connexion dans le navigateur par défaut, attend le rappel sur 127.0.0.1:8459, importe.
      La personne se connecte et autorise elle-même ; aucun jeton n'est affiché ni écrit.
"""
import base64
import hashlib
import http.server
import json
import os
import secrets
import webbrowser
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mealie_import as mi  # noqa: E402

AK = os.environ.get("AUTHENTIK_URL", "https://auth.smadja.dev")
MCP_BASE = os.environ.get("MCP_BASE", "https://mcp.smadja.dev")
PROFILS = {
    "paul-agent": ("mcp-paul-agent", "http://127.0.0.1:8459/callback", "openid offline_access", "/paul-agent/mcp"),
    "cuisine": ("mcp-cuisine", "https://ai.smadja.dev/mcp/oauth/callback", "openid offline_access cuisine", "/cuisine/mcp"),
}
PROFIL = os.environ.get("MEALIE_PROFIL", "paul-agent")
CLIENT, REDIRECT, SCOPES, PATH = PROFILS[PROFIL]
UA = "mealie-mcp-import/1"


def b64(b):
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def post(url, data=None, headers=None, js=None):
    h = {"user-agent": UA, **(headers or {})}
    body = urllib.parse.urlencode(data).encode() if data is not None else json.dumps(js).encode()
    if js is not None:
        h.update({"content-type": "application/json", "accept": "application/json, text/event-stream"})
    if not url.startswith("https://"):  # seule la passerelle et Authentik en HTTPS : jamais file://
        raise SystemExit("adresse non HTTPS refusée")
    try:
        # nosemgrep: dynamic-urllib-use-detected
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
        st, txt, hd = post(MCP_BASE + PATH, headers=h,
                           js={"jsonrpc": "2.0", "id": self.rid, "method": method, "params": params})
        self.sid = self.sid or hd.get("mcp-session-id")
        data = [x[5:].strip() for x in txt.splitlines() if x.startswith("data:")]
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


def authorize_url():
    verifier, state = b64(secrets.token_bytes(32)), secrets.token_hex(8)
    q = urllib.parse.urlencode({"response_type": "code", "client_id": CLIENT, "redirect_uri": REDIRECT, "scope": SCOPES,
                                "state": state, "code_challenge": b64(hashlib.sha256(verifier.encode()).digest()),
                                "code_challenge_method": "S256"})
    return f"{AK}/application/o/authorize/?{q}", verifier, state


def wait_code(state, timeout=300):
    """Écoute une seule fois sur le rappel de bouclage ; ne garde que le code dont l'état correspond."""
    got = {}
    port = urllib.parse.urlparse(REDIRECT).port

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            if q.get("state", [""])[0] == state and "code" in q:
                got["code"] = q["code"][0]
            self.send_response(200)
            self.send_header("content-type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write("Connexion reçue. Tu peux fermer cet onglet.".encode())

        def log_message(self, *a):
            pass

    srv = http.server.HTTPServer(("127.0.0.1", port), H)
    srv.timeout = 5
    t = threading.Timer(timeout, srv.server_close)
    t.start()
    try:
        while "code" not in got:
            srv.handle_request()
    except (OSError, ValueError):
        pass
    t.cancel()
    return got.get("code")


def exchange(code, verifier):
    s, txt, _ = post(f"{AK}/application/o/token/", data={"grant_type": "authorization_code", "code": code,
                     "client_id": CLIENT, "redirect_uri": REDIRECT, "code_verifier": verifier})
    return (json.loads(txt) if s == 200 else {}).get("access_token"), s


def as_strings(patch):
    """createRecipe de la route paul-agent : ingrédients et étapes en texte brut."""
    return {"name": patch["name"], "description": patch["description"], "recipeYield": patch["recipeYield"],
            "recipeIngredient": [i["note"] for i in patch["recipeIngredient"]],
            "recipeInstructions": [i["text"] for i in patch["recipeInstructions"]]}


def importer(tok, files):
    m = Mcp(tok)
    _, b = m.call_raw("tools/list", {})
    names = [t["name"] for t in (b or {}).get("result", {}).get("tools", [])]
    pick = lambda n: next((x for x in names if x.endswith(n)), None)
    need = {n: pick(n) for n in ("readRecipe", "createRecipe")}
    update = pick("updateRecipe") if PROFIL == "cuisine" else None
    search = pick("searchRecipes")
    if not all(need.values()):
        sys.exit(f"outils absents : {[n for n, v in need.items() if not v]} ; présents : {sorted(names)}")
    stats = {"créées": 0, "ignorées": 0, "échecs": []}
    for r in mi.load(FILES):
        slug = mi.slugify(r["name"])
        ok, seen = m.tool(need["readRecipe"], {"path": {"slug": slug}})
        if len(stats["échecs"]) + stats["créées"] + stats["ignorées"] < 2:
            print("sonde readRecipe :", ok, seen[:160].replace("\n", " "), flush=True)  # aucun secret : texte de recette ou d'erreur
        ok = ok and f'"slug":"{slug}"' in seen.replace(" ", "")  # un refus rendu comme contenu ne prouve pas l'existence
        if not ok and search:  # le slug de Mealie peut différer du nôtre : on vérifie aussi le nom exact
            found, txt = m.tool(search, {"query": {"search": r["name"][:200]}})
            ok = found and json.dumps(r["name"], ensure_ascii=False)[1:-1] in txt.replace('\\"', '"').replace("\\u0153", "œ")
        if ok:
            stats["ignorées"] += 1
            continue
        patch, _ = mi.build_patch(r)
        why = ""
        if update:
            ok, txt = m.tool(need["createRecipe"], {"body": {"name": r["name"]}})
            got = txt.strip().strip('"')
            slug = got if ok and got and all(c.isalnum() or c in "-_" for c in got) else slug
            ok = ok and m.tool(update, {"path": {"slug": slug}, "body": patch})[0]
        else:
            ok, why = m.tool(need["createRecipe"], {"body": as_strings(patch)})
        if ok:
            stats["créées"] += 1
        else:
            stats["échecs"].append(r["name"]); print("échec :", r["name"][:40], why[:200].replace("\n", " "), flush=True)
    print(json.dumps(stats, ensure_ascii=False))
    return 1 if stats["échecs"] else 0


def controler(tok, files):
    """Lecture seule : compte les recettes, repère les doublons de nom, contrôle trois échantillons."""
    m = Mcp(tok)
    _, b = m.call_raw("tools/list", {})
    names = [t["name"] for t in (b or {}).get("result", {}).get("tools", [])]
    pick = lambda n: next((x for x in names if x.endswith(n)), None)
    rs = mi.load(files)
    seen, dups, missing, slugs = 0, [], [], {}
    for r in rs:
        ok, txt = m.tool(pick("searchRecipes"), {"query": {"search": r["name"][:200], "perPage": 20}})
        try:
            items = json.loads(txt).get("items", [])
        except ValueError:
            items = []
        same = [i for i in items if i.get("name") == r["name"]]
        seen += bool(same)
        if not same:
            missing.append(r["name"])
        if len(same) > 1:
            dups.append((r["name"], [i.get("slug") for i in same]))
        if same:
            slugs[r["name"]] = same[0].get("slug")
    for q in ("SÉANCE", "seance", "batch"):
        _, t = m.tool(pick("searchRecipes"), {"query": {"search": q, "perPage": 20}})
        try:
            print(q, [(i.get("name")[:45], i.get("slug")[:40]) for i in json.loads(t).get("items", [])], flush=True)
        except ValueError:
            print(q, t[:150])
    print(json.dumps({"attendues": len(rs), "présentes": seen, "absentes": missing, "doublons": dups}, ensure_ascii=False))
    pool = [r for r in rs if r["name"] in slugs]
    for r in [pool[0], next(x for x in pool if x["name"].startswith("SÉANCE BATCH 2")), pool[-1]]:
        patch, _ = mi.build_patch(r)
        ok, txt = m.tool(pick("readRecipe"), {"path": {"slug": slugs[r["name"]]}})
        d = json.loads(txt) if ok else {}
        ing, steps = d.get("recipeIngredient") or [], d.get("recipeInstructions") or []
        print(json.dumps({"recette": r["name"][:50],
                          "ingrédients": f"{len(ing)}/{len(patch['recipeIngredient'])}",
                          "étapes": f"{len(steps)}/{len(patch['recipeInstructions'])}",
                          "étiquettes_dans_description": "Étiquettes :" in (d.get("description") or ""),
                          "bac_cité": any("bac" in (x.get("text") or "").lower() for x in steps)}, ensure_ascii=False))
    return 1 if missing or dups else 0


FILES = []

if __name__ == "__main__":
    if sys.argv[1:2] not in (["login"], ["verify"]) or len(sys.argv) < 3:
        sys.exit(__doc__)
    FILES = sys.argv[2:]
    mi.load(FILES)  # échoue tôt sur un fichier invalide
    url, verifier, state = authorize_url()
    webbrowser.open(url)
    print("Page de connexion ouverte ; en attente de l'autorisation (5 min au plus).", flush=True)
    code = wait_code(state)
    if not code:
        sys.exit("aucun rappel reçu")
    token, status = exchange(code, verifier)
    if not token:
        sys.exit(f"échange du code refusé ({status})")
    sys.exit((controler if sys.argv[1] == "verify" else importer)(token, FILES))
