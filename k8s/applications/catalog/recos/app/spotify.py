"""Lecture d'un ZIP d'export Spotify, en mémoire, sans rien écrire sur le disque.

Ne sortent d'ici que date, durée, artiste, titre et noms de playlists. L'adresse IP, l'appareil,
le pays et les écoutes en session privée sont ignorés.
"""

import datetime
import io
import json
import re
import struct
import zipfile

MAX_ZIP = 60 * 1024 * 1024
MAX_FICHIER = 20 * 1024 * 1024
MAX_TOTAL = 200 * 1024 * 1024
MAX_ENTREES = 500
MAX_INDEX = 256 * 1024
# Objets et valeurs par fichier : borne la mémoire du JSON décodé. Un fichier d'historique réel
# tient environ 17 000 objets.
MAX_OBJETS, MAX_VALEURS = 150_000, 600_000
MAX_ECOUTES = 200_000
MAX_TEXTE = 150
# Ce qu'une personne peut garder, en octets estimés (table et index). Dix personnes au maximum
# tiennent dans la base, et la mémoire du pod n'est pas dépassée.
BUDGET_ECOUTES, BUDGET_LISTES = 20 * 1024 * 1024, 4 * 1024 * 1024
MAX_GARDEES, MAX_TOTAL_TITRES = 100, 20_000
MAX_TITRES = 1000
DUREE_MIN_MS, DUREE_MAX_MS = 30_000, 86_400_000
HISTORIQUE = re.compile(r"(Streaming_History_Audio_.*|StreamingHistory(_music)?_?\d*)\.json")
PLAYLISTS = re.compile(r"Playlist\d*\.json")
FAVORIS = "Titres likés"


class Refus(ValueError):
    """ZIP refusé ; le message est montré à la personne."""


def _texte(valeur):
    if not isinstance(valeur, str):
        return ""
    # Les demi-codes UTF-16 isolés ne s'écrivent ni dans la base ni dans une adresse.
    return valeur[:1000].encode("utf-8", "ignore").decode().strip()[:MAX_TEXTE]


def _instant(texte):
    for forme in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%d %H:%M"):
        try:
            date = datetime.datetime.strptime(texte, forme)
            return int(date.replace(tzinfo=datetime.timezone.utc).timestamp())
        except (ValueError, TypeError):
            pass
    return None


def _ecoutes(donnees):
    for x in donnees if isinstance(donnees, list) else []:
        if not isinstance(x, dict) or x.get("incognito_mode"):
            continue
        artiste = _texte(x.get("master_metadata_album_artist_name") or x.get("artistName"))
        titre = _texte(x.get("master_metadata_track_name") or x.get("trackName"))
        ms = x.get("ms_played", x.get("msPlayed"))
        ts = _instant(x.get("ts") or x.get("endTime"))
        if artiste and titre and ts and isinstance(ms, int) and DUREE_MIN_MS <= ms <= DUREE_MAX_MS:
            yield ts, ms, artiste, titre


def _paires(elements, cle_artiste, cle_titre):
    paires = []
    for x in elements if isinstance(elements, list) else []:
        if isinstance(x, dict) and _texte(x.get(cle_artiste)) and _texte(x.get(cle_titre)):
            paires.append([_texte(x.get(cle_artiste)), _texte(x.get(cle_titre))])
        if len(paires) >= MAX_TITRES:
            break
    return paires


def cout(artiste, titre):
    """Octets qu'une ligne occupe dans la base, à peu près (table et index)."""
    return 2 * (len(artiste.encode()) + len(titre.encode())) + 200


def recentes(ecoutes):
    """Les écoutes (ts, ms, artiste, titre) les plus récentes qui tiennent dans le budget."""
    gardees, octets = [], 0
    for e in sorted(ecoutes, reverse=True):
        octets += cout(e[2], e[3])
        if octets > BUDGET_ECOUTES or len(gardees) >= MAX_ECOUTES:
            break
        gardees.append(e)
    return gardees


class Listes(dict):
    """{nom: titres}, dans les quotas ; ce qui ne tient pas est compté, pas gardé."""

    def __init__(self):
        super().__init__()
        self.octets, self.titres, self.ignorees = 0, 0, 0

    def ajouter(self, nom, titres):
        ancien = self.get(nom, [])
        octets = self.octets + sum(cout(*t) for t in titres) - sum(cout(*t) for t in ancien)
        total = self.titres + len(titres) - len(ancien)
        if (nom not in self and len(self) >= MAX_GARDEES) or total > MAX_TOTAL_TITRES or octets > BUDGET_LISTES:
            self.ignorees += 1
            return
        self[nom], self.octets, self.titres = titres, octets, total


def _borner_index(contenu):
    """Refuse un index trop gros avant que zipfile ne le lise en entier."""
    fin = len(contenu) - 22
    if not (fin >= 0 and contenu[fin:fin + 4] == b"PK\x05\x06" and contenu[-2:] == b"\0\0"):
        fin = contenu.rfind(b"PK\x05\x06", max(0, len(contenu) - 65557))
    if fin < 0 or len(contenu) - fin < 22:
        raise Refus("Ce fichier n'est pas un ZIP lisible.")
    nombre, taille = struct.unpack("<HL", contenu[fin + 10:fin + 16])
    zip64 = contenu[max(0, fin - 20):fin - 16] == b"PK\x06\x07"
    if zip64 or nombre > MAX_ENTREES or taille > MAX_INDEX:
        raise Refus("ZIP refusé : trop de fichiers.")


def _decompresser(archive, entree, reste):
    """Par blocs, avec un plafond sur ce qui sort vraiment : la taille annoncée peut mentir."""
    blocs, lu = [], 0
    with archive.open(entree) as f:
        while bloc := f.read(65536):
            lu += len(bloc)
            if lu > min(MAX_FICHIER, reste):
                raise Refus("ZIP refusé : contenu trop gros une fois décompressé.")
            blocs.append(bloc)
    brut = b"".join(blocs)
    if brut.count(b"{") + brut.count(b"[") > MAX_OBJETS or brut.count(b",") > MAX_VALEURS:
        raise Refus("ZIP refusé : un fichier est trop complexe.")
    return brut


def lire(contenu):
    """Rend (écoutes, {nom de playlist: [[artiste, titre]]})."""
    if len(contenu) > MAX_ZIP:
        raise Refus("Fichier trop gros (60 Mo au plus).")
    _borner_index(contenu)
    try:
        return _lire(zipfile.ZipFile(io.BytesIO(contenu)))
    except Refus:
        raise
    except Exception as erreur:  # chiffré, tronqué, JSON invalide ou de forme inattendue
        raise Refus("ZIP refusé : illisible.") from erreur


def _lire(archive):
    entrees = archive.infolist()
    if len(entrees) > MAX_ENTREES:
        raise Refus("ZIP refusé : trop de fichiers.")
    ecoutes, listes, total, reconnus = [], Listes(), 0, 0
    for entree in entrees:
        # Le chemin ne sert qu'à reconnaître le nom ; rien n'est extrait.
        nom = entree.filename.rsplit("/", 1)[-1]
        if not (HISTORIQUE.fullmatch(nom) or PLAYLISTS.fullmatch(nom) or nom == "YourLibrary.json"):
            continue
        # bzip2 et LZMA se décompressent sans plafond de mémoire : refusés.
        if entree.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            raise Refus("ZIP refusé : compression non prise en charge.")
        brut = _decompresser(archive, entree, MAX_TOTAL - total)
        total += len(brut)
        donnees = None  # libérer le fichier précédent avant de décoder le suivant
        donnees = json.loads(brut)
        del brut
        reconnus += 1
        if HISTORIQUE.fullmatch(nom):
            ecoutes = recentes(ecoutes + list(_ecoutes(donnees)))
        elif not isinstance(donnees, dict):
            continue
        elif nom == "YourLibrary.json":
            favoris = _paires(donnees.get("tracks"), "artist", "track")
            if favoris:
                listes.ajouter(FAVORIS, favoris)
        else:
            for liste in donnees.get("playlists") or []:
                if not isinstance(liste, dict):
                    continue
                pistes = [x.get("track") for x in liste.get("items") or [] if isinstance(x, dict)]
                titres = _paires(pistes, "artistName", "trackName")
                if titres and _texte(liste.get("name")):
                    listes.ajouter(_texte(liste.get("name")), titres)
    if not reconnus:
        raise Refus("Aucun fichier Spotify reconnu dans ce ZIP.")
    return ecoutes, listes
