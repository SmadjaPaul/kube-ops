"""Accès des assistants à TREK (docs/operations/voyages-assistant.md).

La passerelle MCP calcule, pour chaque personne, le jeton "trekoa_" + sha256(graine:trek:sujet Authentik). Cette tâche
n'inscrit que son empreinte, dans les tables OAuth de TREK 5.3.0, avec des portées sans suppression de voyage ni
partage. Comptes ouverts : tous les comptes reliés à Authentik, un jeton par personne. Écritures : oauth_clients,
oauth_tokens, et le module mcp, activé une seule fois (à la première inscription) : un administrateur qui le coupe
ensuite reste obéi.

Une session révoquée le reste, pour ce compte, quelle que soit la graine : tant qu'une ligne révoquée existe, rien n'est
recréé pour lui (réouverture : --rouvrir). Schéma inattendu ou graine absente : les jetons actifs sont retirés si leurs
colonnes sont lisibles. Un compte qui n'est plus relié perd son jeton. La tâche ne s'arrête jamais sur une erreur : un
conteneur qui sort rendrait le pod indisponible. Elle publie trek_assistant_erreur (1 : accès fermé, voir le journal).
"""

import hashlib
import http.server
import json
import os
import re
import secrets
import signal
import sqlite3
import sys
import threading

VERSION_RELUE = "5.3.0"
CLIENT = "assistant-passerelle"
NOM = "Assistant (agent personnel)"
PORTEES = [
    "trips:read", "trips:write", "places:read", "places:write", "reservations:read", "reservations:write",
    "budget:read", "budget:write", "packing:read", "packing:write", "todos:read", "todos:write", "files:read",
    "geo:read",
]
ECHEANCE = "2999-01-01 00:00:00"
# Tables écrites : colonnes exactes. Une colonne de plus ou de moins arrête toute écriture.
ECRITES = {
    "oauth_clients": {"id", "user_id", "name", "client_id", "client_secret_hash", "redirect_uris", "allowed_scopes",
                      "created_at", "is_public", "created_via", "allows_client_credentials"},
    "oauth_tokens": {"id", "client_id", "user_id", "access_token_hash", "refresh_token_hash", "scopes",
                     "access_token_expires_at", "refresh_token_expires_at", "revoked_at", "created_at",
                     "parent_token_id", "audience"},
    "addons": {"id", "name", "description", "type", "icon", "enabled", "config", "sort_order"},
}
LUES = {"users": {"id", "role", "is_guest", "oidc_sub", "oidc_issuer"}}
ETAT = {"erreur": 0, "inscrit": 0}


class Refus(Exception):
    pass


def empreinte(texte):
    return hashlib.sha256(texte.encode()).hexdigest()


def jeton(graine, sujet):
    """Le même calcul que la passerelle (config.yaml, cible trek)."""
    return "trekoa_" + empreinte(f"{graine}:trek:{sujet}")


def lire_graine(fichier):
    try:
        with open(fichier, encoding="utf-8") as f:
            return f.read()
    except OSError:
        return ""


def controler_schema(base):
    for table, voulues in {**ECRITES, **LUES}.items():
        vues = {ligne[0] for ligne in base.execute("select name from pragma_table_info(?)", (table,))}
        if (vues != voulues) if table in ECRITES else not voulues <= vues:
            raise Refus(f"SCHEMA_INATTENDU table {table} (relu pour TREK {VERSION_RELUE})")


def comptes(base, emetteur):
    """Tous les comptes reliés à Authentik (administrateur ou non), hors invités. L'accès à TREK lui-même est borné par
    les liaisons de l'application Authentik (groupes authentik-admins et family)."""
    return sorted(
        (compte, sujet) for compte, sujet, iss in base.execute(
            "select id, oidc_sub, oidc_issuer from users where is_guest = 0")
        if sujet and re.fullmatch("[0-9a-f]{64}", sujet) and (iss or "").rstrip("/") == emetteur.rstrip("/"))


def voulu(base, graine, emetteur):
    """Renvoie les écritures nécessaires, dans l'ordre, et le nombre de comptes ouverts."""
    try:
        controler_schema(base)
        if len(graine) < 32:
            raise Refus("GRAINE_ABSENTE")
        ouverts = comptes(base, emetteur)
    except Refus as refus:
        refus.ecritures = retirer(base, set())
        raise
    # Une session révoquée par la personne le reste, pour elle seule : rien n'est recréé pour ce compte.
    revoques = {uid for (uid,) in base.execute(
        "select distinct user_id from oauth_tokens where client_id = ? and revoked_at is not null", (CLIENT,))}
    voulus = {uid: empreinte(jeton(graine, sujet)) for uid, sujet in ouverts if uid not in revoques}
    ecritures = retirer(base, {(uid, hache) for uid, hache in voulus.items()})
    if not voulus:
        return ecritures, 0
    portees = json.dumps(PORTEES)
    client = base.execute("select allowed_scopes from oauth_clients where client_id = ?", (CLIENT,)).fetchone()
    if client is None:
        ecritures.append((
            "insert into oauth_clients(id, user_id, name, client_id, client_secret_hash, redirect_uris, "
            "allowed_scopes, is_public, created_via, allows_client_credentials) "
            "values (?, null, ?, ?, ?, '[]', ?, 0, 'assistant', 0)",
            (CLIENT, NOM, CLIENT, empreinte(secrets.token_hex(32)), portees)))
        ecritures.append(("update addons set enabled = 1 where id = 'mcp' and enabled = 0", ()))
    elif client[0] != portees:
        ecritures.append(("update oauth_clients set allowed_scopes = ? where client_id = ?", (portees, CLIENT)))
    audience = os.environ["APP_URL"].rstrip("/") + "/mcp"
    for uid, attendu in sorted(voulus.items()):
        ligne = base.execute(
            "select user_id, scopes, audience from oauth_tokens where access_token_hash = ?", (attendu,)).fetchone()
        if ligne is None:
            ecritures.append((
                "insert into oauth_tokens(client_id, user_id, access_token_hash, refresh_token_hash, scopes, "
                "access_token_expires_at, refresh_token_expires_at, audience) values (?, ?, ?, ?, ?, ?, ?, ?)",
                (CLIENT, uid, attendu, empreinte(secrets.token_hex(32)), portees, ECHEANCE, ECHEANCE, audience)))
        elif (ligne[1], ligne[2]) != (portees, audience):
            ecritures.append(("update oauth_tokens set scopes = ?, audience = ? where access_token_hash = ?",
                              (portees, audience, attendu)))
    return ecritures, len(voulus)


def retirer(base, gardes):
    """Retire les jetons actifs de ce client qui ne sont pas un des jetons attendus (compte, empreinte). Une ligne
    révoquée reste. Sur un schéma inattendu, ne demande que les colonnes lues ici ; si elles manquent, rien."""
    colonnes = {ligne[1] for ligne in base.execute("pragma table_info(oauth_tokens)")}
    if not {"id", "client_id", "user_id", "access_token_hash", "revoked_at"} <= colonnes:
        return []
    return [
        ("delete from oauth_tokens where id = ?", (ident,))
        for ident, compte, hache in base.execute(
            "select id, user_id, access_token_hash from oauth_tokens where client_id = ? and revoked_at is null",
            (CLIENT,))
        if (compte, hache) not in gardes
    ]


def ouvrir_base(chemin):
    # mode=rw : la tâche ne crée jamais la base de TREK.
    base = sqlite3.connect(f"file:{chemin}?mode=rw", uri=True, timeout=5, isolation_level=None)
    base.execute("pragma foreign_keys = on")
    return base


def passage(chemin, graine, emetteur):
    """Un passage. Renvoie le nombre de comptes ouverts ; lève Refus sans rien ajouter."""
    base = ouvrir_base(chemin)
    try:
        try:
            ecritures, ouverts = voulu(base, graine, emetteur)
        except Refus as refus:
            ecrire(base, refus.ecritures)
            raise
        if ecritures:
            base.execute("begin immediate")  # recalculé sous le verrou : TREK a pu écrire entre-temps
            try:
                ecritures, ouverts = voulu(base, graine, emetteur)
                for requete, valeurs in ecritures:
                    base.execute(requete, valeurs)
                base.execute("commit")
                print(f"cle de l'assistant : {len(ecritures)} écriture(s), comptes ouverts : {ouverts}", flush=True)
            except BaseException:
                base.execute("rollback")
                raise
        return ouverts
    finally:
        base.close()


def rouvrir(chemin):
    """Geste du propriétaire après une révocation : efface les lignes révoquées de ce client, rien d'autre."""
    base = ouvrir_base(chemin)
    try:
        controler_schema(base)
        nombre = base.execute(
            "delete from oauth_tokens where client_id = ? and revoked_at is not null", (CLIENT,)).rowcount
        print(f"cle de l'assistant : {nombre} révocation(s) effacée(s)", flush=True)
    finally:
        base.close()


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


class Mesures(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        texte = "".join(f"# TYPE trek_assistant_{nom} gauge\ntrek_assistant_{nom} {valeur}\n"
                        for nom, valeur in ETAT.items()).encode()
        self.send_response(200)
        self.send_header("content-type", "text/plain; version=0.0.4")
        self.end_headers()
        self.wfile.write(texte)

    def log_message(self, *_):
        pass


def main():
    if sys.argv[1:] == ["--rouvrir"]:
        rouvrir(os.environ["SQLITE_BASE"])
        return
    arret = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: arret.set())
    signal.signal(signal.SIGINT, lambda *_: arret.set())
    serveur = http.server.ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT_MESURES", "9464"))), Mesures)
    threading.Thread(target=serveur.serve_forever, daemon=True).start()
    dernier = None
    while not arret.is_set():
        try:
            ouverts = passage(os.environ["SQLITE_BASE"], lire_graine(os.environ["GRAINE_FICHIER"]),
                              os.environ["OIDC_ISSUER"])
            ETAT.update(erreur=0, inscrit=ouverts)
            message = f"cle de l'assistant : comptes ouverts : {ouverts}"
        except Refus as refus:
            ETAT.update(erreur=1, inscrit=0)
            message = f"cle de l'assistant : rien n'est écrit : {refus}"
        except Exception as erreur:  # noqa: BLE001 — ne jamais sortir ; le type seul, jamais une valeur
            ETAT.update(erreur=1)
            message = f"cle de l'assistant : passage en échec ({type(erreur).__name__})"
        if message != dernier:
            print(message, flush=True)
            dernier = message
        arret.wait(int(os.environ.get("INTERVALLE_S", "60")))
    serveur.shutdown()


if __name__ == "__main__":
    main()
