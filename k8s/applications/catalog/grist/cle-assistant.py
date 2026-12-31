"""Accès des assistants à Grist (docs/operations/assistants-enrolement.md, route « tableaux »).

La passerelle MCP calcule, pour chaque personne, la clé API sha256(graine:grist:sujet Authentik) en hexadécimal. Cette
tâche l'inscrit dans la colonne users.api_key de chaque compte dont Grist a gardé le sujet Authentik (GRIST_IDP_EXTRA_PROPS=sub :
users.options.ssoExtraInfo.sub, relevé à la connexion). Aucune clé à créer ni à copier. Écriture : users.api_key seulement,
et le fichier d'état de la tâche (empreintes, jamais une clé).

Une clé propre à la personne n'est jamais remplacée. Une clé inscrite par la tâche puis supprimée par la personne
(Paramètres du compte) n'est pas recréée (réouverture : --rouvrir). Graine absente, compte sans sujet, graine changée ou
schéma inattendu : les clés de la tâche sont retirées si leurs colonnes sont lisibles. La tâche ne sort jamais sur une
erreur : un conteneur qui sort rendrait le pod indisponible. Elle écrit sur la sortie standard, sans valeur secrète.
"""

import hashlib
import json
import os
import re
import signal
import sqlite3
import sys
import threading

VERSION_RELUE = "1.7.23"
# Colonnes lues ; users.api_key est la seule colonne écrite.
COLONNES = {"id", "api_key", "options", "type"}


class Refus(Exception):
    pass


def calcul(graine, sujet):
    """Le même calcul que la passerelle (config.yaml, cible tableaux)."""
    return hashlib.sha256(f"{graine}:grist:{sujet}".encode()).hexdigest()


def trace(cle):
    return hashlib.sha256(cle.encode()).hexdigest()


def lire_graine(fichier):
    try:
        with open(fichier, encoding="utf-8") as f:
            return f.read()
    except OSError:
        return ""


def controler_schema(base):
    vues = {ligne[0] for ligne in base.execute("select name from pragma_table_info('users')")}
    if not COLONNES <= vues:
        raise Refus(f"SCHEMA_INATTENDU table users (relu pour Grist {VERSION_RELUE})")


def sujets(base):
    """Comptes de connexion dont Grist a gardé un sujet Authentik (64 chiffres hexadécimaux)."""
    trouves = {}
    for utilisateur, options, genre in base.execute("select id, options, type from users"):
        if genre not in (None, "login"):
            continue
        try:
            sujet = json.loads(options or "{}").get("ssoExtraInfo", {}).get("sub")
        except (ValueError, AttributeError):
            continue
        if isinstance(sujet, str) and re.fullmatch("[0-9a-f]{64}", sujet):
            trouves[utilisateur] = sujet
    return trouves


def lire_etat(chemin):
    try:
        with open(chemin, encoding="utf-8") as f:
            etat = json.load(f)
        return {str(k): v for k, v in etat.items()} if isinstance(etat, dict) else {}
    except (OSError, ValueError):
        return {}


def ecrire_etat(chemin, etat):
    tmp = f"{chemin}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(etat, f, sort_keys=True)
    os.replace(tmp, chemin)


def voulu(base, graine, etat):
    """Renvoie (écritures, nouvel état, comptes ouverts, clés propres laissées en place)."""
    try:
        controler_schema(base)
        if len(graine) < 32:
            raise Refus("GRAINE_ABSENTE")
        ouverts = sujets(base)
    except Refus as refus:
        refus.ecritures = retirer(base, etat, {})
        raise
    nouvel = dict(etat)
    attendues = {str(compte): calcul(graine, sujet) for compte, sujet in ouverts.items()}
    ecritures = retirer(base, etat, attendues)
    for compte in list(nouvel):
        if compte not in attendues:
            del nouvel[compte]
    actuelles = {str(i): cle for i, cle in base.execute("select id, api_key from users")}
    propres = 0
    for compte, cle in sorted(attendues.items()):
        actuelle = actuelles.get(compte) or ""
        ancien = etat.get(compte)
        if actuelle == cle:
            nouvel[compte] = trace(cle)
        elif not actuelle and ancien is not None:
            continue  # inscrite puis supprimée par la personne : rien n'est recréé pour ce compte (--rouvrir)
        elif not actuelle or (ancien is not None and trace(actuelle) == ancien):
            # compte sans clé, ou clé de la tâche d'une ancienne graine (retirée plus haut) : la clé voulue
            ecritures.append(("update users set api_key = ? where id = ? and (api_key is null or api_key = '')",
                              (cle, int(compte))))
            nouvel[compte] = trace(cle)
        else:
            propres += 1  # une clé de la personne : jamais remplacée
    return ecritures, nouvel, len(attendues), propres


def retirer(base, etat, attendues):
    """Retire les clés inscrites par la tâche (empreinte gardée dans l'état) qui ne sont plus celles attendues."""
    ecritures = []
    for compte, empreinte in etat.items():
        ligne = base.execute("select api_key from users where id = ?", (int(compte),)).fetchone()
        if ligne and ligne[0] and trace(ligne[0]) == empreinte and attendues.get(compte) != ligne[0]:
            ecritures.append(("update users set api_key = null where id = ? and api_key = ?", (int(compte), ligne[0])))
    return ecritures


def ouvrir_base(chemin):
    # mode=rw : la tâche ne crée jamais la base de Grist.
    base = sqlite3.connect(f"file:{chemin}?mode=rw", uri=True, timeout=10, isolation_level=None)
    base.execute("pragma foreign_keys = on")
    return base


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


def passage(chemin, graine, fichier_etat):
    """Un passage. Renvoie le nombre de comptes ouverts ; lève Refus après avoir retiré les clés de la tâche."""
    base = ouvrir_base(chemin)
    try:
        etat = lire_etat(fichier_etat)
        try:
            ecritures, nouvel, ouverts, propres = voulu(base, graine, etat)
        except Refus as refus:
            ecrire(base, refus.ecritures)
            if refus.ecritures:
                ecrire_etat(fichier_etat, {})
            raise
        if ecritures or nouvel != etat:
            base.execute("begin immediate")  # recalculé sous le verrou : Grist a pu écrire entre-temps
            try:
                ecritures, nouvel, ouverts, propres = voulu(base, graine, etat)
                for requete, valeurs in ecritures:
                    base.execute(requete, valeurs)
                base.execute("commit")
            except BaseException:
                base.execute("rollback")
                raise
            if nouvel != etat:
                ecrire_etat(fichier_etat, nouvel)
            print(f"cle de l'assistant : {len(ecritures)} écriture(s), comptes ouverts : {ouverts}, clés propres laissées : {propres}",
                  flush=True)
        return ouverts
    finally:
        base.close()


def rouvrir(fichier_etat):
    """Geste du propriétaire après une suppression : oublie l'état, la clé de chaque compte est recréée au passage suivant."""
    ecrire_etat(fichier_etat, {})
    print("cle de l'assistant : état effacé", flush=True)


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
        arret.wait(int(os.environ.get("INTERVALLE_S", "30")))


if __name__ == "__main__":
    main()
