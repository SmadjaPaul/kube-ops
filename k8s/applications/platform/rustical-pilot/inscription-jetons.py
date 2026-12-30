"""Inscription du jeton d'application de l'assistant dans RustiCal (PLT-1155, docs/operations/assistants-contacts.md).

La passerelle MCP calcule, pour une personne, le jeton `<id>_<secret>` depuis la graine et son sujet Authentik
(`principals.id` de RustiCal = `jwt.sub`). Cette tâche n'inscrit que le hachage PBKDF2-SHA512 de ce jeton, au format
PHC, dans `app_tokens` (v0.20.3 : `id`, `principal`, `token`, `displayname`). Elle n'écrit rien d'autre, ne lit aucune
donnée d'agenda ou de contact, et ne touche que les sujets listés dans SUJETS (vide : aucun ; `*` : toute personne ayant un compte RustiCal). Graine absente ou courte,
schéma inattendu : les jetons de l'assistant sont retirés, rien n'est ajouté. Elle ne sort jamais sur une erreur : un
conteneur qui sort rendrait le pod indisponible. Rien n'est écrit dans le journal que des nombres.
"""
import base64
import hashlib
import os
import re
import signal
import sqlite3
import sys
import threading

NOM = "Assistant (agent personnel)"
COLONNES = {"app_tokens": {"id", "principal", "token", "displayname", "created_at", "last_used"},
            "principals": {"id"}}
SUJET = re.compile("[0-9a-f]{64}")
LONGUEUR = 32
TOURS = 1000  # comme RustiCal (v0.20.3) : jeton à forte entropie


class Refus(Exception):
    pass


def sha(texte):
    return hashlib.sha256(texte.encode()).hexdigest()


def jeton(graine, sujet):
    """Le même calcul que la passerelle (config.yaml, cible contacts). Renvoie (identifiant, jeton complet)."""
    ident = "ia" + sha(f"{graine}:contacts-id:{sujet}")[:16]
    return ident, f"{ident}_{sha(f'{graine}:contacts:{sujet}')}"


def phc(graine, sujet, complet):
    """PBKDF2-SHA512, sel dérivé de la graine : même entrée, même ligne, aucune réécriture à chaque passage.

    RustiCal (v0.20.3, `validate_app_token`) coupe le mot de passe au premier `_` : la partie avant sert à choisir la
    ligne (préfixe de `app_tokens.id`), et seule la partie après est vérifiée contre le hachage. On hache donc le
    secret seul. Longueur de sortie 32 octets, comme les hachages que RustiCal écrit lui-même."""
    sel = hashlib.sha256(f"{graine}:contacts-sel:{sujet}".encode()).digest()[:16]
    haché = hashlib.pbkdf2_hmac("sha512", complet.split("_", 1)[1].encode(), sel, TOURS, LONGUEUR)
    b64 = lambda octets: base64.b64encode(octets).decode().rstrip("=")
    return f"$pbkdf2-sha512$i={TOURS},l={LONGUEUR}${b64(sel)}${b64(haché)}"


def controler(base):
    for table, voulues in COLONNES.items():
        vues = {ligne[0] for ligne in base.execute("select name from pragma_table_info(?)", (table,))}
        if (vues != voulues) if table == "app_tokens" else not voulues <= vues:
            raise Refus(f"SCHEMA_INATTENDU table {table}")


def voulu(base, graine, sujets):
    """Écritures nécessaires, dans l'ordre. Un sujet sans compte RustiCal (jamais connecté) n'a pas de jeton."""
    controler(base)
    existants = {ident for (ident,) in base.execute("select id from principals")}
    attendus = {}
    if len(graine) >= 32:
        for sujet in (sorted(e for e in existants if SUJET.fullmatch(e)) if "*" in sujets else sujets):
            if sujet in existants:
                ident, complet = jeton(graine, sujet)
                attendus[ident] = (sujet, phc(graine, sujet, complet))
    ecritures = []
    for ident, principal, hache in base.execute("select id, principal, token from app_tokens where displayname = ?", (NOM,)):
        voulue = attendus.get(ident)
        if voulue is None or voulue[0] != principal:
            ecritures.append(("delete from app_tokens where id = ?", (ident,)))
        elif voulue[1] != hache:
            ecritures.append(("update app_tokens set token = ? where id = ?", (voulue[1], ident)))
    deja = {ident for (ident,) in base.execute("select id from app_tokens")}
    for ident, (sujet, hache) in sorted(attendus.items()):
        if ident not in deja:
            ecritures.append(("insert into app_tokens(id, principal, token, displayname) values (?, ?, ?, ?)",
                              (ident, sujet, hache, NOM)))
    return ecritures, len(attendus)


def passage(chemin, graine, sujets):
    base = sqlite3.connect(f"file:{chemin}?mode=rw", uri=True, timeout=5, isolation_level=None)  # jamais de création
    try:
        ecritures, nombre = voulu(base, graine, sujets)
        if ecritures:
            base.execute("begin immediate")
            try:
                ecritures, nombre = voulu(base, graine, sujets)  # recalculé sous le verrou
                for requete, valeurs in ecritures:
                    base.execute(requete, valeurs)
                base.execute("commit")
            except BaseException:
                base.execute("rollback")
                raise
        return nombre
    finally:
        base.close()


def lire(fichier):
    try:
        return open(fichier, encoding="utf-8").read().strip()
    except OSError:
        return ""


def main():
    arret = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: arret.set())
    signal.signal(signal.SIGINT, lambda *_: arret.set())
    dernier = None
    while not arret.is_set():
        sujets = [s for s in re.split(r"[\s,]+", os.environ.get("SUJETS", "")) if s == "*" or SUJET.fullmatch(s)]
        try:
            message = f"inscription assistant : jetons ouverts : {passage(os.environ['SQLITE_BASE'], lire(os.environ['GRAINE_FICHIER']), sujets)}"
        except Refus as refus:
            message = f"inscription assistant : rien n'est écrit : {refus}"
        except Exception as erreur:  # noqa: BLE001 — le type seul, jamais une valeur
            message = f"inscription assistant : passage en échec ({type(erreur).__name__})"
        if message != dernier:
            print(message, flush=True)
            dernier = message
        arret.wait(int(os.environ.get("INTERVALLE_S", "60")))


if __name__ == "__main__":
    sys.exit(main())
