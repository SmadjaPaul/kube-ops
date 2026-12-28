"""Le passage d'une personne : imports demandés, puis Recommandations et Nouveautés."""

import json
import logging
import threading
import time

import reco
from clients import Erreur
from store import JAMAIS

SEMAINE, REESSAI = 7 * 86400, 6 * 3600
MIN_NOUVEAUTES = 3
# Sans visite de la page (nouvelle preuve Authentik : compte actif, groupes), le calcul s'arrête.
VALIDITE = 30 * 86400
# Titres d'anciennes playlists cherchés par passage : une personne n'occupe pas toute la file.
IMPORT_PAR_PASSAGE = 1000
journal = logging.getLogger("recos")


class Arret(Exception):
    """La personne a tout arrêté pendant le travail."""


class Travail:
    def __init__(self, store, polyfin, listenbrainz, groupes_admis):
        self.store, self.polyfin, self.lb = store, polyfin, listenbrainz
        self.groupes_admis = set(groupes_admis)
        self.dernier_tour = time.time()
        # Tenu autour de « créer puis noter » une playlist et pendant un effacement.
        self.verrou_ecriture = threading.RLock()

    def admis(self, compte):
        return (time.time() - compte["confirme"] <= VALIDITE
                and bool(self.groupes_admis & set(json.loads(compte["groupes"]))))

    def _verifier(self, c):
        self.dernier_tour = time.time()
        actuel = self.store.compte(c["sub"])
        if not actuel or actuel["appareil"] != c["appareil"] or not self.admis(actuel):
            raise Arret

    def _trouver(self, c, paires, chercher):
        for artiste, nom in paires:
            self._verifier(c)
            yield artiste, chercher(c, artiste, nom)

    def importer(self, c):
        budget = IMPORT_PAR_PASSAGE
        for liste in self.store.listes(c["sub"]):
            if not liste["choisie"]:
                continue
            if budget < IMPORT_PAR_PASSAGE and len(liste["titres"]) > budget:  # au moins une
                break
            budget -= len(liste["titres"])
            trouves = self._trouver(c, liste["titres"], self.polyfin.chercher)
            ids = [i for _, i in trouves if i]
            ident = liste["liste"]
            with self.verrou_ecriture:
                self._verifier(c)
                if ids and not (ident and self.polyfin.remplacer(c, ident, ids)):
                    ident = self.polyfin.creer(c, liste["nom"] + " (Spotify)", ids)
                self.store.importee(c["sub"], liste["nom"], ident, len(ids))

    def publier(self, c, genre, nom, ids):
        with self.verrou_ecriture:
            self._verifier(c)
            ident = self.store.generee(c["sub"], genre)
            if not (ident and self.polyfin.remplacer(c, ident, ids)):
                ident = self.polyfin.creer(c, nom, ids)
            self.store.noter_generee(c["sub"], genre, ident)

    def revoquer(self):
        """Déconnecte chez Polyfin les jetons abandonnés ; le jeton reste tant que ce n'est pas fait."""
        try:
            attente = self.store.revocations()
        except Exception as erreur:
            journal.error("revocations illisibles : %s", type(erreur).__name__)
            return
        for r in attente:
            try:
                try:
                    self.polyfin.deconnecter(r)
                except Erreur as erreur:
                    if erreur.code != 401:  # 401 : déjà révoqué
                        raise
                self.store.revoquee(r["appareil"])
            except Exception as erreur:  # jamais bloquant : le jeton reste noté
                journal.info("revocation reportee : %s", type(erreur).__name__)

    def recommander(self, c):
        maintenant = time.time()
        titres, artistes = reco.profil(self.store.ecoutes(c["sub"]), self.polyfin.ecoutes(c), maintenant)
        if not artistes:
            return {"message": "Pas encore d'écoutes : écoutez dans Polyfin ou déposez votre export Spotify."}
        graines, voisins = reco.voisinage(artistes, self.lb)
        self._verifier(c)
        def pistes(artiste):
            self._verifier(c)
            return self.polyfin.pistes_artiste(c, artiste)

        ids = reco.recommandations(titres, graines, voisins, pistes)
        if ids:
            self.publier(c, "reco", "Recommandations", ids)
        sorties = reco.nouveautes(self.lb.sorties(), graines, voisins, maintenant)
        neufs = reco.selection(self._trouver(c, sorties, self.polyfin.chercher_sortie),
                               reco.TAILLE_NOUVEAUTES)
        # Trop peu de sorties trouvées : la playlist de la semaine précédente reste.
        if len(neufs) >= MIN_NOUVEAUTES:
            self.publier(c, "nouveautes", "Nouveautés", neufs)
        return {"recommandations": len(ids), "nouveautes": len(neufs)}

    def passer(self, sub):
        c = self.store.compte(sub)
        if not c:
            return
        try:
            # Les imports et les demandes pendant le travail remettent `prochain` à 0.
            self.store.passage(sub, "en_cours", time.time() + REESSAI)
            self.importer(c)
            resume = self.recommander(c)
            self._verifier(c)
            # Un dépôt ou une demande arrivés pendant le calcul ont remis `prochain` à 0.
            encore = self.store.compte(sub)["prochain"] == 0 or any(x["choisie"] for x in self.store.listes(sub))
            # 1 : repasse au prochain tour, après les demandes nouvelles des autres.
            suite = 1 if encore else time.time() + SEMAINE
            self.store.passage(sub, "ok", suite, resume)
            journal.info("passage reussi")
        except Arret:
            journal.info("passage interrompu")
        except Erreur as erreur:
            if erreur.code == 401 and str(erreur).startswith("polyfin"):
                self.store.passage(sub, "reconnecter", JAMAIS)
                journal.info("liaison expiree")
            else:
                self.store.passage(sub, "echec", time.time() + REESSAI)
                journal.error("passage en echec : %s", erreur)
        except Exception as erreur:  # le type seul : un message peut contenir un titre
            self.store.passage(sub, "echec", time.time() + REESSAI)
            journal.error("passage en echec : %s", type(erreur).__name__)

    def tour(self):
        self.dernier_tour = time.time()
        for c in self.store.comptes():
            if c["prochain"] <= time.time() and self.admis(c):
                try:
                    self.passer(c["sub"])
                except Exception as erreur:  # un compte ne retient pas les autres
                    journal.error("passage en echec : %s", type(erreur).__name__)
        self.revoquer()  # après les calculs : un Polyfin lent ne les retarde pas

    def boucle(self, reveil: threading.Event):
        while True:
            try:
                self.tour()
            except Exception as erreur:
                journal.error("tour en echec : %s", type(erreur).__name__)
            reveil.wait(60)
            reveil.clear()

    def mesures(self):
        comptes = [c for c in self.store.comptes() if self.admis(c)]
        valeurs = {
            "recos_comptes_actifs": len(comptes),
            "recos_comptes_en_echec": sum(c["echecs"] >= 2 for c in comptes),
            "recos_comptes_a_reconnecter": sum(c["etat"] == "reconnecter" for c in comptes),
            "recos_dernier_tour_timestamp_seconds": int(self.dernier_tour),
        }
        return "".join("# TYPE %s gauge\n%s %d\n" % (n, n, v) for n, v in valeurs.items())
