"""Est-ce que ça vaut le coup ? (PLT-1197) : compare des façons de faire, le temps compté à un prix. Fonction pure, sans modèle.

Coût = prix + frais + km x coût au km + minutes / 60 x valeur de l'heure. Une donnée absente sort l'option en « inconnue » :
elle n'est jamais comptée à zéro. À coût égal, on ne bouge pas : contrat actuel, livraison, drive, changement, rayons.
"""
from decimal import ROUND_HALF_UP, Decimal

VALEUR_HEURE = 20
MODES = ("actuel", "livraison", "drive", "changement", "rayons")  # ordre de préférence à coût égal


def centimes(x):
    return int((x * 100).quantize(Decimal(1), ROUND_HALF_UP))


def euros(c):
    return f"{c / 100:.2f} €".replace(".", ",")


def comparer(options, valeur_heure=VALEUR_HEURE):
    heure = Decimal(str(valeur_heure))
    chiffrees, inconnues = [], []
    for rang, o in enumerate(options):
        manque = [k for k in ("prix", "frais", "minutes", "km") if o.get(k) is None]
        if o.get("km") and o.get("cout_km") is None:
            manque.append("cout_km")
        if manque:
            inconnues.append({"nom": o["nom"], "mode": o["mode"], "manque": manque})
            continue
        n = {k: Decimal(str(o.get(k) or 0)) for k in ("prix", "frais", "minutes", "km", "cout_km")}
        parts = {"prix": centimes(n["prix"]), "frais": centimes(n["frais"]), "trajet": centimes(n["km"] * n["cout_km"]),
                 "temps": centimes(n["minutes"] * heure / 60)}
        chiffrees.append((sum(parts.values()), MODES.index(o["mode"]), rang, o, parts))
    chiffrees.sort(key=lambda c: c[:3])
    classement = [{"nom": o["nom"], "mode": o["mode"], "total": t / 100, "detail": {k: v / 100 for k, v in parts.items()},
                   "de_plus_que_la_meilleure": (t - chiffrees[0][0]) / 100} for t, _, _, o, parts in chiffrees]
    return {"valeur_heure": valeur_heure, "meilleure": classement[0]["nom"] if classement else None,
            "explication": expliquer(chiffrees, inconnues), "classement": classement, "inconnues": inconnues}


def expliquer(chiffrees, inconnues):
    if not chiffrees:
        return "Aucune option chiffrée : il manque des données."
    total, _, _, o, parts = chiffrees[0]
    detail = ", ".join(f"{k} {euros(v)}" for k, v in parts.items())
    phrases = [f"{o['nom']} : {euros(total)} au total ({detail})."]
    if len(chiffrees) > 1:
        suivant, _, _, s, _ = chiffrees[1]
        phrases.append(f"Même coût que {s['nom']} : on retient celle qui demande de bouger le moins." if suivant == total
                       else f"{euros(suivant - total)} de moins que {s['nom']}.")
    if inconnues:
        phrases.append("Non comparé, faute de données : " + ", ".join(i["nom"] for i in inconnues) + ".")
    return " ".join(phrases)
