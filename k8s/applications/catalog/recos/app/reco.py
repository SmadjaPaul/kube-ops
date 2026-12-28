"""Calcul des recommandations : simple et explicable, sans accès réseau direct.

1. Chaque écoute pèse moins quand elle vieillit (demi-vie 180 jours pour Spotify, 90 pour Polyfin).
2. Les artistes les plus lourds servent de graines ; ListenBrainz donne leurs voisins.
3. Recommandations : titres que Polyfin trouve pour les voisins puis pour les graines, au plus deux
   par artiste, sans ce qui a déjà été écouté trois fois ou plus.
4. Nouveautés : sorties des 45 derniers jours des graines et des voisins.
"""

import datetime
import re
import unicodedata

GRAINES, VOISINS_PAR_GRAINE, VOISINS = 20, 15, 30
DEJA_CONNU = 3
TAILLE, PAR_ARTISTE = 40, 2
TAILLE_NOUVEAUTES, FENETRE_JOURS = 30, 45
IGNORES = {"various artists", "multi interpretes", "artistes varies", "unknown artist"}
ANNEXES = r"(feat|ft|with|remaster(ed)?|\d{4} remaster|radio edit|single version|album version|mono|stereo)\b"


def norme(texte):
    """Forme de comparaison d'un titre ou d'un artiste (accents, casse, mentions annexes)."""
    t = unicodedata.normalize("NFKD", texte.casefold())
    t = "".join(c for c in t if not unicodedata.combining(c))
    t = re.sub(r"[\(\[]\s*" + ANNEXES + r"[^\)\]]*[\)\]]", " ", t)
    t = re.sub(r"\s+-\s+(\d{4}\s+)?" + ANNEXES + r".*$", " ", t)
    t = re.sub(r"\s+(feat|ft)\.?\s.*$", " ", t)
    return " ".join(re.sub(r"[^\w]+", " ", t.replace("&", " and ")).split())


def cle(artiste, titre):
    return norme(artiste), norme(titre)


def profil(spotify, polyfin, maintenant):
    """spotify : (ts, ms, artiste, titre) ; polyfin : (artiste, titre, nombre, ts dernière écoute)."""
    titres = {}

    def ajouter(artiste, titre, poids, nombre):
        k = cle(artiste, titre)
        if not all(k) or k[0] in IGNORES:
            return
        t = titres.setdefault(k, {"artiste": artiste, "titre": titre, "poids": 0.0, "nombre": 0})
        t["poids"] += poids
        t["nombre"] += nombre

    for ts, _ms, artiste, titre in spotify:
        ajouter(artiste, titre, 0.5 ** (max(maintenant - ts, 0) / 86400 / 180), 1)
    for artiste, titre, nombre, ts in polyfin:
        age = max(maintenant - ts, 0) / 86400 if ts else 365
        ajouter(artiste, titre, 1.5 * min(nombre, 20) * 0.5 ** (age / 90), nombre)
    artistes = {}
    for (na, _), t in titres.items():
        a = artistes.setdefault(na, {"nom": t["artiste"], "poids": 0.0, "titre": t["titre"], "max": -1.0})
        a["poids"] += t["poids"]
        if t["poids"] > a["max"]:
            a["max"], a["titre"] = t["poids"], t["titre"]
    return titres, artistes


def voisinage(artistes, lb):
    """Rend ({mbid: (nom, affinité)} des graines, puis des voisins)."""
    graines, voisins = {}, {}
    lourds = sorted(artistes.values(), key=lambda a: -a["poids"])[:GRAINES]
    for a in lourds:
        mbid = lb.artiste(a["nom"], a["titre"])
        if mbid:
            graines[mbid] = (a["nom"], a["poids"] / lourds[0]["poids"])
    for mbid, (_nom, affinite) in graines.items():
        proches = lb.similaires(mbid)[:VOISINS_PAR_GRAINE]
        maximum = max((s for _, _, s in proches), default=0)
        for autre, nom, score in proches:
            if autre not in graines and norme(nom) not in artistes and norme(nom) not in IGNORES:
                _, somme = voisins.get(autre, (nom, 0.0))
                voisins[autre] = (nom, somme + affinite * score / maximum)
    gardes = sorted(voisins.items(), key=lambda x: -x[1][1])[:VOISINS]
    haut = gardes[0][1][1] if gardes else 1
    return graines, {m: (nom, s / haut) for m, (nom, s) in gardes}


def artistes_a_explorer(graines, voisins):
    """[(note, nom)] : les voisins d'abord (découverte), puis les graines (titres pas encore écoutés)."""
    notes = [(affinite, nom) for nom, affinite in voisins.values()]
    notes += [(0.6 * affinite, nom) for nom, affinite in graines.values()]
    return sorted(notes, key=lambda x: -x[0])


def recommandations(titres, graines, voisins, chercher_artiste):
    """chercher_artiste(nom) rend [(titre, identifiant Polyfin)] ; au plus deux titres par artiste."""
    notes, vus = [], set()
    for note, nom in artistes_a_explorer(graines, voisins):
        rang = 0
        for titre, ident in chercher_artiste(nom):
            k = cle(nom, titre)
            if k in vus or ident in vus or titres.get(k, {}).get("nombre", 0) >= DEJA_CONNU:
                continue
            vus.update((k, ident))
            # Le premier titre de chaque artiste passe avant les deuxièmes.
            notes.append((note * (1 - 0.3 * rang), ident))
            rang += 1
            if rang >= PAR_ARTISTE:
                break
    notes.sort(key=lambda x: -x[0])
    return [ident for _, ident in notes[:TAILLE]]


def selection(trouves, taille):
    """trouves : (artiste, identifiant Polyfin ou None), sans doublon, au plus deux par artiste."""
    ids, compte = [], {}
    for artiste, ident in trouves:
        a = norme(artiste)
        if ident and ident not in ids and compte.get(a, 0) < PAR_ARTISTE:
            ids.append(ident)
            compte[a] = compte.get(a, 0) + 1
        if len(ids) >= taille:
            break
    return ids


def nouveautes(sorties, graines, voisins, maintenant):
    """sorties : fresh-releases de ListenBrainz. Rend [(artiste, nom de la sortie)], une par artiste."""
    affinites = {m: s for m, (_, s) in voisins.items()}
    affinites.update({m: 1 + s for m, (_, s) in graines.items()})
    jour = datetime.datetime.fromtimestamp(maintenant, datetime.timezone.utc).date()
    debut = (jour - datetime.timedelta(days=FENETRE_JOURS)).isoformat()
    retenues = {}
    for s in sorties:
        date = s.get("release_date") or ""
        if not debut <= date <= jour.isoformat():
            continue
        if s.get("release_group_primary_type") not in ("Album", "Single", "EP"):
            continue
        note = max((affinites.get(m, 0) for m in s.get("artist_mbids") or []), default=0)
        artiste, nom = s.get("artist_credit_name"), s.get("release_name")
        if note and artiste and nom and norme(artiste) not in IGNORES:
            ancien = retenues.get(norme(artiste))
            if not ancien or date > ancien[1]:
                retenues[norme(artiste)] = (note, date, artiste, nom)
    ordre = sorted(retenues.values(), key=lambda x: (x[0], x[1]), reverse=True)
    return [(a, n) for _, _, a, n in ordre[:TAILLE_NOUVEAUTES * 2]]
