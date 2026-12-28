"""Stockage SQLite des recommandations. Requêtes toujours paramétrées.

Gardé par personne : la liaison (identifiant Authentik, compte et jeton Polyfin), les écoutes de
l'export Spotify réduites à date, durée, artiste, titre, et les playlists à importer.
"""

import contextlib
import json
import os
import sqlite3
import threading
import time

import spotify

SCHEMA = """
create table if not exists comptes(
  sub text primary key, groupes text not null, polyfin_id text not null unique,
  polyfin_nom text not null, jeton text not null, appareil text not null,
  dernier_passage real not null default 0, prochain real not null default 0,
  etat text not null default 'en_attente', resume text not null default '{}',
  confirme real not null default 0, echecs integer not null default 0);
create table if not exists revocations(
  appareil text primary key, sub text not null, jeton text not null, apres real not null);
create table if not exists ecoutes(
  sub text not null, ts integer not null, ms integer not null, artiste text not null,
  titre text not null, primary key(sub, ts, artiste, titre));
create table if not exists listes(
  sub text not null, nom text not null, titres text not null, choisie integer not null default 0,
  liste text, trouves integer not null default 0, primary key(sub, nom));
create table if not exists generees(
  sub text not null, genre text not null, liste text not null, primary key(sub, genre));
"""
JAMAIS = 4102444800.0  # 2100 : plus de passage automatique (reconnexion demandée)
# Taille maximale de la base : la copie de sauvegarde tient aussi sur 1 Gi. Les quotas par personne
# sont dans spotify.py.
MAX_ECOUTES = spotify.MAX_ECOUTES
MAX_BASE = 350 * 1024 * 1024


class Quota(ValueError):
    """Plus de place ; le message est montré à la personne."""


@contextlib.contextmanager
def _place():
    try:
        yield
    except sqlite3.OperationalError as erreur:
        if "full" not in str(erreur):
            raise
        raise Quota("Le service n'a plus de place. Rien n'a été ajouté ; prévenez l'administrateur.") from None


class Store:
    def __init__(self, chemin):
        self.chemin = chemin
        self.verrou = threading.RLock()
        os.close(os.open(chemin, os.O_CREAT, 0o600))
        self.base = sqlite3.connect(chemin, check_same_thread=False, isolation_level=None)
        self.base.row_factory = sqlite3.Row
        self.base.execute("pragma secure_delete=on")
        self.base.execute("pragma journal_mode=wal")
        self.base.executescript(SCHEMA)
        page = self.base.execute("pragma page_size").fetchone()[0]
        # PRAGMA ne prend pas de paramètre lié ; la valeur est un entier calculé ici.
        self.base.execute("pragma max_page_count=%d" % (MAX_BASE // page))  # nosemgrep: formatted-sql-query, sqlalchemy-execute-raw-query

    @contextlib.contextmanager
    def transaction(self):
        """Tout ou rien : quelle que soit l'erreur, aucune transaction ne reste ouverte."""
        with self.verrou, _place():
            self.base.execute("begin immediate")
            try:
                yield
                self.base.execute("commit")
            except BaseException:
                if self.base.in_transaction:
                    self.base.execute("rollback")
                raise

    def _tous(self, sql, args=()):
        with self.verrou, _place():
            return self.base.execute(sql, args).fetchall()

    def compte(self, sub):
        lignes = self._tous("select * from comptes where sub=?", (sub,))
        return dict(lignes[0]) if lignes else None

    def comptes(self):
        return [dict(x) for x in self._tous("select * from comptes order by prochain")]

    def actif(self, sub, appareil):
        """Vrai tant que la liaison qui a lancé le travail existe encore."""
        return bool(self._tous("select 1 from comptes where sub=? and appareil=?", (sub, appareil)))

    def lier(self, sub, groupes, polyfin_id, nom, jeton, appareil):
        """Enregistre la liaison confirmée. Faux si ce compte Polyfin appartient à une autre personne."""
        with self.transaction():
            if self._tous("select 1 from comptes where polyfin_id=? and sub<>?", (polyfin_id, sub)):
                return False
            # L'ancien jeton n'est pas oublié : il attend sa révocation.
            self._tous("insert or replace into revocations select appareil,sub,jeton,0 from comptes "
                       "where sub=? and jeton<>?", (sub, jeton))
            self._tous("delete from revocations where appareil=?", (appareil,))
            self._tous(
                "insert into comptes(sub,groupes,polyfin_id,polyfin_nom,jeton,appareil,confirme) "
                "values(?,?,?,?,?,?,?) on conflict(sub) do update set groupes=excluded.groupes, "
                "polyfin_id=excluded.polyfin_id, polyfin_nom=excluded.polyfin_nom, jeton=excluded.jeton, "
                "appareil=excluded.appareil, confirme=excluded.confirme, prochain=0, etat='en_attente', echecs=0",
                (sub, json.dumps(sorted(groupes)), polyfin_id, nom, jeton, appareil, time.time()))
        return True

    # --- jetons à révoquer : gardés jusqu'à ce que Polyfin ait confirmé ---
    def a_revoquer(self, sub, appareil, jeton, apres):
        self._tous("insert or replace into revocations values(?,?,?,?)", (appareil, sub, jeton, apres))

    def revocations(self):
        return [dict(x) for x in self._tous("select * from revocations where apres<=?", (time.time(),))]

    def revoquee(self, appareil):
        self._tous("delete from revocations where appareil=?", (appareil,))

    def revocation_en_attente(self, sub):
        return self._tous("select count(*) from revocations where sub=?", (sub,))[0][0]

    def connexion(self, sub, groupes):
        """Chaque connexion Authentik redit les groupes et prolonge le consentement."""
        self._tous("update comptes set groupes=?, confirme=? where sub=?",
                   (json.dumps(sorted(groupes)), time.time(), sub))

    def passage(self, sub, etat, prochain, resume=None):
        self._tous("update comptes set dernier_passage=?, etat=?, prochain=? where sub=?",
                   (time.time(), etat, prochain, sub))
        if etat in ("ok", "echec"):  # un nouvel essai en cours n'efface pas les échecs
            self._tous("update comptes set echecs=case when ?='ok' then 0 else echecs+1 end where sub=?",
                       (etat, sub))
        if resume is not None:
            self._tous("update comptes set resume=? where sub=?", (json.dumps(resume), sub))

    def demander(self, sub):
        self._tous("update comptes set prochain=0 where sub=? and prochain<?", (sub, JAMAIS))

    def deposer(self, sub, ecoutes, listes):
        """Ajoute un export en une fois. Au-delà des quotas, garde ce qui tient et rend ce qui part."""
        with self.transaction():
            avant = self.nombre_ecoutes(sub)
            neuves = spotify.recentes(ecoutes)
            self.base.executemany("insert or ignore into ecoutes values(?,?,?,?,?)",
                                  ((sub, *e) for e in neuves))
            ajoutees = self.nombre_ecoutes(sub) - avant
            octets, nombre, trop = 0, 0, []
            for ligne, artiste, titre in self.base.execute(
                    "select rowid,artiste,titre from ecoutes where sub=? order by ts desc", (sub,)):
                octets += spotify.cout(artiste, titre)
                nombre += 1
                if octets > spotify.BUDGET_ECOUTES or nombre > MAX_ECOUTES:
                    trop.append((ligne,))
            self.base.executemany("delete from ecoutes where rowid=?", trop)
            gardees = spotify.Listes()
            for x in self.listes(sub):
                gardees.ajouter(x["nom"], x["titres"])
            gardees.ignorees = 0
            for nom, titres in listes.items():
                avant_ignorees = gardees.ignorees
                gardees.ajouter(nom, titres)
                if gardees.ignorees == avant_ignorees:
                    self._tous("insert into listes(sub,nom,titres) values(?,?,?) "
                               "on conflict(sub,nom) do update set titres=excluded.titres",
                               (sub, nom, json.dumps(titres, ensure_ascii=False)))
            return {"ecoutes": ajoutees,
                    "listes_ignorees": gardees.ignorees + getattr(listes, "ignorees", 0),
                    "ecoutes_ignorees": len(trop) + len(ecoutes) - len(neuves)}

    def ecoutes(self, sub):
        return [tuple(x) for x in self._tous("select ts,ms,artiste,titre from ecoutes where sub=?", (sub,))]

    def nombre_ecoutes(self, sub):
        return self._tous("select count(*) from ecoutes where sub=?", (sub,))[0][0]

    def listes(self, sub):
        return [dict(x, titres=json.loads(x["titres"]))
                for x in self._tous("select * from listes where sub=? order by nom", (sub,))]

    def choisir(self, sub, noms):
        for nom in noms:
            self._tous("update listes set choisie=1 where sub=? and nom=?", (sub, nom))

    def importee(self, sub, nom, liste, trouves):
        self._tous("update listes set choisie=0, liste=?, trouves=? where sub=? and nom=?",
                   (liste, trouves, sub, nom))

    def generee(self, sub, genre):
        lignes = self._tous("select liste from generees where sub=? and genre=?", (sub, genre))
        return lignes[0][0] if lignes else None

    def generees(self, sub):
        return [x[0] for x in self._tous("select liste from generees where sub=?", (sub,))]

    def noter_generee(self, sub, genre, liste):
        self._tous("insert or replace into generees values(?,?,?)", (sub, genre, liste))

    def effacer(self, sub):
        """Efface les données. Les jetons passent d'abord dans les révocations à faire."""
        with self.verrou:
            with self.transaction():
                jetons = self._tous("select appareil,jeton from comptes where sub=?", (sub,))
                # Effacer d'abord libère la place : l'effacement marche même base pleine.
                for sql in ("delete from comptes where sub=?", "delete from ecoutes where sub=?",
                            "delete from listes where sub=?", "delete from generees where sub=?"):
                    self._tous(sql, (sub,))
                for appareil, jeton in jetons:
                    self.a_revoquer(sub, appareil, jeton, 0)
                self._tous("update revocations set apres=0 where sub=?", (sub,))
            self._tous("pragma wal_checkpoint(truncate)")
            # La copie pour la sauvegarde contient encore la personne : elle sera refaite.
            copie = os.path.join(os.path.dirname(self.chemin), "sauvegarde", os.path.basename(self.chemin))
            if os.path.exists(copie):
                os.unlink(copie)
