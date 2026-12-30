"""Accès des assistants à Karakeep (docs/operations/assistants-enrolement.md, route « favoris »).

La passerelle MCP calcule, pour chaque personne, la clé "ak2_<keyId>_<secret>" : keyId = 20 premiers caractères et
secret = les 32 suivants de sha256(graine:karakeep:sujet Authentik). Cette tâche n'inscrit que l'empreinte
(base64 de sha256 du secret, le format de Karakeep 0.36.0) dans la table apiKey, pour chaque compte relié à
Authentik. Aucune clé à créer ni à copier. Écritures : la table apiKey seulement, et le fichier d'état de la tâche.

Une clé supprimée par la personne (réglages Karakeep) le reste : l'état garde le keyId déjà inscrit pour ce compte ;
s'il manque dans la base, rien n'est recréé (réouverture : --rouvrir). Schéma inattendu ou graine absente : les clés de
la tâche sont retirées si leurs colonnes sont lisibles. Un compte qui n'est plus relié perd sa clé. La tâche ne sort
jamais sur une erreur : un conteneur qui sort rendrait le pod indisponible. Elle écrit sur la sortie standard, sans
valeur secrète.
"""

import base64
import hashlib
import json
import os
import re
import secrets
import signal
import sqlite3
import sys
import threading
import time

VERSION_RELUE = "0.36.0"
NOM = "Assistant (agent personnel)"
# Pas de portée « fullaccess », ni de portée admin : lectures et écritures courantes, jamais d'administration.
PORTEES = ["bookmarks:readwrite", "lists:readwrite", "tags:readwrite", "highlights:readwrite", "assets:read"]
# Tables écrites ou lues : colonnes exactes pour la table écrite, au moins ces colonnes pour les tables lues.
ECRITE = {"apiKey": {"id", "name", "createdAt", "lastUsedAt", "keyId", "keyHash", "scopes", "userId"}}
LUES = {"account": {"accountId", "providerId", "userId"}, "user": {"id"}}


class Refus(Exception):
    pass


def calcul(graine, sujet):
    """Le même calcul que la passerelle (config.yaml, cible favoris). Renvoie (keyId, secret)."""
    h = hashlib.sha256(f"{graine}:karakeep:{sujet}".encode()).hexdigest()
    return h[:20], h[20:52]


def empreinte(secret):
    return base64.b64encode(hashlib.sha256(secret.encode()).digest()).decode()


def lire_graine(fichier):
    try:
        with open(fichier, encoding="utf-8") as f:
            return f.read()
    except OSError:
        return ""


def controler_schema(base):
    for table, voulues in {**ECRITE, **LUES}.items():
        vues = {ligne[0] for ligne in base.execute("select name from pragma_table_info(?)", (table,))}
        if (vues != voulues) if table in ECRITE else not voulues <= vues:
            raise Refus(f"SCHEMA_INATTENDU table {table} (relu pour Karakeep {VERSION_RELUE})")


def comptes(base):
    """Comptes reliés à Authentik : un compte « credential » a pour accountId l'identifiant interne, jamais 64 chiffres
    hexadécimaux. L'accès à Karakeep lui-même est borné par les liaisons de l'application Authentik."""
    return sorted(
        (utilisateur, sujet) for utilisateur, sujet, fournisseur in base.execute(
            "select userId, accountId, providerId from account")
        if fournisseur != "credential" and re.fullmatch("[0-9a-f]{64}", sujet or ""))


def lire_etat(chemin):
    try:
        with open(chemin, encoding="utf-8") as f:
            etat = json.load(f)
        return etat if isinstance(etat, dict) else {}
    except (OSError, ValueError):
        return {}


def ecrire_etat(chemin, etat):
    tmp = f"{chemin}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(etat, f, sort_keys=True)
    os.replace(tmp, chemin)


def retirer(base, gardes):
    """Retire les clés de cette tâche (nom constant) qui ne sont pas une des clés attendues (compte, keyId)."""
    colonnes = {ligne[1] for ligne in base.execute("pragma table_info(apiKey)")}
    if not {"id", "name", "keyId", "userId"} <= colonnes:
        return []
    return [
        ("delete from apiKey where id = ?", (ident,))
        for ident, compte, cle in base.execute("select id, userId, keyId from apiKey where name = ?", (NOM,))
        if (compte, cle) not in gardes
    ]


def voulu(base, graine, etat):
    """Renvoie (écritures, nouvel état, nombre de comptes ouverts)."""
    try:
        controler_schema(base)
        if len(graine) < 32:
            raise Refus("GRAINE_ABSENTE")
        ouverts = comptes(base)
    except Refus as refus:
        refus.ecritures = retirer(base, set())
        raise
    presentes = {(compte, cle) for compte, cle in base.execute("select userId, keyId from apiKey where name = ?", (NOM,))}
    portees = json.dumps(PORTEES)
    voulus = {}
    nouvel = dict(etat)
    for compte, sujet in ouverts:
        cle, secret = calcul(graine, sujet)
        deja = etat.get(compte)
        if deja is not None and (compte, deja) not in presentes:
            continue  # inscrite puis supprimée par la personne : rien n'est recréé pour ce compte (--rouvrir)
        voulus[compte] = (cle, secret)
    ecritures = retirer(base, {(compte, cle) for compte, (cle, _) in voulus.items()})
    for compte, (cle, secret) in sorted(voulus.items()):
        ligne = base.execute("select userId, keyHash, scopes from apiKey where keyId = ?", (cle,)).fetchone()
        if ligne is None:
            ecritures.append((
                "insert into apiKey(id, name, createdAt, keyId, keyHash, scopes, userId) values (?, ?, ?, ?, ?, ?, ?)",
                (secrets.token_hex(12), NOM, int(time.time()), cle, empreinte(secret), portees, compte)))
        elif ligne[0] == compte and (ligne[1], ligne[2]) != (empreinte(secret), portees):
            ecritures.append(("update apiKey set keyHash = ?, scopes = ? where keyId = ?",
                              (empreinte(secret), portees, cle)))
        nouvel[compte] = cle
    return ecritures, nouvel, len(voulus)


def ouvrir_base(chemin):
    # mode=rw : la tâche ne crée jamais la base de Karakeep.
    base = sqlite3.connect(f"file:{chemin}?mode=rw", uri=True, timeout=10, isolation_level=None)
    base.execute("pragma foreign_keys = on")
    return base


def passage(chemin, graine, fichier_etat):
    """Un passage. Renvoie le nombre de comptes ouverts ; lève Refus sans rien ajouter."""
    base = ouvrir_base(chemin)
    try:
        etat = lire_etat(fichier_etat)
        try:
            ecritures, nouvel, ouverts = voulu(base, graine, etat)
        except Refus as refus:
            ecrire(base, refus.ecritures)
            raise
        if ecritures or nouvel != etat:
            base.execute("begin immediate")  # recalculé sous le verrou : Karakeep a pu écrire entre-temps
            try:
                ecritures, nouvel, ouverts = voulu(base, graine, etat)
                for requete, valeurs in ecritures:
                    base.execute(requete, valeurs)
                base.execute("commit")
            except BaseException:
                base.execute("rollback")
                raise
            if nouvel != etat:
                ecrire_etat(fichier_etat, nouvel)
            print(f"cle de l'assistant : {len(ecritures)} écriture(s), comptes ouverts : {ouverts}", flush=True)
        return ouverts
    finally:
        base.close()


def rouvrir(fichier_etat):
    """Geste du propriétaire après une suppression : oublie l'état, la clé de chaque compte est recréée au passage suivant."""
    ecrire_etat(fichier_etat, {})
    print("cle de l'assistant : état effacé", flush=True)


def ecrire(base, ecritures):
    if not ecritures:
        return
    base.execute("begin immediate")
    try:
        for requete, valeurs in ecritures:
            base.execute(requete, valeurs)
        base.execute("commit")
    except BaseException:
        base.execute("rollback")
        raise


def main():
    fichier_etat = os.environ["ETAT_FICHIER"]
    if sys.argv[1:] == ["--rouvrir"]:
        rouvrir(fichier_etat)
        return
    arret = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: arret.set())
    signal.signal(signal.SIGINT, lambda *_: arret.set())
    dernier = None
    while not arret.is_set():
        try:
            ouverts = passage(os.environ["SQLITE_BASE"], lire_graine(os.environ["GRAINE_FICHIER"]), fichier_etat)
            message = f"cle de l'assistant : comptes ouverts : {ouverts}"
        except Refus as refus:
            message = f"cle de l'assistant : rien n'est écrit : {refus}"
        except Exception as erreur:  # noqa: BLE001 — ne jamais sortir ; le type seul, jamais une valeur
            message = f"cle de l'assistant : passage en échec ({type(erreur).__name__})"
        if message != dernier:
            print(message, flush=True)
            dernier = message
        arret.wait(int(os.environ.get("INTERVALLE_S", "60")))


if __name__ == "__main__":
    main()
