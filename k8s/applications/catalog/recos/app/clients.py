"""Clients Polyfin (avec le jeton de la personne) et ListenBrainz (sans jeton).

Vers ListenBrainz ne partent que des noms d'artistes, des titres et des identifiants MusicBrainz.
"""

import datetime
import json
import re
import secrets
import time
import urllib.error
import urllib.parse
import urllib.request

import reco

AGENT = "music-recommendations/1.0"
MAX_REPONSE = 16 * 1024 * 1024
APP = 'MediaBrowser Client="Recommandations musicales", Device="%s", DeviceId="%s", Version="1"'
APPAREIL = "Recommandations musicales"
ALGO = "session_based_days_7500_session_300_contribution_5_threshold_10_limit_100_filter_True_skip_30"


class Erreur(Exception):
    """Échec d'un appel ; le message ne contient ni adresse ni contenu."""

    def __init__(self, service, code):
        super().__init__("%s %s" % (service, code))
        self.code = code


def appel(service, url, methode="GET", corps=None, entetes=None, delai=30):
    donnees = None if corps is None else json.dumps(corps).encode()
    entetes = {"User-Agent": AGENT, "Content-Type": "application/json", **(entetes or {})}
    requete = urllib.request.Request(url, data=donnees, method=methode, headers=entetes)
    try:
        with urllib.request.urlopen(requete, timeout=delai) as reponse:  # nosemgrep: dynamic-urllib-use-detected
            brut = reponse.read(MAX_REPONSE)
            return (json.loads(brut) if brut else None), reponse.headers
    except urllib.error.HTTPError as erreur:
        raise Erreur(service, erreur.code) from None
    except (urllib.error.URLError, OSError, ValueError) as erreur:
        raise Erreur(service, type(erreur).__name__) from None


class Polyfin:
    def __init__(self, base, pause=0.2):
        self.base, self.pause = base.rstrip("/"), pause

    def _appel(self, methode, chemin, appareil, jeton=None, corps=None, nom=APPAREIL, **parametres):
        url = self.base + chemin
        if parametres:
            url += "?" + urllib.parse.urlencode(parametres)
        auth = APP % (urllib.parse.quote_plus(nom), appareil) + (', Token="%s"' % jeton if jeton else "")
        return appel("polyfin", url, methode, corps, {"Authorization": auth})[0]

    # --- liaison par Quick Connect : la personne approuve le code dans son propre compte ---
    def initier(self, demandeur):
        """La page d'approbation de Polyfin montre le nom de l'appareil : il dit qui demande."""
        appareil = "recos-" + secrets.token_hex(12)
        nom = ("Demande de %s" % demandeur)[:60]
        r = self._appel("POST", "/QuickConnect/Initiate", appareil, nom=nom)
        return {"appareil": appareil, "nom_appareil": nom, "secret": r["Secret"], "code": r["Code"]}

    def terminer(self, liaison):
        """None tant que le code n'est pas approuvé, sinon (identifiant, nom, jeton, administrateur)."""
        appareil, nom = liaison["appareil"], liaison["nom_appareil"]
        if not self._appel("GET", "/QuickConnect/Connect", appareil, nom=nom,
                           secret=liaison["secret"]).get("Authenticated"):
            return None
        r = self._appel("POST", "/Users/AuthenticateWithQuickConnect", appareil, nom=nom,
                        corps={"Secret": liaison["secret"]})
        u = r["User"]
        return u["Id"], u["Name"], r["AccessToken"], bool((u.get("Policy") or {}).get("IsAdministrator"))

    def deconnecter(self, c):
        self._appel("POST", "/Sessions/Logout", c["appareil"], c["jeton"])

    # --- lectures et écritures, toujours au nom de la personne ---
    def _items(self, c, **parametres):
        parametres.setdefault("Recursive", "true")
        r = self._appel("GET", "/Items", c["appareil"], c["jeton"], userId=c["polyfin_id"], **parametres)
        return r.get("Items") or []

    def ecoutes(self, c, maximum=2000):
        """(artiste, titre, nombre, ts) des titres écoutés, les plus récents d'abord."""
        resultat, debut = [], 0
        while debut < maximum:
            page = self._items(c, IncludeItemTypes="Audio", Filters="IsPlayed", SortBy="DatePlayed",
                               SortOrder="Descending", StartIndex=debut, Limit=200)
            for x in page:
                donnees = x.get("UserData") or {}
                artistes = x.get("Artists") or [x.get("AlbumArtist")]
                try:
                    date = datetime.datetime.fromisoformat(donnees.get("LastPlayedDate", "").replace("Z", "+00:00"))
                    ts = date.timestamp()
                except ValueError:
                    ts = 0
                if artistes[0] and x.get("Name"):
                    resultat.append((artistes[0], x["Name"], donnees.get("PlayCount") or 1, ts))
            if len(page) < 200:
                break
            debut += 200
        return resultat

    @staticmethod
    def _meme_artiste(voulu, item):
        """Même artiste, seul ou dans une collaboration : « Air » n'est pas « Air Supply »."""
        v = reco.norme(voulu)
        for nom in [*(item.get("Artists") or []), item.get("AlbumArtist") or ""]:
            parts = re.split(r",|;|/| & | x | feat\.? | ft\.? ", nom, flags=re.IGNORECASE)
            if v and v in {reco.norme(p) for p in (nom, *parts)}:
                return True
        return False

    def pistes_artiste(self, c, artiste):
        time.sleep(self.pause)
        return [(x["Name"], x["Id"]) for x in self._items(c, searchTerm=artiste, IncludeItemTypes="Audio", Limit=30)
                if x.get("Name") and self._meme_artiste(artiste, x)]

    def chercher(self, c, artiste, titre):
        time.sleep(self.pause)
        for x in self._items(c, searchTerm="%s %s" % (artiste, reco.norme(titre)), IncludeItemTypes="Audio", Limit=15):
            if reco.norme(x.get("Name") or "") == reco.norme(titre) and self._meme_artiste(artiste, x):
                return x["Id"]
        return None

    def chercher_sortie(self, c, artiste, nom):
        """Un titre d'une sortie récente : le titre seul (single), sinon le premier de l'album."""
        time.sleep(self.pause)
        for x in self._items(c, searchTerm="%s %s" % (artiste, reco.norme(nom)), IncludeItemTypes="Audio", Limit=15):
            noms = (reco.norme(x.get("Name") or ""), reco.norme(x.get("Album") or ""))
            if reco.norme(nom) in noms and self._meme_artiste(artiste, x):
                return x["Id"]
        for album in self._items(c, searchTerm="%s %s" % (artiste, reco.norme(nom)), IncludeItemTypes="MusicAlbum",
                                 Limit=10):
            if reco.norme(album.get("Name") or "") == reco.norme(nom) and self._meme_artiste(artiste, album):
                pistes = self._items(c, ParentId=album["Id"], IncludeItemTypes="Audio", Limit=1)
                return pistes[0]["Id"] if pistes else None
        return None

    def creer(self, c, nom, ids):
        corps = {"Name": nom, "UserId": c["polyfin_id"], "Ids": ids, "MediaType": "Audio", "IsPublic": False}
        return self._appel("POST", "/Playlists", c["appareil"], c["jeton"], corps)["Id"]

    def remplacer(self, c, liste, ids):
        """Faux si la personne a supprimé la playlist."""
        try:
            self._appel("POST", "/Playlists/" + urllib.parse.quote(liste), c["appareil"], c["jeton"], {"Ids": ids})
        except Erreur as erreur:
            if erreur.code == 404:
                return False
            raise
        return True

    def supprimer(self, c, liste):
        self._appel("DELETE", "/Items/" + urllib.parse.quote(liste), c["appareil"], c["jeton"])


class ListenBrainz:
    def __init__(self, api="https://api.listenbrainz.org", labs="https://labs.api.listenbrainz.org"):
        self.api, self.labs, self.cache = api, labs, {}

    def _lire(self, url):
        if url in self.cache:
            return self.cache[url]
        for essai in range(4):
            try:
                donnees, entetes = appel("listenbrainz", url, delai=60)
                break
            except Erreur as erreur:
                if erreur.code == 404:
                    donnees, entetes = None, {}
                    break
                passager = not isinstance(erreur.code, int) or erreur.code in (429, 500, 502, 503, 504)
                if essai == 3 or not passager:
                    raise
                time.sleep(5 * (essai + 1))
        # Environ 30 requêtes par 10 s : attendre quand le quota annoncé est presque vide.
        if int(entetes.get("X-RateLimit-Remaining") or 10) <= 2:
            time.sleep(min(int(entetes.get("X-RateLimit-Reset-In") or 10) + 1, 60))
        else:
            time.sleep(0.4 if entetes else 0)
        if len(self.cache) > 300:
            self.cache.clear()
        self.cache[url] = donnees
        return donnees

    def artiste(self, artiste, titre):
        url = self.labs + "/acr-lookup/json?" + urllib.parse.urlencode(
            {"artist_credit_name": artiste, "recording_name": titre})
        for x in self._lire(url) or []:
            if x.get("artist_mbids") and reco.norme(x.get("artist_credit_name") or "") == reco.norme(artiste):
                return x["artist_mbids"][0]
        return None

    def similaires(self, mbid):
        url = self.labs + "/similar-artists/json?" + urllib.parse.urlencode({"artist_mbids": mbid, "algorithm": ALGO})
        return [(x["artist_mbid"], x["name"], x["score"]) for x in self._lire(url) or []
                if x.get("artist_mbid") and x.get("name") and x.get("score")]

    def sorties(self):
        url = self.api + "/1/explore/fresh-releases/?days=%d&past=true&future=false" % reco.FENETRE_JOURS
        return ((self._lire(url) or {}).get("payload") or {}).get("releases") or []
