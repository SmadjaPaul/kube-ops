"""Serveur MCP « vie courante » : calculs, clé, pages et refus, contre un Sure fictif. PASS = contrat respecté."""
import datetime as dt, importlib.util, json, sys, threading, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("v", "k8s/applications/platform/mcp-gateway/vie-courante/vie_courante_mcp.py")
v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
CLE, AUJ = "a" * 64, dt.date.today()
fails, vues, etat = [], [], {"code": 200, "mois": 24, "pages": None, "lent": 0}


def check(ok, msg):
    if not ok: fails.append(msg)


def depenses():
    return [{"id": f"op{i}", "date": v.echeances.plus_mois(AUJ, -i).isoformat(), "amount": "-€12.99" if i else "-€15.99", "currency": "EUR",
             "name": "VIDEO FICTIVE", "classification": "expense", "account": {}, "tags": []} for i in range(etat["mois"])]


class Sure(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do_GET(self):
        u = urlsplit(self.path); q = {k: x[0] for k, x in parse_qs(u.query).items()}
        vues.append((u.path, q, self.headers.get("X-Api-Key")))
        time.sleep(etat["lent"])
        ops, n = depenses(), int(q["page"])
        corps = json.dumps({"transactions": ops[(n - 1) * 10:n * 10], "pagination": {
            "page": n, "per_page": 10, "total_count": len(ops), "total_pages": etat["pages"] or -(-len(ops) // 10)}}).encode()
        self.send_response(etat["code"])
        if etat["code"] == 302: self.send_header("Location", "/ailleurs?page=1")
        self.send_header("Content-Length", str(len(corps))); self.end_headers(); self.wfile.write(corps)


def sert(h):
    s = ThreadingHTTPServer(("127.0.0.1", 0), h); threading.Thread(target=s.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{s.server_port}"


amont = sert(Sure)
base = sert(v.handler(v.Sure(amont)))
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def post(chemin, methode, params=None, cle=None, brut=None, mid=1):
    corps = brut or json.dumps({"jsonrpc": "2.0", "id": mid, "method": methode, "params": params or {}}).encode()
    try:
        with opener.open(urllib.request.Request(base + chemin, corps, {"X-Api-Key": cle} if cle else {}), timeout=10) as x:
            return x.status, json.loads(x.read() or b"null")
    except urllib.error.HTTPError as x: return x.code, None


def outil(chemin, nom, args, cle=None):
    r = post(chemin, "tools/call", {"name": nom, "arguments": args}, cle)[1]["result"]
    t = r["content"][0]["text"]
    return ("REFUS", t) if r.get("isError") else ("OK", json.loads(t))


abo = lambda args={}, cle=CLE: outil("/abonnements/mcp", "analyser_abonnements", args, cle)
ech = lambda args: outil("/echeances/mcp", "calculer_echeances", args)

for chemin, nom in (("/abonnements/mcp", "analyser_abonnements"), ("/echeances/mcp", "calculer_echeances"), ("/gain/mcp", "comparer_options")):
    check([t["name"] for t in post(chemin, "tools/list")[1]["result"]["tools"]] == [nom], f"{chemin} : un seul outil")
    check(post(chemin, "initialize", {"protocolVersion": "2025-06-18"})[1]["result"]["protocolVersion"] == "2025-06-18", "initialize")
    check(post(chemin, "notifications/initialized", mid=None)[0] == 202, "notification 202")
    check(outil(chemin, "autre", {})[0] == "REFUS", "outil inconnu")
check(post("/mcp", "ping")[0] == 404 and post("/echeances/mcp", "", brut=b"{")[0] == 400, "chemin et JSON refusés")
check("error" in post("/echeances/mcp", "", brut=b"[1]")[1], "lot refusé")
check(post("/echeances/mcp", "", brut=b"x" * 70000)[0] == 413, "corps trop grand")

s, r = abo()
check(s == "OK" and r["lignes"][0]["periode"] == "mensuel" and r["lignes"][0]["paiements_vus"] == 24, f"abonnement mensuel sur trois pages : {r}")
check(s == "OK" and r["lignes"][0]["hausse"]["surcout_par_an"] == 36 and r["total_par_an"] == {"EUR": 191.88}, "hausse et total")
check(len(vues) == 3 and {x[0] for x in vues} == {"/api/v1/transactions"} and {x[2] for x in vues} == {CLE}, "lectures attendues, clé de la personne")
check(all(x[1]["type"] == "expense" and x[1]["start_date"] == v.echeances.plus_mois(AUJ, -25).isoformat() for x in vues), "25 mois de dépenses")
etat["mois"] = 6
check("13 mois" in abo({"mois": 6})[1].get("limite", ""), "historique court signalé")
vues.clear()
for mauvaise in (None, "", "A" * 64, "a" * 63, "a" * 64 + "x"):
    check(abo(cle=mauvaise)[0] == "REFUS", f"clé refusée : {mauvaise}")
check(not vues, "aucun appel sans clé valable")
for args in ({"mois": 1}, {"mois": 99}, {"mois": True}, {"mois": "25"}, {"url": "x"}):
    check(abo(args)[0] == "REFUS" and not vues, f"arguments refusés : {args}")
etat["pages"] = 61; check("Trop" in abo()[1] and len(vues) == 1, "trop de pages : refus, jamais un résultat partiel"); etat["pages"] = None
for code in (401, 500, 302):
    etat["code"] = code; vues.clear(); s, r = abo()
    check(s == "REFUS" and CLE not in r and {x[0] for x in vues} == {"/api/v1/transactions"}, f"Sure {code}")
etat["code"] = 200
v.DELAI, vues[:] = 0, []; check("moins de mois" in abo()[1] and not vues, "délai global")
v.DELAI, etat["lent"] = 0.2, 0.5; check("moins de mois" in abo()[1], "page coupée par le délai"); v.DELAI, etat["lent"] = 15, 0
check("ne répond pas" in v.rpc(v.OUTILS["/abonnements/mcp"], v.Sure("http://127.0.0.1:1"), CLE, {"id": 1, "method": "tools/call", "params": {
    "name": "analyser_abonnements"}}, AUJ)["result"]["content"][0]["text"], "Sure éteint")

vues.clear()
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
check(not vues, "les échéances ne lisent pas Sure")


def calcul(*ops):  # (date, centimes), un seul marchand fictif
    return v.abonnements.analyser({"transactions": [{"id": str(i), "classification": "expense", "date": str(d), "amount": f"{c / 100:.2f} €",
                                                    "currency": "EUR", "name": "Marchand fictif"} for i, (d, c) in enumerate(ops)]})


D, an = v.dt.date(2025, 1, 6), [(v.dt.date(2025, 12, 10), 6990), (v.dt.date(2026, 12, 10), 6990)]
r = calcul(*[(D + v.dt.timedelta(days=28 * i), 999) for i in range(13)])
check([x["periode"] for x in r["lignes"]] == ["toutes les 4 semaines"] and r["total_par_an"] == {"EUR": 129.87}, f"tous les 28 jours : {r}")
r = calcul(*an, (v.dt.date(2026, 5, 3), 2300))
check(not r["lignes"] and len(r["a_confirmer"]) == 1, f"annuel parmi d'autres achats : {r}")
r = calcul(*an, (v.dt.date(2026, 12, 12), 6990))
check(r["total_par_an"] == {"EUR": 69.9} and len(r["doubles_prelevements"]) == 1, f"annuel prélevé deux fois : {r}")
r = calcul(*[(v.dt.date(2026, m, 5), 6000 + 137 * m * (-1) ** m) for m in range(1, 13)], (v.dt.date(2026, 7, 20), 14000))
check([(x["genre"], x["paiements_vus"]) for x in r["lignes"]] == [("facture", 12)], f"facture et régularisation : {r}")
r = calcul(*[(D + v.dt.timedelta(days=i % 700), 150 + i % 3) for i in range(601)])
check(not r["lignes"] and r["non_analyses"][0]["achats"] == 601, "trop d'achats : dit, pas calculé")


# PLT-1197 : les cas de po. Temps à 20 €/h, livraison sans trajet.
def opt(mode, prix=None, frais=0, minutes=0, km=0, **plus):
    o = {"nom": mode, "mode": mode, "frais": frais, "minutes": minutes, "km": km, **plus}
    return o if prix is None else {**o, "prix": prix}


def gagnant(*options, **args):
    s, r = outil("/gain/mcp", "comparer_options", {"options": list(options), **args})
    check(s == "OK", f"calcul refusé : {r}")
    return r


livre = opt("livraison", 80)
r = gagnant(livre, opt("drive", 78, minutes=30, km=5, cout_km=0.3))
check(r["meilleure"] == "livraison" and r["classement"][1]["total"] == 89.5, f"livraison gagnante : {r}")
r = gagnant(opt("livraison", 95), opt("drive", 70, minutes=30, km=5, cout_km=0.3), opt("rayons", 68, minutes=75, km=5, cout_km=0.3))
check(r["meilleure"] == "drive" and [x["mode"] for x in r["classement"]] == ["drive", "rayons", "livraison"]
      and "au total" in r["explication"], f"drive gagnant : {r}")
r = gagnant(opt("livraison", 120), opt("drive", 110, minutes=30), opt("rayons", 80, minutes=75))
check(r["meilleure"] == "rayons" and r["classement"][0]["detail"] == {"prix": 80, "frais": 0, "trajet": 0, "temps": 25}, f"rayons gagnants : {r}")
r = gagnant(opt("rayons", 60, minutes=60), opt("drive", 70, minutes=30), opt("livraison", 80))
check([x["mode"] for x in r["classement"]] == ["livraison", "drive", "rayons"] and "bouger le moins" in r["explication"], f"égalité : {r}")
r = gagnant(livre, opt("drive", minutes=30), {"nom": "Marché", "mode": "rayons", "prix": 1, "frais": 0, "minutes": 5, "km": 3})
check(r["meilleure"] == "livraison" and [x["manque"] for x in r["inconnues"]] == [["prix"], ["cout_km"]] and "Marché" in r["explication"],
      f"prix manquant : {r}")
r = gagnant(opt("livraison"), opt("drive"))
check(r["meilleure"] is None and not r["classement"] and len(r["inconnues"]) == 2, f"rien de chiffré : {r}")
# 70 € de stock et 18 € de trajet : il faut plus de 25,7 % d'écart.
for prix, mode in ((51.99, "drive"), (52.01, "livraison")):
    check(gagnant(opt("livraison", 70), opt("drive", prix, minutes=54))["meilleure"] == mode, f"seuil du stock : {prix}")
# Le stock sort du panier livré : il passe sous le seuil et paie 3,99 € de frais, ce qui annule l'écart.
r = gagnant(opt("livraison", 100), opt("drive", 99, frais=3.99, minutes=0))
check(r["meilleure"] == "livraison" and r["classement"][1]["total"] == 102.99, f"frais du reste livré : {r}")
check(gagnant(opt("livraison", 80), opt("drive", 70, minutes=30), valeur_heure=30)["meilleure"] == "livraison", "valeur de l'heure réglable")
r = gagnant(opt("actuel", 600), opt("changement", 480, frais=30, minutes=45))
check(r["meilleure"] == "changement" and r["classement"][0]["total"] == 525, f"contrat : {r}")
for args in ({}, {"options": [livre]}, {"options": [livre, opt("drive", -1)]}, {"options": [livre, opt("drive", True)]},
             {"options": [livre, opt("drive", "70")]}, {"options": [livre, opt("drive", float("nan"))]},
             {"options": [livre, opt("drive", float("inf"))]}, {"options": [livre, opt("avion", 1)]}, {"options": [livre, livre], "valeur_heure": -1}):
    check(outil("/gain/mcp", "comparer_options", args)[0] == "REFUS", f"comparaison refusée : {args}")
check(not vues, "la comparaison ne lit pas Sure")


fiche = {"tva": "trimestrielle", "reel_simplifie_2026": True, "urssaf": "mensuelle", "cfe_acompte": False, "cra": ["Portail A", "Portail B"]}
s, r = ech({"genre": "freelance", "jour": "2027-01-01", "freelance": fiche})
d = {e["repere"].removeprefix("echeance:freelance:"): e["echeance"] for e in r["echeances"]}
check(s == "OK" and not r["a_completer"], f"fiche freelance complète : {r['a_completer']}")
check({k: d.get(k) for k in ("tva-ca12:2026", "tva:2027-t1", "tva:2027-t3", "urssaf:2027-01", "urssaf:2026-12", "cfe:2027",
                             "cra-facture:2027-01", "facture-electronique:emission")}
      == {"tva-ca12:2026": "2027-05-04", "tva:2027-t1": "2027-04-15", "tva:2027-t3": "2027-10-15", "urssaf:2027-01": "2027-02-28",
          "urssaf:2026-12": "2027-01-31", "cfe:2027": "2027-12-15", "cra-facture:2027-01": "2027-01-29",
          "facture-electronique:emission": "2027-09-01"}, f"dates freelance : {d}")
check("tva:2026-t4" not in d and "cfe-acompte:2027" not in d and max(d.values()) <= "2028-01-01", "ni T4 2026, ni acompte, ni au-delà d'un an")
s, r = ech({"genre": "freelance", "jour": "2027-01-01", "freelance": {}})
check(s == "OK" and {q["sujet"] for q in r["a_completer"]} == {"reel_simplifie_2026", "tva", "urssaf", "cra"}, "fiche vide = questions")
check(not any(e["repere"].startswith(("echeance:freelance:tva", "echeance:freelance:urssaf")) for e in r["echeances"]), "aucune fréquence inventée")
s, r = ech({"genre": "freelance", "jour": "2027-01-01", "freelance": {"tva": "mensuelle", "reel_simplifie_2026": False, "urssaf": "trimestrielle", "cra": []}})
d = {e["repere"].removeprefix("echeance:freelance:"): e["echeance"] for e in r["echeances"]}
check(d.get("tva:2026-12") == "2027-01-15" and d.get("urssaf:2026-t4") == "2027-01-31" and "tva-ca12:2026" not in d, f"mensuel : {d}")
s, r = ech({"genre": "freelance", "jour": "2027-01-01", "freelance": {"tva": "trimestrielle"}})
check(not any(e["repere"].endswith("2026-t4") and ":tva:" in e["repere"] for e in r["echeances"]), "pas de CA3 2026 avant la réponse")
s, r = ech({"genre": "freelance", "jour": "2027-04-20", "freelance": {"tva": "franchise", "reel_simplifie_2026": True}})
e = {x["repere"].removeprefix("echeance:freelance:"): x for x in r["echeances"]}
check("tva-ca12:2026" in e and e["revenus:2027"]["statut"] == "en_retard" and e["revenus:2027"]["glissante"], "franchise : CA12 gardée ; retard visible")
print("VIE_COURANTE_MCP=" + ("FAIL " + "; ".join(fails) if fails else "PASS"))
sys.exit(bool(fails))
