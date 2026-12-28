"""Recommandations musicales : export Spotify, calcul, page web et passage hebdomadaire.

Polyfin, ListenBrainz et Authentik sont simulés en mémoire ; aucun réseau, aucun port fixe.
"""

import base64
import http.client
import io
import json
import logging
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import zipfile
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "../../k8s/applications/catalog/recos/app"))

import reco  # noqa: E402
import serveur  # noqa: E402
import spotify  # noqa: E402
import store as stockage  # noqa: E402
from clients import Erreur, Polyfin  # noqa: E402
from store import JAMAIS, Store  # noqa: E402
from travail import Travail  # noqa: E402

MAINTENANT = time.time()


def archive(fichiers):
    tampon = io.BytesIO()
    with zipfile.ZipFile(tampon, "w", zipfile.ZIP_DEFLATED) as z:
        for nom, contenu in fichiers.items():
            z.writestr(nom, contenu if isinstance(contenu, str) else json.dumps(contenu))
    return tampon.getvalue()


def ecoute(artiste="Air", titre="Sexy Boy", **extra):
    return {"ts": "2026-01-02T03:04:05Z", "ms_played": 200000, "master_metadata_album_artist_name": artiste,
            "master_metadata_track_name": titre, "ip_addr": "203.0.113.7", "platform": "iPhone secret",
            "conn_country": "FR", "incognito_mode": False, **extra}


class Export(unittest.TestCase):
    def test_seuls_date_duree_artiste_titre_sortent(self):
        ecoutes, listes = spotify.lire(archive({
            "x/Streaming_History_Audio_2026_0.json": [
                ecoute(), ecoute(titre="Privé", incognito_mode=True), ecoute(titre="Zappé", ms_played=2000),
                ecoute(master_metadata_track_name=None)],
            "x/StreamingHistory_music_0.json": [
                {"endTime": "2026-02-03 04:05", "artistName": "Justice", "trackName": "D.A.N.C.E.", "msPlayed": 90000}],
            "x/Playlist1.json": {"playlists": [{"name": "Été", "items": [
                {"track": {"artistName": "Air", "trackName": "Sexy Boy", "trackUri": "spotify:track:1"}},
                {"track": None, "episode": {"name": "podcast"}}]}]},
            "x/YourLibrary.json": {"tracks": [{"artist": "Phoenix", "track": "1901"}]},
            "x/Userdata.json": {"email": "quelqu-un"},
        }))
        self.assertEqual(sorted((a, t) for _, _, a, t in ecoutes), [("Air", "Sexy Boy"), ("Justice", "D.A.N.C.E.")])
        self.assertEqual(listes, {"Été": [["Air", "Sexy Boy"]], "Titres likés": [["Phoenix", "1901"]]})
        self.assertNotIn("203.0.113.7", repr((ecoutes, listes)))
        self.assertNotIn("iPhone", repr((ecoutes, listes)))

    def test_zip_refuses(self):
        for contenu in (b"pas un zip", archive({"autre.txt": "x"}), archive({"Playlist1.json": "{" * 100000})):
            with self.assertRaises(spotify.Refus):
                spotify.lire(contenu)
        with mock.patch.object(spotify, "MAX_FICHIER", 1000), self.assertRaises(spotify.Refus):
            spotify.lire(archive({"Playlist1.json": " " * 100000}))  # bombe
        with mock.patch.object(spotify, "MAX_ENTREES", 1), self.assertRaises(spotify.Refus):
            spotify.lire(archive({"a": "", "b": ""}))
        with mock.patch.object(spotify, "MAX_ZIP", 10), self.assertRaises(spotify.Refus):
            spotify.lire(archive({"Playlist1.json": {}}))


class LB:
    def artiste(self, artiste, titre):
        return "m-" + reco.norme(artiste)

    def similaires(self, mbid):
        return [("m-voisin%d" % i, "Voisin %d" % i, 100 - i) for i in range(20)]

    def sorties(self):
        jour = time.strftime("%Y-%m-%d", time.gmtime(MAINTENANT - 86400))
        base = {"release_date": jour, "release_group_primary_type": "Single"}
        return [dict(base, artist_mbids=["m-voisin%d" % i], artist_credit_name="Voisin %d" % i,
                     release_name="Neuf %d" % i) for i in range(5)] + [
            dict(base, artist_mbids=["m-autre"], artist_credit_name="Inconnu", release_name="Hors style"),
            dict(base, artist_mbids=["m-voisin9"], artist_credit_name="Voisin 9", release_name="Vieux",
                 release_date="2000-01-01")]


class FauxPolyfin:
    """Ce que le travail attend de clients.Polyfin."""

    def __init__(self):
        self.listes, self.supprimees, self.deconnectes, self.numero = {}, [], [], 0
        self.approuve, self.refus, self.panne, self.demandeur = None, None, None, ""

    def initier(self, demandeur=""):
        self.demandeur = demandeur
        return {"appareil": "recos-%d" % len(self.deconnectes), "secret": "s", "code": "123456"}

    def terminer(self, liaison):
        return self.approuve and (*self.approuve, False)[:4]

    def deconnecter(self, c):
        if self.panne:
            raise Erreur("polyfin", self.panne)
        self.deconnectes.append(c["jeton"])

    def ecoutes(self, c):
        if self.refus:
            raise Erreur("polyfin", self.refus)
        return [("Air", "Sexy Boy", 5, MAINTENANT - 3600)]

    def pistes_artiste(self, c, artiste):
        return [("%s %d" % (artiste, i), "%s-%d" % (artiste, i)) for i in range(4)]

    def chercher(self, c, artiste, titre):
        return None if artiste == "Absent" else "%s:%s" % (artiste, titre)

    chercher_sortie = chercher

    def creer(self, c, nom, ids):
        self.numero += 1
        self.listes["p%d" % self.numero] = (nom, ids)
        return "p%d" % self.numero

    def remplacer(self, c, liste, ids):
        if liste not in self.listes:
            return False
        self.listes[liste] = (self.listes[liste][0], ids)
        return True

    def supprimer(self, c, liste):
        if self.panne:
            raise Erreur("polyfin", self.panne)
        self.supprimees.append(liste)


class Calcul(unittest.TestCase):
    def test_norme(self):
        self.assertEqual(reco.norme("Élan (Remastered 2011) - Radio Edit"), "elan")
        self.assertEqual(reco.norme("Song feat. Someone"), "song")
        self.assertNotEqual(reco.norme("Song (Remix)"), "song")

    def test_recence_voisins_deja_ecoutes_et_deux_par_artiste(self):
        vieux = [(MAINTENANT - 900 * 86400, 1, "Ancien", "a")] * 3
        titres, artistes = reco.profil(vieux, [("Air", "Sexy Boy", 3, MAINTENANT), ("Air", "Autre", 1, MAINTENANT)],
                                       MAINTENANT)
        self.assertGreater(artistes["air"]["poids"], artistes["ancien"]["poids"])
        graines, voisins = reco.voisinage(artistes, LB())
        ids = reco.recommandations(titres, graines, voisins,
                                   lambda n: [("Sexy Boy", "connu"), ("B", n + "b"), ("C", n + "c"), ("D", n + "d")]
                                   if n == "Air" else [(n + str(i), n + str(i)) for i in range(4)])
        self.assertNotIn("connu", ids)
        self.assertLessEqual(len(ids), reco.TAILLE)
        self.assertGreaterEqual(len(ids), 30)
        for nom, _ in voisins.values():
            self.assertLessEqual(sum(i.startswith(nom) and i[len(nom):].isdigit() and len(i) == len(nom) + 1
                                     for i in ids), 2)

    def test_nouveautes_recentes_et_dans_le_style(self):
        voisins = {"m-voisin%d" % i: ("Voisin %d" % i, 0.5) for i in range(10)}
        noms = [n for _, n in reco.nouveautes(LB().sorties(), {}, voisins, MAINTENANT)]
        self.assertEqual(sorted(noms), ["Neuf %d" % i for i in range(5)])

    def test_meme_artiste_sans_confondre(self):
        self.assertFalse(Polyfin._meme_artiste("Air", {"Artists": ["Air Supply"]}))
        self.assertTrue(Polyfin._meme_artiste("Air", {"Artists": ["Air & Beck"]}))
        self.assertTrue(Polyfin._meme_artiste("Earth, Wind & Fire", {"Artists": ["Earth, Wind & Fire"]}))


class Passage(unittest.TestCase):
    def setUp(self):
        self.dossier = tempfile.TemporaryDirectory()
        self.store = Store(os.path.join(self.dossier.name, "r.db"))
        self.polyfin = FauxPolyfin()
        self.travail = Travail(self.store, self.polyfin, LB(), ["authentik-admins"])
        self.store.lier("s1", ["authentik-admins"], "u1", "alice", "jeton-1", "recos-1")

    def tearDown(self):
        self.store.base.close()
        self.dossier.cleanup()

    def test_playlists_creees_puis_remplacees_puis_recreees(self):
        self.store.deposer("s1", [], {"Été": [["Air", "Sexy Boy"], ["Absent", "x"]]})
        self.store.choisir("s1", ["Été"])
        self.travail.tour()
        noms = sorted(n for n, _ in self.polyfin.listes.values())
        self.assertEqual(noms, ["Nouveautés", "Recommandations", "Été (Spotify)"])
        self.assertEqual(self.store.listes("s1")[0]["trouves"], 1)
        self.assertGreater(self.store.compte("s1")["prochain"], time.time() + 6 * 86400)
        avant = self.store.generee("s1", "reco")
        self.store.demander("s1")
        self.travail.tour()
        self.assertEqual(self.store.generee("s1", "reco"), avant)
        del self.polyfin.listes[avant]
        self.store.demander("s1")
        self.travail.tour()
        self.assertNotEqual(self.store.generee("s1", "reco"), avant)

    def test_verrou_de_groupe(self):
        self.store.connexion("s1", ["family"])
        self.travail.tour()
        self.assertEqual(self.polyfin.listes, {})

    def test_jeton_revoque_et_panne_sans_contenu_au_journal(self):
        self.polyfin.refus = 500
        with self.assertLogs("recos", logging.INFO) as journal:
            self.travail.tour()
        self.assertEqual(self.store.compte("s1")["etat"], "echec")
        self.polyfin.refus = 401
        self.store.demander("s1")
        with self.assertLogs("recos", logging.INFO) as suite:
            self.travail.tour()
        self.assertEqual(self.store.compte("s1")["prochain"], JAMAIS)
        for mot in ("alice", "jeton-1", "Sexy", "s1"):
            self.assertNotIn(mot, " ".join(journal.output + suite.output))
        self.assertNotIn("alice", self.travail.mesures())

    def test_arret_pendant_le_calcul(self):
        self.polyfin.pistes_artiste = lambda c, a: self.store.effacer("s1") or []
        self.travail.tour()
        self.assertEqual(self.polyfin.listes, {})
        self.assertIsNone(self.store.compte("s1"))


class OIDC:
    identites = {}

    def adresse(self, etat, nonce, verificateur):
        return "https://auth.example/?state=" + etat

    def identite(self, code, nonce, verificateur):
        return (*self.identites[code], code)


class Page(unittest.TestCase):
    ORIGINE = "http://recos.test"

    def setUp(self):
        self.dossier = tempfile.TemporaryDirectory()
        self.store = Store(os.path.join(self.dossier.name, "r.db"))
        self.polyfin = FauxPolyfin()
        travail = Travail(self.store, self.polyfin, LB(), ["authentik-admins"])
        OIDC.identites = {"admin": ("s1", ["authentik-admins"], "<b>A"), "membre": ("s2", ["family"], "B"),
                          "autre": ("s3", ["authentik-admins"], "C")}
        self.app = serveur.App(self.ORIGINE, OIDC(), self.store, self.polyfin, travail, "https://tv.example")
        gestionnaire = type("G", (serveur.Gestionnaire,), {"app": self.app})
        self.serveur = serveur.ThreadingHTTPServer(("127.0.0.1", 0), gestionnaire)
        threading.Thread(target=self.serveur.serve_forever, daemon=True).start()

    def tearDown(self):
        self.serveur.shutdown()
        self.serveur.server_close()
        self.store.base.close()
        self.dossier.cleanup()

    def appel(self, methode, chemin, cookie="", corps=None, **entetes):
        c = http.client.HTTPConnection("127.0.0.1", self.serveur.server_port, timeout=10)
        c.request(methode, chemin, corps, {"Cookie": cookie, **entetes})
        r = c.getresponse()
        texte = r.read().decode()
        c.close()
        return r.status, r.headers, texte

    def connecter(self, qui):
        _, h, _ = self.appel("GET", "/connexion")
        etat = h["Location"].split("state=")[1]
        _, h, _ = self.appel("GET", "/oidc/retour?code=%s&state=%s" % (qui, etat), "etat=" + etat)
        cookie = h["Set-Cookie"].split(";")[0]
        _, _, texte = self.appel("GET", "/", cookie)
        jeton = next(s["csrf"] for k, s in self.app.sessions.items() if cookie.endswith(k))
        return cookie, jeton, texte

    def poster(self, chemin, cookie, csrf, origine=ORIGINE, **champs):
        corps = urllib.parse.urlencode({"csrf": csrf, **champs}, doseq=True)
        return self.appel("POST", chemin, cookie, corps, Origin=origine)

    def test_identite_groupe_csrf_liaison_depot_effacement(self):
        self.assertEqual(self.appel("GET", "/oidc/retour?code=admin&state=x", "etat=y")[0], 400)
        membre, jeton_membre, _ = self.connecter("membre")
        self.assertEqual(self.appel("GET", "/", membre)[0], 403)
        self.assertEqual(self.poster("/activer", membre, jeton_membre)[0], 403)

        cookie, csrf, texte = self.connecter("admin")
        self.assertIn("activer mes recommandations", texte)
        self.assertIn("&lt;b&gt;A", texte)
        self.assertEqual(self.poster("/activer", cookie, "faux")[0], 403)
        self.assertEqual(self.poster("/activer", cookie, csrf, origine="https://pirate.example")[0], 403)
        depot = archive({"Playlist1.json": {"playlists": [{"name": "<i>L", "items": [
            {"track": {"artistName": "Air", "trackName": "T"}}]}]}})
        entetes = {"Origin": self.ORIGINE, "X-CSRF": csrf}
        self.assertEqual(self.appel("POST", "/export", cookie, depot, **entetes)[0], 409)

        self.assertEqual(self.poster("/activer", cookie, csrf)[0], 303)
        self.assertIn("123456", self.appel("GET", "/", cookie)[2])
        self.assertIsNone(self.store.compte("s1"))  # rien sans approbation dans Polyfin
        self.polyfin.approuve = ("u1", "alice", "jeton-1")
        self.assertIn("alice", self.appel("GET", "/", cookie)[2])
        self.poster("/confirmer", cookie, csrf)

        self.assertEqual(self.appel("POST", "/export", cookie, depot, **entetes)[0], 200)
        self.assertEqual(self.appel("POST", "/export", cookie, b"x", **entetes)[0], 400)
        self.assertEqual(self.appel("POST", "/export", cookie, depot, Origin=self.ORIGINE, **{"X-CSRF": "non"})[0], 403)
        self.assertIn("&lt;i&gt;L", self.appel("GET", "/", cookie)[2])

        # Le même compte Polyfin ne se lie pas à une deuxième personne.
        autre, csrf_autre, _ = self.connecter("autre")
        self.poster("/activer", autre, csrf_autre)
        self.appel("GET", "/", autre)
        self.poster("/confirmer", autre, csrf_autre)
        self.assertIn("déjà lié à une autre personne", self.appel("GET", "/", autre)[2])
        self.assertIsNone(self.store.compte("s3"))

        self.store.noter_generee("s1", "reco", "p9")
        self.assertEqual(self.poster("/effacer", cookie, csrf, playlists="oui")[0], 303)
        self.assertIsNone(self.store.compte("s1"))
        self.assertEqual(self.store.listes("s1"), [])
        self.assertEqual(self.polyfin.supprimees, ["p9"])
        self.assertIn("jeton-1", self.polyfin.deconnectes)

    def test_entetes_et_taille(self):
        cookie, csrf, _ = self.connecter("admin")
        _, h, _ = self.appel("GET", "/", cookie)
        self.assertIn("default-src 'none'", h["Content-Security-Policy"])
        # « no-referrer » ferait envoyer « Origin: null » par les navigateurs : tous les formulaires refusés.
        self.assertEqual(h["Referrer-Policy"], "same-origin")
        self.assertEqual(self.poster("/activer", cookie, csrf, origine="null")[0], 403)
        gros = {"Origin": self.ORIGINE, "Content-Length": str(10**9)}
        self.assertEqual(self.appel("POST", "/export", cookie, b"", **gros)[0], 413)


class Defauts(Page):
    """Un test par défaut relevé à la relecture."""

    test_identite_groupe_csrf_liaison_depot_effacement = test_entetes_et_taille = None

    def lier(self, qui="admin", ident="u1", jeton="jeton-1"):
        cookie, csrf, _ = self.connecter(qui)
        self.poster("/activer", cookie, csrf)
        self.polyfin.approuve = (ident, "compte-" + ident, jeton)
        self.appel("GET", "/", cookie)
        self.poster("/confirmer", cookie, csrf)
        self.polyfin.approuve = None
        return cookie, csrf

    def deposer(self, cookie, csrf, depot):
        return self.appel("POST", "/export", cookie, depot, Origin=self.ORIGINE, **{"X-CSRF": csrf})

    def test_1_valeur_impossible_ne_bloque_pas_la_base(self):
        cookie, csrf = self.lier()
        piege = {"StreamingHistory0.json": '[{"endTime":"2026-01-01 00:00","artistName":"A\\ud800",'
                 '"trackName":"T","msPlayed":99999999999999999999999}]',
                 "Playlist1.json": '{"playlists":[{"name":"N\\ud800","items":[{"track":{"artistName":"A",'
                 '"trackName":"T\\ud800"}}]}]}'}
        self.assertEqual(self.deposer(cookie, csrf, archive(piege))[0], 200)
        with self.assertRaises(Exception):
            self.store.deposer("s1", [(1, 2**70, "a", "b")], {})
        self.assertEqual(self.deposer(cookie, csrf, archive({"StreamingHistory0.json": [
            {"endTime": "2026-01-02 00:00", "artistName": "A", "trackName": "T", "msPlayed": 90000}]}))[0], 200)
        self.assertEqual(self.store.nombre_ecoutes("s1"), 1)

    def test_2_zip_hostile(self):
        def compresse(methode):
            tampon = io.BytesIO()
            with zipfile.ZipFile(tampon, "w", methode) as z:
                z.writestr("Playlist1.json", '{"playlists": []}')
            return tampon.getvalue()

        for methode in (zipfile.ZIP_BZIP2, zipfile.ZIP_LZMA):
            with self.assertRaises(spotify.Refus):
                spotify.lire(compresse(methode))
        with self.assertRaises(spotify.Refus):
            spotify.lire(archive({"Playlist1.json": "[" + "[]," * 1_000_000 + "[]]"}))
        with self.assertRaises(spotify.Refus):
            spotify.lire(archive({"Playlist1.json": '{"playlists": 3}'}))
        enorme = archive({"f%05d" % i: "" for i in range(5000)})
        with mock.patch.object(zipfile, "ZipFile", side_effect=AssertionError("index lu")), \
                self.assertRaises(spotify.Refus):
            spotify.lire(enorme)
        self.assertLessEqual(spotify.MAX_FICHIER, 20 * 1024 * 1024)

    def test_3_jeton_garde_jusqu_a_la_revocation(self):
        cookie, csrf = self.lier()
        self.store.noter_generee("s1", "reco", "p9")
        self.polyfin.panne = "URLError"
        self.poster("/effacer", cookie, csrf, playlists="oui")
        self.assertIsNone(self.store.compte("s1"))
        texte = self.appel("GET", "/", cookie)[2]
        self.assertIn("1 playlist", texte)
        self.assertIn("pas encore retiré", texte)
        self.assertEqual(self.store.revocation_en_attente("s1"), 1)
        self.app.travail.tour()
        self.assertEqual(self.store.revocation_en_attente("s1"), 1)
        self.polyfin.panne = None
        self.app.travail.tour()
        self.assertEqual(self.store.revocation_en_attente("s1"), 0)
        self.assertEqual(self.polyfin.deconnectes, ["jeton-1"])

    def test_3b_playlist_en_echec_revoque_quand_meme(self):
        cookie, csrf = self.lier()
        self.store.noter_generee("s1", "reco", "p9")
        self.polyfin.supprimer = mock.Mock(side_effect=Erreur("polyfin", 500))
        self.poster("/effacer", cookie, csrf, playlists="oui")
        self.assertEqual(self.polyfin.deconnectes, ["jeton-1"])

    def test_4_et_8_consentement_complet_et_retention_reelle(self):
        _, _, accueil = self.connecter("admin")
        for mot in ("extensions", "accès complet", "administrateur", "sauvegardes", "noms de playlists",
                    "5 semaines", "restauration", "30 jours", "ListenBrainz"):
            self.assertIn(mot, accueil)
        cookie, _ = self.lier()
        texte = self.appel("GET", "/", cookie)[2]
        self.assertIn("5 semaines", texte)
        self.assertNotIn("14 jours", texte)

    def test_5_demandeur_montre_et_compte_confirme(self):
        cookie, csrf, _ = self.connecter("admin")
        self.poster("/activer", cookie, csrf)
        self.assertEqual(self.polyfin.demandeur, "admin")
        self.polyfin.approuve = ("u1", "compte-victime", "jeton-v", True)
        texte = self.appel("GET", "/", cookie)[2]
        self.assertIsNone(self.store.compte("s1"))  # rien tant que le nom n'est pas confirmé
        self.assertIn("compte-victime", texte)
        self.assertIn("administrateur", texte)
        self.poster("/refuser", cookie, csrf)
        self.assertIsNone(self.store.compte("s1"))
        self.assertEqual(self.polyfin.deconnectes, ["jeton-v"])

    def test_5b_liaison_abandonnee_revoquee_apres_delai(self):
        cookie, csrf, _ = self.connecter("admin")
        self.poster("/activer", cookie, csrf)
        self.polyfin.approuve = ("u1", "c", "jeton-oublie")
        self.appel("GET", "/", cookie)
        self.app.travail.tour()
        self.assertEqual(self.polyfin.deconnectes, [])
        with mock.patch("time.time", return_value=time.time() + 3600):
            self.app.travail.tour()
        self.assertEqual(self.polyfin.deconnectes, ["jeton-oublie"])

    def test_6_consentement_expire_retrait_de_groupe_et_deconnexion(self):
        cookie, csrf = self.lier()
        with mock.patch("time.time", return_value=time.time() + 31 * 86400):
            self.app.travail.tour()
            self.assertIn("recos_comptes_actifs 0", self.app.travail.mesures())
        self.assertEqual(self.polyfin.listes, {})
        OIDC.identites["admin"] = ("s1", [], "A")
        self.store.demander("s1")
        self.connecter_sans_csrf("admin")
        self.app.travail.tour()
        self.assertEqual(self.polyfin.listes, {})
        self.assertEqual(self.poster("/deconnexion", cookie, csrf)[0], 303)
        self.assertNotIn("Bonjour", self.appel("GET", "/", cookie)[2])

    def connecter_sans_csrf(self, qui):
        _, h, _ = self.appel("GET", "/connexion")
        etat = h["Location"].split("state=")[1]
        self.appel("GET", "/oidc/retour?code=%s&state=%s" % (qui, etat), "etat=" + etat)

    def test_7_alerte_tient_pendant_le_nouvel_essai(self):
        self.lier()
        travail = self.app.travail
        self.polyfin.refus = 500
        travail.tour()
        self.assertIn("recos_comptes_en_echec 0", travail.mesures())
        self.store.demander("s1")
        travail.tour()
        self.assertIn("recos_comptes_en_echec 1", travail.mesures())
        pendant = []
        self.polyfin.ecoutes = lambda c: pendant.append(travail.mesures()) or []
        self.polyfin.refus = None
        self.store.demander("s1")
        travail.tour()
        self.assertIn("recos_comptes_en_echec 1", pendant[0])
        self.assertIn("recos_comptes_en_echec 0", travail.mesures())

    def test_9_quotas(self):
        cookie, csrf = self.lier()
        listes = lambda debut, n: {"Playlist1.json": {"playlists": [
            {"name": "L%d" % i, "items": [{"track": {"artistName": "A", "trackName": "T"}}]}
            for i in range(debut, debut + n)]}}
        self.assertEqual(self.deposer(cookie, csrf, archive(listes(0, 60)))[0], 200)
        self.assertEqual(self.deposer(cookie, csrf, archive(listes(60, 60)))[0], 200)
        self.assertEqual(len(self.store.listes("s1")), 100)  # ce qui tient est gardé
        self.assertIn("20 playlist(s) non gardée(s)", self.appel("GET", "/", cookie)[2])
        codes = [self.deposer(cookie, csrf, archive(listes(0, 1)))[0] for _ in range(12)]
        self.assertIn(429, codes)
        self.assertGreater(self.store._tous("pragma max_page_count")[0][0] , 0)
        self.assertLessEqual(self.store._tous("pragma max_page_count")[0][0] * 4096, 400 * 1024 * 1024)

    def test_9b_gros_import_par_tranches(self):
        self.lier()
        self.store.deposer("s1", [], {"L%d" % i: [["A", "T%d" % j] for j in range(600)] for i in range(3)})
        self.store.choisir("s1", ["L0", "L1", "L2"])
        self.app.travail.tour()
        self.assertEqual(sum(x["choisie"] for x in self.store.listes("s1")), 2)
        self.assertLessEqual(self.store.compte("s1")["prochain"], time.time())


FORGE = r"""
import io, os, resource, sys, tempfile, zipfile
sys.path.insert(0, sys.argv[1])
import spotify
from store import Store

if sys.argv[2] == "forger":
    emoji, objets, valeurs = "\U0001F3B5" * 290, int(sys.argv[4]), int(sys.argv[5])
    with zipfile.ZipFile(sys.argv[3], "w", zipfile.ZIP_DEFLATED) as z:
        for f in range(8):  # playlists aux titres longs, tous différents
            listes = []
            for l in range(7):
                items = ",".join('{"track":{"artistName":"%07d%s","trackName":"%07d%s"}}' % (
                    f * 10000 + l * 1000 + i, emoji, i, emoji) for i in range(1000))
                listes.append('{"name":"L%d-%d","items":[%s]}' % (f, l, items))
            z.writestr("Playlist%d.json" % f, '{"playlists":[' + ",".join(listes) + "]}")
        # structure lourde, lue quand le reste est accumulé
        gros = ",".join(['{"":0}'] * objets + ['"\U0001F3B5x"'] * valeurs)
        z.writestr("YourLibrary.json", '{"x":[' + gros + "]}")
        z.writestr(zipfile.ZipInfo("remplissage.bin"), b"0" * 50000000)  # corps proche de 60 Mo
else:
    contenu = open(sys.argv[3], "rb").read()
    try:
        ecoutes, listes = spotify.lire(contenu)
        Store(tempfile.mkdtemp(dir=os.path.dirname(sys.argv[3])) + "/r.db").deposer("s" * 64, ecoutes, listes)
    except Exception:  # seul le pic compte
        pass
    print(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024)
"""


class Memoire(unittest.TestCase):
    def test_export_forge_reste_sous_la_limite_du_pod(self):
        app = os.path.join(os.path.dirname(__file__), "../../k8s/applications/catalog/recos/app")
        commande = [sys.executable, "-I", "-B", "-c", FORGE, app]
        with tempfile.TemporaryDirectory() as dossier:
            # Au plafond de structure de l'ancienne version, puis au plafond actuel.
            for objets, valeurs in (("495000", "1450000"), ("148000", "440000")):
                zip_ = os.path.join(dossier, objets + ".zip")
                subprocess.run([*commande, "forger", zip_, objets, valeurs], check=True)
                pic = int(subprocess.run([*commande, "lire", zip_], check=True, capture_output=True,
                                         text=True).stdout)
                self.assertLess(pic, 420, "pic en Mo, limite du pod 768 Mi")


class Relecture2(Page):
    test_identite_groupe_csrf_liaison_depot_effacement = test_entetes_et_taille = None
    lier, deposer = Defauts.lier, Defauts.deposer

    def test_1_page_d_approbation_qui_montre_le_demandeur(self):
        cookie, csrf, _ = self.connecter("admin")
        self.poster("/activer", cookie, csrf)
        texte = self.appel("GET", "/", cookie)[2]
        self.assertIn("https://tv.example/admin/me/quick-connect", texte)
        self.assertNotIn("/web/#/quickconnect", texte)

    def test_6_se_deconnecter_laisse_la_session_authentik(self):
        _, _, texte = self.connecter("admin")
        self.assertIn("session Authentik reste ouverte", texte)

    def test_verrou_de_depot_libre_avant_la_reponse(self):
        cookie, csrf = self.lier()
        libre, repondre = [], serveur.Gestionnaire.repondre

        def observer(gestionnaire, *a, **k):
            libre.append(self.app.un_depot.acquire(blocking=False))
            if libre[-1]:
                self.app.un_depot.release()
            repondre(gestionnaire, *a, **k)

        entetes = {"Origin": self.ORIGINE, "X-CSRF": csrf}
        with mock.patch.object(self.serveur.RequestHandlerClass, "repondre", observer):
            self.assertEqual(self.appel("POST", "/export", cookie, b"x", **entetes)[0], 400)
        self.assertEqual(libre, [True])


class Quotas(unittest.TestCase):
    def setUp(self):
        self.dossier = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.dossier.cleanup()

    def ouvrir(self):
        s = Store(os.path.join(self.dossier.name, "r.db"))
        self.addCleanup(s.base.close)
        return s

    def lignes(self, n, debut=0):
        return [(debut + i, 90000, "Artiste numéro %d" % i, "Un titre de longueur ordinaire %d" % i)
                for i in range(n)]

    def test_4_dix_comptes_au_maximum_ne_remplissent_pas_la_base(self):
        reduits = [(stockage, "MAX_BASE"), (stockage, "MAX_ECOUTES"), (spotify, "BUDGET_ECOUTES"),
                   (spotify, "BUDGET_LISTES")]
        for module, nom in reduits:  # même proportion, vingt fois plus petit
            p = mock.patch.object(module, nom, getattr(module, nom, 0) // 20, create=True)
            p.start()
            self.addCleanup(p.stop)
        store = self.ouvrir()
        for i in range(10):
            store.deposer("%064d" % i, self.lignes(12000), {})
        gardees = store.nombre_ecoutes("%064d" % 9)
        self.assertGreater(gardees, 2000)
        self.assertLess(gardees, 12000)
        self.assertEqual(max(x[0] for x in store.ecoutes("%064d" % 9)), 11999)  # les plus récentes

    def test_4b_base_pleine_erreur_propre_et_effacement_possible(self):
        with mock.patch.object(stockage, "MAX_BASE", 1024 * 1024):
            store = self.ouvrir()
            store.lier("s1", ["authentik-admins"], "u1", "a", "j1", "d1")
            with self.assertRaises(stockage.Quota):
                for i in range(50):
                    store.deposer("s%d" % (i + 1), self.lignes(1000, i * 1000), {})
            with self.assertRaises(stockage.Quota):
                for i in range(100000):
                    store.a_revoquer("s2", "x%d" % i, "j" * 200, 0)
            store.effacer("s1")
            self.assertIsNone(store.compte("s1"))
            self.assertEqual(store.revocation_en_attente("s1"), 1)

    def test_5_revocation_en_panne_ne_bloque_pas_les_calculs(self):
        store = self.ouvrir()
        polyfin = FauxPolyfin()
        travail = Travail(store, polyfin, LB(), ["authentik-admins"])
        store.lier("s1", ["authentik-admins"], "u1", "a", "j1", "d1")
        store.a_revoquer("s2", "d2", "j2", 0)
        polyfin.deconnecter = mock.Mock(side_effect=RuntimeError("imprévu"))
        travail.tour()
        self.assertEqual(store.compte("s1")["etat"], "ok")
        self.assertEqual(store.revocation_en_attente("s2"), 1)


class Jeton(unittest.TestCase):
    def test_champs_du_jeton_verifies(self):
        oidc = serveur.OIDC("https://i/", "recos", "s", "https://r/oidc/retour")
        oidc._decouverte = {"issuer": "https://i/", "token_endpoint": "https://i/t"}
        bon = {"iss": "https://i/", "aud": "recos", "exp": time.time() + 60, "nonce": "n", "sub": "s1"}

        def reponse(champs):
            charge = base64.urlsafe_b64encode(json.dumps(champs).encode()).decode().rstrip("=")
            return mock.patch("urllib.request.urlopen",
                              return_value=io.BytesIO(json.dumps({"id_token": "a.%s.b" % charge}).encode()))

        with reponse(bon):
            self.assertEqual(oidc.identite("c", "n", "v")[0], "s1")
        for faux in ({"iss": "x"}, {"aud": "x"}, {"exp": 1}, {"nonce": "x"}, {"sub": ""}):
            with reponse({**bon, **faux}), self.assertRaises(ValueError):
                oidc.identite("c", "n", "v")


if __name__ == "__main__":
    unittest.main()
