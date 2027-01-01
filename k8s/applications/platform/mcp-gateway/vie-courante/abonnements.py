#!/usr/bin/env python3
"""Abonnements, hausses et doublons dans les opérations de Sure (PRD-246). Lecture seule, aucun réseau.

Entrée (stdin) : la réponse de `listTransactions`, ou une liste de ces réponses (une par page), ou une liste
d'opérations. Sortie (stdout) : JSON. Les montants sont calculés en centimes, jamais par le modèle.

Un abonnement annuel ne se voit deux fois qu'avec plus de 12 mois d'historique : demander 25 mois. Vu une seule
fois, il n'est signalé que si sa catégorie le dit (`a_confirmer`) ; un achat unique ne l'est donc pas.
"""
import datetime as dt
import json
import re
import sys
import unicodedata
from bisect import bisect_left, bisect_right
from collections import defaultdict

# nom : (jours min, jours max, occurrences minimales, paiements par an)
PERIODES = {
    "hebdomadaire": (6, 8, 6, 52),
    "toutes les 2 semaines": (13, 15, 6, 26),
    "toutes les 4 semaines": (27, 29, 4, 13),
    "mensuel": (26, 36, 3, 12),
    "bimestriel": (55, 67, 3, 6),
    "trimestriel": (84, 98, 3, 4),
    "semestriel": (174, 192, 2, 2),
    "annuel": (350, 381, 2, 1),
}
EN_JOURS = {"hebdomadaire", "toutes les 2 semaines", "toutes les 4 semaines"}  # le jour du mois change à chaque fois
ACHATS_MAX = 600  # par marchand : au-delà, des achats courants, et un calcul trop long
BRUIT = {"CB", "CARTE", "PRLV", "PRELEVEMENT", "SEPA", "PAIEMENT", "ACHAT", "FACTURE", "VIR", "DU", "REF"}
CATEGORIE = re.compile(r"abonnement|subscription|assurance|insurance|cotisation|membership", re.I)


def centimes(texte):
    """« 1 234,56 € », « €1,234.56 », « -15.99 » → centimes positifs."""
    t = re.sub(r"[^0-9.,]", "", str(texte)).strip(".,")
    if not t:
        raise ValueError(f"montant illisible : {texte!r}")
    m = re.fullmatch(r"(.*?)[.,](\d{1,2})", t)
    entier, dec = (m.group(1), m.group(2)) if m else (t, "0")
    return int(re.sub(r"[.,]", "", entier) or 0) * 100 + int(dec.ljust(2, "0"))


def marchand(op):
    nom = (op.get("merchant") or {}).get("name") or op.get("name") or ""
    plat = unicodedata.normalize("NFKD", nom).encode("ascii", "ignore").decode().upper()
    mots = [m for m in re.split(r"[^A-Z0-9+]+", plat) if m and m not in BRUIT and not re.search(r"\d{2,}", m)]
    return " ".join(mots) or plat.strip() or "?", nom.strip()


def operations(brut):
    pages = brut if isinstance(brut, list) else [brut]
    vues = {}
    for page in pages:
        for op in page["transactions"] if "transactions" in page else [page]:
            if op.get("classification") == "expense" and not op.get("transfer"):
                cle, nom = marchand(op)
                vues[op.get("id") or len(vues)] = {
                    "date": dt.date.fromisoformat(op["date"][:10]), "c": centimes(op["amount"]), "devise": op["currency"],
                    "cle": cle, "nom": nom, "categorie": (op.get("category") or {}).get("name") or ""}
    return sorted(vues.values(), key=lambda o: (o["date"], o["c"]))


def meme_quantieme(a, b):
    """Un prélèvement garde son jour du mois, à un week-end ou une fin de mois près."""
    ecart = abs(a["date"].day - b["date"].day)
    return min(ecart, 31 - ecart) <= 5


def quand(o):
    return o["date"]


def chaine(ops, depart, periode):
    """Suite d'opérations espacées de la période, au même jour du mois ; à chaque pas, le montant le plus proche."""
    bas, haut = (dt.timedelta(days=j) for j in PERIODES[periode][:2])
    suite = [depart]
    while True:
        der = suite[-1]
        # `ops` est trié par date : seule la fenêtre utile est lue.
        fenetre = ops[bisect_left(ops, der["date"] + bas, key=quand):bisect_right(ops, der["date"] + haut, key=quand)]
        possibles = [o for o in fenetre if 0.4 * der["c"] <= o["c"] <= 2.5 * der["c"] and (periode in EN_JOURS or meme_quantieme(depart, o))]
        if not possibles:
            return suite
        suite.append(min(possibles, key=lambda o: (abs(o["c"] - der["c"]), o["date"])))


def stable(suite):
    egaux = sum(a["c"] == b["c"] for a, b in zip(suite, suite[1:]))
    return egaux * 10 >= 6 * (len(suite) - 1) or (len(suite) <= 3 and all(
        abs(a["c"] - b["c"]) * 10 <= 3 * a["c"] for a, b in zip(suite, suite[1:])))


def double(o, suite):
    """Même montant qu'un paiement de la suite, à cinq jours au plus."""
    return any(o["c"] == x["c"] and abs((o["date"] - x["date"]).days) <= 5 for x in suite)


def series(ops):
    """Séries régulières d'un marchand : abonnement (montant stable), facture (montant variable) ou `a_confirmer`."""
    def option(p, o):
        s = chaine(reste, o, p)
        return ((len(s), stable(s), -PERIODES[p][0]), p, s) if len(s) >= PERIODES[p][2] else None

    reste, trouvees = list(ops), []
    options = {(p, id(o)): x for p in PERIODES for o in reste if (x := option(p, o))}
    while options:
        _, periode, suite = max(options.values(), key=lambda x: x[0])
        ids = {id(o) for o in suite}
        reste = [o for o in reste if id(o) not in ids]
        trouvees.append((periode, suite))
        # Une suite qui ne perd aucune opération ne change pas : seules les autres sont recalculées.
        for cle, (_, p, s) in list(options.items()):
            if any(id(o) in ids for o in s):
                del options[cle]
                if cle[1] not in ids and (x := option(p, s[0])):
                    options[cle] = x
    prises = {id(o) for _, s in trouvees for o in s}
    garde = []
    for periode, suite in trouvees:
        bas, haut = min(o["c"] for o in suite) * 0.9, max(o["c"] for o in suite) * 1.1
        proches = [o for o in ops if bas <= o["c"] <= haut]
        memes = sum(1 for _, s in trouvees if bas <= s[-1]["c"] <= haut)
        # Un petit achat fréquent au même prix (café) remplit plusieurs suites : ce n'est pas un abonnement.
        explique = (sum(id(o) in prises or double(o, suite) for o in proches) * 10 >= 7 * len(proches)
                    and memes <= (1 if periode in EN_JOURS else 2))
        # Une question, pas un abonnement : deux paiements à un an d'écart parmi d'autres achats (peut-être un hasard), ou tous les
        # 14 jours (une habitude y ressemble).
        seul = periode != "toutes les 2 semaines" and (PERIODES[periode][2] > 2 or all(double(o, suite) for o in reste))
        if stable(suite) and explique and (seul or len({o["c"] for o in suite}) == 1):
            garde.append(("abonnement" if seul else "a_confirmer", periode, suite))
        elif len(suite) >= 4 and len(suite) * 10 >= 8 * len(ops) and periode not in ("hebdomadaire", "toutes les 2 semaines"):
            garde.append(("facture", periode, suite))  # une régularisation isolée ne l'efface pas
    return garde


def analyser(brut):
    ops = operations(brut)
    if not ops:
        return {"du": None, "au": None, "lignes": [], "doublons": [], "doubles_prelevements": [], "a_confirmer": [], "non_analyses": [],
                "total_par_an": {}}
    fin = ops[-1]["date"]
    groupes = defaultdict(list)
    for o in ops:
        groupes[o["cle"], o["devise"]].append(o)
    lignes, doublons, doubles, a_confirmer, non_analyses, total = [], [], [], [], [], defaultdict(int)
    for (_, devise), groupe in sorted(groupes.items()):
        if len(groupe) > ACHATS_MAX:
            non_analyses.append({"marchand": groupe[-1]["nom"], "achats": len(groupe), "devise": devise})
            continue
        trouvees = series(groupe)
        actives, prises = [], {id(o) for _, _, s in trouvees for o in s}
        for genre, periode, suite in trouvees:
            if genre == "a_confirmer":
                o = suite[-1]
                a_confirmer.append({"marchand": o["nom"], "date": o["date"].isoformat(), "montant": o["c"] / 100, "devise": devise,
                                    "raison": f"même montant {len(suite)} fois, {periode} : abonnement ou achats ordinaires ?"})
                continue
            par_an, der = PERIODES[periode][3], suite[-1]
            actif = (fin - der["date"]).days <= PERIODES[periode][1] * 1.5
            montant = der["c"] if genre == "abonnement" else round(sum(o["c"] for o in suite) / len(suite))
            ligne = {"marchand": der["nom"], "genre": genre, "periode": periode, "montant": montant / 100, "devise": devise,
                     "par_an": montant * par_an / 100, "paiements_vus": len(suite), "dernier": der["date"].isoformat(), "actif": actif}
            if genre == "abonnement":
                hausses = [(a, b) for a, b in zip(suite, suite[1:]) if b["c"] * 100 > a["c"] * 101]
                if hausses and actif:
                    a, b = hausses[-1]
                    if b["c"] <= der["c"]:
                        ligne["hausse"] = {"avant": a["c"] / 100, "apres": b["c"] / 100, "depuis": b["date"].isoformat(),
                                           "pourcent": round((b["c"] - a["c"]) * 100 / a["c"], 1),
                                           "surcout_par_an": (b["c"] - a["c"]) * par_an / 100}
            if actif:
                total[devise] += montant * par_an
                actives.append((genre, periode, suite))
            lignes.append(ligne)
        for i, (g1, p1, s1) in enumerate(actives):
            for g2, p2, s2 in actives[i + 1:]:
                if g1 == g2 == "abonnement" and p1 == p2 and abs(s1[-1]["c"] - s2[-1]["c"]) * 10 <= s1[-1]["c"]:
                    doublons.append({"marchand": s1[-1]["nom"], "periode": p1, "devise": devise,
                                     "montants": [s1[-1]["c"] / 100, s2[-1]["c"] / 100],
                                     "economie_par_an": min(s1[-1]["c"], s2[-1]["c"]) * PERIODES[p1][3] / 100})
        for o in groupe:
            if id(o) in prises:
                continue
            if any(g == "abonnement" and double(o, s) for g, _, s in trouvees):
                doubles.append({"marchand": o["nom"], "date": o["date"].isoformat(), "montant": o["c"] / 100, "devise": devise})
        if len(groupe) == 1 and CATEGORIE.search(groupe[0]["categorie"]):
            o = groupe[0]
            a_confirmer.append({"marchand": o["nom"], "date": o["date"].isoformat(), "montant": o["c"] / 100, "devise": devise,
                                "raison": f"vu une seule fois, catégorie « {o['categorie']} » : abonnement annuel ?"})
    lignes.sort(key=lambda x: (not x["actif"], -x["par_an"]))
    return {"du": ops[0]["date"].isoformat(), "au": fin.isoformat(), "lignes": lignes, "doublons": doublons,
            "doubles_prelevements": doubles, "a_confirmer": a_confirmer, "non_analyses": non_analyses,
            "total_par_an": {d: c / 100 for d, c in total.items()}}


if __name__ == "__main__":
    json.dump(analyser(json.load(sys.stdin)), sys.stdout, ensure_ascii=False, indent=1)
    print()
