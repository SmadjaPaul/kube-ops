"""Serveur MCP « vie courante » : calculs et refus. PASS = contrat respecté."""
import importlib.util, json, sys, threading, urllib.error, urllib.request
from http.server import ThreadingHTTPServer

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("v", "k8s/applications/platform/mcp-gateway/vie-courante/vie_courante_mcp.py")
v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
fails = []


def check(ok, msg):
    if not ok: fails.append(msg)


def sert(h):
    s = ThreadingHTTPServer(("127.0.0.1", 0), h); threading.Thread(target=s.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{s.server_port}"


base = sert(v.Handler)
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def post(chemin, methode, params=None, brut=None, mid=1):
    corps = brut or json.dumps({"jsonrpc": "2.0", "id": mid, "method": methode, "params": params or {}}).encode()
    try:
        with opener.open(urllib.request.Request(base + chemin, corps), timeout=10) as x:
            return x.status, json.loads(x.read() or b"null")
    except urllib.error.HTTPError as x: return x.code, None


def outil(chemin, nom, args):
    r = post(chemin, "tools/call", {"name": nom, "arguments": args})[1]["result"]
    t = r["content"][0]["text"]
    return ("REFUS", t) if r.get("isError") else ("OK", json.loads(t))


ech = lambda args: outil("/echeances/mcp", "calculer_echeances", args)

for chemin, nom in (("/echeances/mcp", "calculer_echeances"),):
    check([t["name"] for t in post(chemin, "tools/list")[1]["result"]["tools"]] == [nom], f"{chemin} : un seul outil")
    check(post(chemin, "initialize", {"protocolVersion": "2025-06-18"})[1]["result"]["protocolVersion"] == "2025-06-18", "initialize")
    check(post(chemin, "notifications/initialized", mid=None)[0] == 202, "notification 202")
    check(outil(chemin, "autre", {})[0] == "REFUS", "outil inconnu")
check(post("/mcp", "ping")[0] == 404 and post("/echeances/mcp", "", brut=b"{")[0] == 400, "chemin et JSON refusés")
check("error" in post("/echeances/mcp", "", brut=b"[1]")[1], "lot refusé")
check(post("/echeances/mcp", "", brut=b"x" * 70000)[0] == 413, "corps trop grand")

s, r = ech({"genre": "voiture", "jour": "2027-01-01", "voiture": {"nom": "Auto fictive", "mise_en_circulation": "2020-03-10",
                                                               "controles": [{"date": "2026-03-01", "resultat": "favorable"}]}})
check(s == "OK" and any(e["repere"] == "echeance:voiture:auto-fictive:controle-technique" and e["echeance"] == "2028-02-29" for e in r["echeances"]), f"contrôle technique : {r}")
s, r = ech({"genre": "sante", "sante": {"naissance": "1970-05-05", "dernieres": {"dtcap": None}, "suivis": [{"titre": "Dentiste"}]}})
check(s == "OK" and any(q["sujet"] == "colorectal" for q in r["a_completer"]), "clé absente = question")
check(ech({"genre": "sante", "jour": "2027-01-01", "sante": {"naissance": "1900-01-01"}})[0] == "OK", "plus de rappel dTcaP après 125 ans")
s, r = ech({"genre": "objet", "jour": "2027-01-01", "objet": {"nom": "Cafetière", "entretiens": [
    {"titre": "Détartrer", "tous_les_jours": 90, "notice": "Notice fictive", "page": 12, "dernier": "2026-12-01"}]}})
check(s == "OK" and r["echeances"][0]["tache"]["due_date"] == "2027-03-01T08:00:00Z" and r["echeances"][0]["tache"]["repeat_after"] == 7776000, "tâche prête")
for args in ({}, {"genre": "sante"}, {"genre": "autre"}, {"genre": "objet", "objet": {"nom": "x"}, "voiture": {"nom": "y", "mise_en_circulation": "2020-01-01"}},
             {"genre": "sante", "sante": {"naissance": "05/05/1970"}}, {"genre": "sante", "sante": {"naissance": "1970-05-05", "derniers": {}}},
             {"genre": "sante", "sante": {"naissance": "1970-05-05", "dernieres": {"dtcp": None}}}, {"genre": "objet", "objet": {"nom": "x" * 201}},
             {"genre": "objet", "objet": {"nom": "x", "entretiens": [{"titre": "a", "tous_les_jours": 0}]}}):
    check(ech(args)[0] == "REFUS", f"fiche refusée : {args}")
s, r = ech({"genre": "sante", "sante": {"naissance": "1990-01-01", "depistages": ["col"], "dernieres": {"col": "2025-01-01"}}})
check(s == "REFUS" and "HPV" in r, "examen du col demandé")
print("VIE_COURANTE_MCP=" + ("FAIL " + "; ".join(fails) if fails else "PASS"))
sys.exit(bool(fails))
