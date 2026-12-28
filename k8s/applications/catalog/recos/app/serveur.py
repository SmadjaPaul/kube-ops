"""Page « Mes recommandations » : connexion Authentik, activation, export Spotify, effacement.

L'identité vient du jeton OIDC (`sub`), jamais d'un champ. La liaison avec Polyfin vient d'un code
Quick Connect que la personne approuve dans son propre compte : aucune comparaison de noms.
"""

import base64
import hashlib
import hmac
import html
import json
import logging
import os
import secrets
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.cookies import CookieError, SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# `python3 -I` ne met pas le dossier du script dans le chemin des modules.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import spotify  # noqa: E402
from clients import AGENT, Erreur, ListenBrainz, Polyfin  # noqa: E402
from store import Quota, Store  # noqa: E402
from travail import VALIDITE, Travail  # noqa: E402

SESSION_S, FLUX_S, LIAISON_S, DELAI_ACTUALISER = 3600, 600, 600, 3600
MAX_DEPOTS_JOUR, MAX_IMPORT, DUREE_ENVOI_S = 10, 20, 300
MAX_FORMULAIRE, MAX_EN_ATTENTE = 64 * 1024, 200
journal = logging.getLogger("recos")

SCRIPT = """
document.getElementById('depot').addEventListener('submit', async function (e) {
  e.preventDefault();
  const etat = document.getElementById('etat');
  const fichiers = document.getElementById('zip').files;
  for (const f of fichiers) {
    etat.textContent = 'Envoi de ' + f.name + '…';
    const r = await fetch('/export', {method: 'POST', body: f,
      headers: {'Content-Type': 'application/zip', 'X-CSRF': e.target.dataset.csrf}});
    const texte = await r.text();
    if (!r.ok) { etat.textContent = texte; return; }
  }
  location.reload();
});
"""
STYLE = ("body{font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:2rem auto;padding:0 1rem}"
         "button{font:inherit;padding:.4rem .9rem}.code{font-size:2.5rem;letter-spacing:.3rem}"
         "section{border-top:1px solid #8884;margin-top:1.5rem}@media(prefers-color-scheme:dark)"
         "{body{background:#111;color:#eee}a{color:#9cf}}")


def b64(octets):
    return base64.urlsafe_b64encode(octets).rstrip(b"=").decode()


class OIDC:
    def __init__(self, emetteur, client, secret, retour):
        self.emetteur, self.client, self.secret, self.retour = emetteur, client, secret, retour
        self._decouverte = None

    def decouverte(self):
        if not self._decouverte:
            url = self.emetteur.rstrip("/") + "/.well-known/openid-configuration"
            with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": AGENT}), timeout=15) as r:  # nosemgrep: dynamic-urllib-use-detected
                self._decouverte = json.load(r)
        return self._decouverte

    def adresse(self, etat, nonce, verificateur):
        parametres = {"response_type": "code", "client_id": self.client, "redirect_uri": self.retour,
                      "scope": "openid profile groups", "state": etat, "nonce": nonce,
                      "code_challenge": b64(hashlib.sha256(verificateur.encode()).digest()),
                      "code_challenge_method": "S256"}
        return self.decouverte()["authorization_endpoint"] + "?" + urllib.parse.urlencode(parametres)

    def identite(self, code, nonce, verificateur):
        corps = urllib.parse.urlencode({"grant_type": "authorization_code", "code": code,
                                        "redirect_uri": self.retour, "code_verifier": verificateur}).encode()
        base = base64.b64encode(("%s:%s" % (urllib.parse.quote(self.client, safe=""),
                                            urllib.parse.quote(self.secret, safe=""))).encode()).decode()
        requete = urllib.request.Request(self.decouverte()["token_endpoint"], data=corps, headers={
            "Authorization": "Basic " + base, "User-Agent": AGENT,
            "Content-Type": "application/x-www-form-urlencoded"})
        with urllib.request.urlopen(requete, timeout=15) as r:  # nosemgrep: dynamic-urllib-use-detected
            jeton = json.load(r)["id_token"]
        # Reçu directement du point de jeton en TLS, par un client confidentiel : OIDC Core
        # 3.1.3.7 admet la validation TLS à la place de la signature. Les champs sont vérifiés.
        charge = jeton.split(".")[1]
        d = json.loads(base64.urlsafe_b64decode(charge + "=" * (-len(charge) % 4)))
        audiences = d["aud"] if isinstance(d["aud"], list) else [d["aud"]]
        if (d["iss"] != self.decouverte()["issuer"] or self.client not in audiences
                or d["exp"] < time.time() or d.get("nonce") != nonce or not d.get("sub")):
            raise ValueError("jeton refuse")
        return (d["sub"], [g for g in d.get("groups") or [] if isinstance(g, str)], str(d.get("name") or ""),
                str(d.get("preferred_username") or d["sub"][:12]))


class App:
    def __init__(self, origine, oidc, store, polyfin, travail, polyfin_public):
        self.origine, self.oidc, self.store, self.polyfin, self.travail = origine, oidc, store, polyfin, travail
        self.polyfin_public = polyfin_public
        self.verrou = threading.Lock()
        self.sessions, self.flux, self.liaisons, self.depots = {}, {}, {}, {}
        self.reveil = threading.Event()
        self.un_depot = threading.Semaphore(1)
        self.securise = origine.startswith("https://")

    def garder(self, table, cle, valeur, duree):
        with self.verrou:
            maintenant = time.time()
            for k in [k for k, v in table.items() if v["fin"] < maintenant]:
                del table[k]
            while len(table) >= MAX_EN_ATTENTE:
                del table[next(iter(table))]
            table[cle] = {**valeur, "fin": maintenant + duree}

    def lire(self, table, cle):
        with self.verrou:
            v = table.get(cle)
            return v if v and v["fin"] >= time.time() else None

    def oublier(self, table, cle):
        with self.verrou:
            return table.pop(cle, None)

    def terminer_liaison(self, s):
        """Code approuvé : le jeton est reçu, mais la liaison attend la confirmation du nom."""
        attente = self.lire(self.liaisons, s["sub"])
        if not attente or "jeton" in attente:
            return None
        try:
            resultat = self.polyfin.terminer(attente)
        except Erreur as erreur:
            journal.info("liaison abandonnee : %s", erreur)
            self.oublier(self.liaisons, s["sub"])
            return "La liaison a échoué. Recommencez."
        if resultat:
            identifiant, nom, jeton, admin = resultat
            # Noté tout de suite : sans confirmation, il sera révoqué, même après un redémarrage.
            self.store.a_revoquer(s["sub"], attente["appareil"], jeton, attente["fin"])
            attente.update(polyfin_id=identifiant, nom=nom, jeton=jeton, admin=admin)
        return None

    def abandonner(self, sub):
        attente = self.oublier(self.liaisons, sub)
        if attente and "jeton" in attente:
            self.store.a_revoquer(sub, attente["appareil"], attente["jeton"], 0)
            self.travail.revoquer()

    def confirmer(self, s):
        attente = self.lire(self.liaisons, s["sub"])
        if not attente or "jeton" not in attente:
            return
        ancien = self.store.compte(s["sub"])
        if ancien and ancien["polyfin_id"] != attente["polyfin_id"]:
            s["message"] = ("Ce n'est pas le compte Polyfin déjà lié. Utilisez « Tout arrêter et effacer » "
                            "avant d'en lier un autre.")
        elif self.store.lier(s["sub"], s["groupes"], attente["polyfin_id"], attente["nom"], attente["jeton"],
                             attente["appareil"]):
            self.oublier(self.liaisons, s["sub"])
            self.travail.revoquer()
            self.reveil.set()
            return
        else:
            s["message"] = "Ce compte Polyfin est déjà lié à une autre personne."
        self.abandonner(s["sub"])

    def effacer(self, s, avec_playlists):
        sub, restantes = s["sub"], 0
        self.abandonner(sub)
        with self.travail.verrou_ecriture:
            c = self.store.compte(sub)
            listes = self.store.generees(sub)
            listes += [x["liste"] for x in self.store.listes(sub) if x["liste"]]
            self.store.effacer(sub)  # les jetons restent notés jusqu'à leur révocation
            if c and avec_playlists:
                for liste in listes:
                    try:
                        self.polyfin.supprimer(c, liste)
                    except Erreur as erreur:
                        if erreur.code != 404:
                            restantes += 1
            self.travail.revoquer()
        message = "Vos données sont effacées du service."
        if restantes:
            message += (" %d playlist(s) n'ont pas pu être supprimées : supprimez-les dans Polyfin." % restantes)
        if self.store.revocation_en_attente(sub):
            message += (" L'accès à votre compte n'est pas encore retiré : nouvel essai chaque minute. Vous "
                        "pouvez aussi déconnecter l'appareil « Recommandations musicales » ou « Demande de … » "
                        "dans Polyfin.")
        s["message"] = message

    def depot_permis(self, sub):
        with self.verrou:
            recents = [t for t in self.depots.get(sub, []) if t > time.time() - 86400]
            self.depots[sub] = recents + [time.time()] if len(recents) < MAX_DEPOTS_JOUR else recents
            return len(recents) < MAX_DEPOTS_JOUR


CONSENTEMENT = (
    "<h2>Ce que vous acceptez</h2><ul>"
    "<li>Polyfin donne au service un <strong>accès complet à votre compte</strong>. Si vous êtes "
    "administrateur de Polyfin, il a aussi tous les droits d'administration : <strong>ne liez pas un compte "
    "administrateur</strong>, liez un compte d'écoute ordinaire. Il ne s'en sert que pour lire vos écoutes et écrire ses playlists.</li>"
    "<li><strong>Ne saisissez jamais un code Quick Connect reçu de quelqu'un d'autre</strong> : seulement "
    "celui que cette page vous affiche.</li>"
    "<li>Hors de la maison, tout passe par Cloudflare (service extérieur), <strong>qui voit en clair</strong> "
    "ce que vous envoyez, dont le ZIP Spotify.</li>"
    "<li>« Se déconnecter » ferme seulement la session de cette page. Les sessions Authentik et Cloudflare "
    "restent ouvertes.</li>"
    "<li>Des noms d'artistes et de titres sont envoyés à ListenBrainz (service public), sans votre nom. Ils "
    "sont aussi recherchés dans Polyfin, dont les <strong>extensions</strong> musicales interrogent des "
    "services extérieurs avec ces mots.</li>"
    "<li>Sont gardés : la liaison, les écoutes de votre export (date, durée, artiste, titre), les titres et "
    "<strong>noms de playlists</strong>. L'<strong>administrateur</strong> de la maison peut techniquement "
    "lire cette base et ses <strong>sauvegardes</strong>.</li>"
    "<li>Après un effacement, les sauvegardes gardent vos données environ <strong>5 semaines</strong> (plus "
    "si la sauvegarde hebdomadaire ne tourne pas), et une <strong>restauration</strong> peut ramener des "
    "données effacées.</li>"
    "<li>Sans visite de cette page pendant <strong>30 jours</strong>, le calcul s'arrête jusqu'à votre "
    "prochaine connexion. Vous pouvez tout arrêter et effacer à tout moment.</li></ul>")


def page(titre, corps, rafraichir=False):
    meta = '<meta http-equiv="refresh" content="4">' if rafraichir else ""
    return ('<!doctype html><html lang="fr"><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">%s<title>%s</title>'
            '<link rel="stylesheet" href="/style.css"><h1>%s</h1>%s</html>') % (meta, titre, titre, corps)


def formulaire(s, action, bouton, champs=""):
    return ('<form method="post" action="%s"><input type="hidden" name="csrf" value="%s">%s'
            '<button>%s</button></form>') % (action, s["csrf"], champs, bouton)


def pied(s):
    return (formulaire(s, "/deconnexion", "Se déconnecter")
            + "<p><small>Ferme cette page seulement : votre session Authentik reste ouverte.</small></p>")


def vue(app, s, message):
    c = app.store.compte(s["sub"])
    attente = app.lire(app.liaisons, s["sub"])
    blocs = ["<p>Bonjour %s.</p>" % html.escape(s["nom"])]
    if message:
        blocs.append("<p><strong>%s</strong></p>" % html.escape(message))
    if attente and "jeton" in attente:
        droits = (" <strong>Ce compte est administrateur de Polyfin</strong> : le service aurait tous ses droits."
                  if attente["admin"] else "")
        blocs.append("<p>Code approuvé par le compte Polyfin <strong>%s</strong>.%s</p><p>Confirmez seulement si "
                     "c'est <em>votre</em> compte.</p>" % (html.escape(attente["nom"]), droits))
        blocs.append(formulaire(s, "/confirmer", "Oui, c'est mon compte") + formulaire(s, "/refuser", "Non, refuser"))
        return page("Mes recommandations", "".join(blocs) + pied(s))
    if attente:
        blocs.append(
            '<p>Ouvrez <a href="%s/admin/me/quick-connect" target="_blank" rel="noopener">la page Connexion '
            'rapide de Polyfin</a>, avec <em>votre</em> compte, et saisissez :</p><p class="code">%s</p>'
            "<p>Avant d'approuver, Polyfin doit afficher « %s ». N'utilisez pas un autre écran de saisie : "
            "il ne montre pas qui demande. Ne saisissez jamais un code qu'une autre personne vous a envoyé. "
            "Cette page se met à jour seule.</p>"
            % (html.escape(app.polyfin_public), html.escape(attente["code"]), html.escape(attente.get("nom_appareil", ""))))
        blocs.append(formulaire(s, "/annuler", "Annuler"))
        return page("Mes recommandations", "".join(blocs) + pied(s), rafraichir=True)
    if not c:
        blocs.append("<p>Si vous activez, chaque semaine vous recevez dans Polyfin deux playlists privées : "
                     "<em>Recommandations</em> et <em>Nouveautés</em>.</p>" + CONSENTEMENT)
        blocs.append(formulaire(s, "/activer", "J'accepte : activer mes recommandations"))
        return page("Mes recommandations", "".join(blocs) + pied(s))
    resume = json.loads(c["resume"])
    etats = {"en_attente": "Premier calcul prévu dans la minute.", "en_cours": "Calcul en cours (quelques minutes).",
             "ok": "Dernier calcul réussi.", "echec": "Le dernier calcul a échoué ; nouvel essai automatique.",
             "reconnecter": "Polyfin a révoqué l'accès. Reconnectez votre compte."}
    blocs.append("<p>Compte Polyfin lié : <strong>%s</strong>.</p><p>%s</p><p>Actif jusqu'au %s ; chaque "
                 "visite prolonge de 30 jours.</p>"
                 % (html.escape(c["polyfin_nom"]), etats[c["etat"]],
                    time.strftime("%d/%m/%Y", time.gmtime(c["confirme"] + VALIDITE))))
    if "message" in resume:
        blocs.append("<p>%s</p>" % html.escape(resume["message"]))
    elif resume:
        blocs.append("<p>Recommandations : %d titres. Nouveautés trouvées : %d.</p>"
                     % (resume.get("recommandations", 0), resume.get("nouveautes", 0)))
    if c["etat"] == "reconnecter":
        blocs.append(formulaire(s, "/activer", "Reconnecter Polyfin"))
    else:
        blocs.append(formulaire(s, "/actualiser", "Actualiser maintenant"))
    blocs.append(
        '<section><h2>Mon export Spotify</h2><p>Sur Spotify : Compte › Confidentialité › Télécharger vos données. '
        "« Données du compte » (quelques jours) contient les playlists et l'année écoulée ; « Historique de "
        "streaming étendu » (jusqu'à 30 jours) contient tout. Déposez le ZIP reçu, sans le décompresser.</p>"
        "<p>Seuls la date, la durée, l'artiste et le titre sont gardés. Le ZIP n'est pas conservé.</p>"
        '<form id="depot" data-csrf="%s"><input id="zip" type="file" accept=".zip" multiple required> '
        '<button>Envoyer</button></form><p id="etat"></p><p>Écoutes Spotify gardées : %d.</p></section>'
        % (s["csrf"], app.store.nombre_ecoutes(s["sub"])))
    listes = app.store.listes(s["sub"])
    if listes:
        lignes = []
        for x in listes:
            suite = " (importation demandée)" if x["choisie"] else (
                " (importée : %d sur %d trouvés)" % (x["trouves"], len(x["titres"])) if x["liste"] else "")
            lignes.append('<p><label><input type="checkbox" name="liste" value="%s"> %s, %d titres%s</label></p>'
                          % (html.escape(x["nom"]), html.escape(x["nom"]), len(x["titres"]), suite))
        blocs.append("<section><h2>Mes anciennes playlists</h2>%s</section>"
                     % formulaire(s, "/importer", "Importer la sélection", "".join(lignes)))
    case = ('<p><label><input type="checkbox" name="playlists" value="oui"> Supprimer aussi les playlists '
            "créées dans Polyfin</label></p>")
    blocs.append("<section><h2>Arrêter</h2><p>Efface votre liaison et vos données. Les sauvegardes les gardent "
                 "environ 5 semaines.</p>%s</section>" % formulaire(s, "/effacer", "Tout arrêter et effacer", case))
    blocs.append("<details><summary>Ce que vous avez accepté</summary>%s</details>" % CONSENTEMENT + pied(s))
    blocs.append('<script src="/app.js"></script>')
    return page("Mes recommandations", "".join(blocs))


class Gestionnaire(BaseHTTPRequestHandler):
    app: App
    timeout = 60
    server_version, sys_version = "recos", ""

    def log_message(self, *_args):  # aucune adresse ni requête dans les journaux
        pass

    def repondre(self, code, corps=b"", type_="text/html; charset=utf-8", entetes=()):
        corps = corps.encode() if isinstance(corps, str) else corps
        self.send_response(code)
        fixes = (("Content-Type", type_), ("Content-Length", str(len(corps))), ("Cache-Control", "no-store"),
                 ("Content-Security-Policy", "default-src 'none'; style-src 'self'; script-src 'self'; "
                  "connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"),
                 ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "no-referrer"))
        for nom, valeur in (*fixes, *entetes):
            self.send_header(nom, valeur)
        self.end_headers()
        self.wfile.write(corps)

    def nom_cookie(self, nom):
        return ("__Host-" if self.app.securise else "") + nom

    def cookie(self, nom, valeur, duree):
        attributs = "; Path=/; HttpOnly; SameSite=Lax; Max-Age=%d" % duree
        return ("Set-Cookie", "%s=%s%s%s" % (self.nom_cookie(nom), valeur, attributs,
                                             "; Secure" if self.app.securise else ""))

    def lu(self, nom):
        try:
            morceau = SimpleCookie(self.headers.get("Cookie", "")).get(self.nom_cookie(nom))
        except CookieError:
            return ""
        return morceau.value if morceau else ""

    def session(self):
        return self.app.lire(self.app.sessions, self.lu("session"))

    def rediriger(self, ou="/", *cookies):
        self.repondre(303, entetes=(("Location", ou), *cookies))

    def do_GET(self):
        try:
            self.get()
        except Exception as erreur:
            journal.error("requete en echec : %s", type(erreur).__name__)
            self.repondre(502, page("Erreur", "<p>Service indisponible. Réessayez.</p>"))

    def do_POST(self):
        try:
            self.post()
        except Quota as quota:
            self.repondre(507, page("Plus de place", "<p>%s</p>" % html.escape(str(quota))))
        except Exception as erreur:
            journal.error("requete en echec : %s", type(erreur).__name__)
            self.repondre(502, page("Erreur", "<p>Service indisponible. Réessayez.</p>"))

    def get(self):
        app = self.app
        url = urllib.parse.urlsplit(self.path)
        if url.path == "/sante":
            return self.repondre(200, "ok", "text/plain")
        if url.path == "/style.css":
            return self.repondre(200, STYLE, "text/css")
        if url.path == "/app.js":
            return self.repondre(200, SCRIPT, "text/javascript")
        if url.path == "/connexion":
            etat, nonce, verificateur = secrets.token_urlsafe(24), secrets.token_urlsafe(24), secrets.token_urlsafe(48)
            app.garder(app.flux, etat, {"nonce": nonce, "verificateur": verificateur}, FLUX_S)
            return self.rediriger(app.oidc.adresse(etat, nonce, verificateur), self.cookie("etat", etat, FLUX_S))
        if url.path == "/oidc/retour":
            q = dict(urllib.parse.parse_qsl(url.query))
            etat = q.get("state", "")
            attendu = self.lu("etat")
            flux = app.oublier(app.flux, etat) if attendu and hmac.compare_digest(etat, attendu) else None
            if not flux or flux["fin"] < time.time() or not q.get("code"):
                return self.repondre(400, page("Connexion", '<p>Connexion refusée. <a href="/connexion">Recommencer</a></p>'))
            sub, groupes, nom, login = app.oidc.identite(q["code"], flux["nonce"], flux["verificateur"])
            jeton = secrets.token_urlsafe(32)
            app.garder(app.sessions, jeton, {"sub": sub, "groupes": groupes, "nom": nom, "login": login,
                                             "csrf": secrets.token_urlsafe(32)}, SESSION_S)
            app.store.connexion(sub, groupes)
            return self.rediriger("/", self.cookie("session", jeton, SESSION_S), self.cookie("etat", "", 0))
        if url.path != "/":
            return self.repondre(404, page("Introuvable", ""))
        s = self.session()
        if not s:
            return self.repondre(200, page("Mes recommandations", '<p><a href="/connexion">Se connecter</a></p>'))
        if not app.travail.groupes_admis & set(s["groupes"]):
            return self.repondre(403, page("Mes recommandations",
                                           "<p>Ce service n'est pas encore ouvert à votre compte.</p>" + pied(s)))
        message = app.terminer_liaison(s) or s.pop("message", None)
        return self.repondre(200, vue(app, s, message))

    def post(self):
        app = self.app
        s = self.session()
        chemin = urllib.parse.urlsplit(self.path).path
        admis = bool(s and app.travail.groupes_admis & set(s["groupes"]))
        if not s or not (admis or chemin == "/deconnexion"):
            return self.repondre(403, "Session expirée : rechargez la page.", "text/plain; charset=utf-8")
        try:
            taille = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.repondre(411)
        depot = chemin == "/export"
        if not 0 <= taille <= (spotify.MAX_ZIP if depot else MAX_FORMULAIRE):
            self.close_connection = True
            return self.repondre(413, "Fichier trop gros (60 Mo au plus).", "text/plain; charset=utf-8")
        if self.headers.get("Origin") != app.origine:
            return self.repondre(403, "Origine refusée.", "text/plain; charset=utf-8")
        if depot:
            return self.export(s, taille)
        champs = urllib.parse.parse_qs(self.rfile.read(taille).decode("utf-8", "replace"), max_num_fields=500)
        if not hmac.compare_digest(champs.get("csrf", [""])[0].encode(), s["csrf"].encode()):
            return self.repondre(403, "Jeton de formulaire refusé.", "text/plain; charset=utf-8")
        c = app.store.compte(s["sub"])
        if chemin == "/deconnexion":
            app.abandonner(s["sub"])
            app.oublier(app.sessions, self.lu("session"))
            return self.rediriger("/", self.cookie("session", "", 0))
        if chemin == "/activer":
            if not app.lire(app.liaisons, s["sub"]):  # une seule demande en cours par personne
                app.garder(app.liaisons, s["sub"], app.polyfin.initier(s["login"]), LIAISON_S)
        elif chemin in ("/annuler", "/refuser"):
            app.abandonner(s["sub"])
        elif chemin == "/confirmer":
            app.confirmer(s)
        elif chemin == "/effacer":
            app.effacer(s, champs.get("playlists") == ["oui"])
        elif chemin == "/actualiser" and c:
            if time.time() - c["dernier_passage"] >= DELAI_ACTUALISER:
                app.store.demander(s["sub"])
                app.reveil.set()
        elif chemin == "/importer" and c:
            app.store.choisir(s["sub"], champs.get("liste", [])[:MAX_IMPORT])
            app.store.demander(s["sub"])
            app.reveil.set()
        else:
            return self.repondre(404)
        return self.rediriger()

    def corps(self, taille):
        """Lit l'envoi avec une échéance : un envoi au compte-gouttes ne bloque pas les autres."""
        fin, blocs = time.monotonic() + DUREE_ENVOI_S, []
        while taille > 0:
            bloc = self.rfile.read1(min(taille, 65536))
            if not bloc or time.monotonic() > fin:
                raise spotify.Refus("Envoi interrompu ou trop long.")
            blocs.append(bloc)
            taille -= len(bloc)
        return b"".join(blocs)

    def export(self, s, taille):
        app, texte = self.app, "text/plain; charset=utf-8"
        if not hmac.compare_digest(self.headers.get("X-CSRF", "").encode(), s["csrf"].encode()):
            return self.repondre(403, "Jeton de formulaire refusé.", texte)
        if not app.store.compte(s["sub"]):
            return self.repondre(409, "Activez d'abord vos recommandations.", texte)
        if not app.depot_permis(s["sub"]):
            self.close_connection = True
            return self.repondre(429, "Trop d'envois aujourd'hui. Réessayez demain.", texte)
        if not app.un_depot.acquire(blocking=False):
            self.close_connection = True
            return self.repondre(429, "Un autre envoi est en cours. Réessayez dans une minute.", texte)
        # La réponse part après le verrou : sinon l'envoi suivant peut le trouver encore pris (429).
        try:
            code, message = self.deposer(s, taille)
        finally:
            app.un_depot.release()
        return self.repondre(code, message, texte)

    def deposer(self, s, taille):
        app = self.app
        try:
            ecoutes, listes = spotify.lire(self.corps(taille))
            with app.store.verrou:
                if not app.store.compte(s["sub"]):
                    return 409, "Activation annulée."
                bilan = app.store.deposer(s["sub"], ecoutes, listes)
                app.store.demander(s["sub"])
            message = "Envoi reçu : %d écoutes ajoutées." % bilan["ecoutes"]
            if bilan["listes_ignorees"]:
                message += " %d playlist(s) non gardée(s), quota atteint." % bilan["listes_ignorees"]
            if bilan["ecoutes_ignorees"]:
                message += " %d écoutes les plus anciennes non gardées, quota atteint." % bilan["ecoutes_ignorees"]
            s["message"] = (s.get("message", "") + " " + message).strip()
            app.reveil.set()
            return 200, "ok"
        except (spotify.Refus, Quota) as refus:
            return 400, str(refus)


def mesures(travail):
    class Mesures(BaseHTTPRequestHandler):
        timeout = 10

        def log_message(self, *_args):
            pass

        def do_GET(self):
            corps = travail.mesures().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(corps)))
            self.end_headers()
            self.wfile.write(corps)

    return Mesures


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    env = os.environ
    origine = env["ORIGINE"].rstrip("/")
    store = Store(env["SQLITE_BASE"])
    polyfin = Polyfin(env["POLYFIN_URL"])
    listenbrainz = ListenBrainz()
    travail = Travail(store, polyfin, listenbrainz, env["GROUPES_ADMIS"].split(","))
    oidc = OIDC(env["OIDC_ISSUER"], env["OIDC_CLIENT_ID"], env["OIDC_CLIENT_SECRET"], origine + "/oidc/retour")
    Gestionnaire.app = App(origine, oidc, store, polyfin, travail, env["POLYFIN_PUBLIC"].rstrip("/"))
    threading.Thread(target=travail.boucle, args=(Gestionnaire.app.reveil,), daemon=True).start()
    metriques = ThreadingHTTPServer(("0.0.0.0", 9464), mesures(travail))
    threading.Thread(target=metriques.serve_forever, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8080), Gestionnaire).serve_forever()


if __name__ == "__main__":
    main()
