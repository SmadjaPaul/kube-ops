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
const depot = document.getElementById('depot');
if (depot) depot.addEventListener('submit', async function (e) {
  e.preventDefault();
  const etat = document.getElementById('etat');
  const bouton = depot.querySelector('button');
  const dire = function (ton, texte) { etat.className = 'avis ' + ton; etat.textContent = texte; };
  bouton.disabled = true;
  try {
    for (const f of document.getElementById('zip').files) {
      dire('info', 'Envoi de ' + f.name + '…');
      const r = await fetch('/export', {method: 'POST', body: f,
        headers: {'Content-Type': 'application/zip', 'X-CSRF': depot.dataset.csrf}});
      const texte = await r.text();
      if (!r.ok) { dire('erreur', texte); bouton.disabled = false; return; }
    }
  } catch (erreur) {
    dire('erreur', "L'envoi a échoué. Vérifie ta connexion et réessaie.");
    bouton.disabled = false;
    return;
  }
  location.reload();
});
"""
STYLE = """
:root{color-scheme:light dark;--fond:#f4f3fa;--carte:#fff;--texte:#191726;--doux:#5d5a70;--bord:#dedbea;
--accent:#5b3fd6;--sur:#fff;--teinte:#eeeafd;--ok:#146c43;--okf:#e3f5ea;--al:#8a5300;--alf:#fff1d6;
--err:#a8201a;--errf:#fde7e5}
@media(prefers-color-scheme:dark){:root{--fond:#0f0e15;--carte:#1a1824;--texte:#eeecf6;--doux:#a9a6bd;
--bord:#302d40;--accent:#a995ff;--sur:#151222;--teinte:#27213f;--ok:#7ddba8;--okf:#12301f;--al:#ffce73;
--alf:#33260c;--err:#ff9d97;--errf:#3a1715}}
*{box-sizing:border-box}
body{font:16px/1.5 system-ui,sans-serif;margin:0 auto;max-width:34rem;padding:1.25rem 1rem 3rem;
background:var(--fond);color:var(--texte);overflow-wrap:anywhere}
h1{font-size:1.75rem;line-height:1.2;margin:.5rem 0 .75rem;letter-spacing:-.02em}
h2{font-size:1.15rem;line-height:1.3;margin:0 0 .5rem}h2 small{display:inline;font-weight:400}
p{margin:.5rem 0}a{color:var(--accent)}
.bonjour,.doux,small{color:var(--doux)}small{display:block;font-size:.85rem;text-align:center}
.hote{background:var(--teinte);border-radius:.9rem;padding:.8rem 1rem;margin:0 0 1rem}
.carte{background:var(--carte);border:1px solid var(--bord);border-radius:1.1rem;padding:1.15rem;margin:1rem 0}
.etapes{display:flex;list-style:none;margin:1.25rem 0;padding:0;counter-reset:e}
.etapes li{flex:1;position:relative;text-align:center;font-size:.82rem;color:var(--doux);counter-increment:e}
.etapes li::before{content:counter(e);display:grid;place-items:center;width:2.1rem;height:2.1rem;
margin:0 auto .35rem;border-radius:50%;border:2px solid var(--bord);background:var(--carte);font-weight:700;
position:relative;z-index:1}
.etapes li+li::after{content:"";position:absolute;top:1rem;right:50%;width:100%;height:2px;background:var(--bord)}
.etapes .fait::before{content:"✓";background:var(--accent);border-color:var(--accent);color:var(--sur)}
.etapes .ici{color:var(--texte);font-weight:700}
.etapes .ici::before{border-color:var(--accent);color:var(--accent);box-shadow:0 0 0 4px var(--teinte)}
.etapes .fait+li::after{background:var(--accent)}
.points{list-style:none;margin:.75rem 0;padding:0}
.points li{border-top:1px solid var(--bord);padding:.6rem 0}
details{margin:.75rem 0}.carte>details:last-child{margin-bottom:-.5rem}.carte>details:first-child{margin-top:-.5rem}
summary{cursor:pointer;color:var(--accent);font-weight:600;padding:.6rem 0}
details ul{padding-left:1.2rem}details li{margin:.45rem 0;font-size:.93rem}
button,.bouton{display:block;width:100%;min-height:3.25rem;font:inherit;font-weight:700;padding:.75rem 1rem;
margin:.75rem 0 0;border-radius:.9rem;border:2px solid var(--accent);background:var(--accent);color:var(--sur);
text-align:center;text-decoration:none;cursor:pointer}
a.bouton{display:grid;place-items:center}
.second button{background:transparent;color:var(--accent)}
.danger button{background:transparent;border-color:var(--err);color:var(--err)}
.discret button{background:transparent;border:0;color:var(--doux);font-weight:500;text-decoration:underline;
min-height:2.75rem}
button:disabled{opacity:.55;cursor:wait}
:focus-visible{outline:3px solid var(--accent);outline-offset:2px}
.avis{border-radius:.9rem;padding:.8rem 1rem;margin:.75rem 0;font-weight:600}
.avis:empty{display:none}
.info{background:var(--teinte)}.ok{background:var(--okf);color:var(--ok)}
.attention{background:var(--alf);color:var(--al)}.erreur{background:var(--errf);color:var(--err)}
.marche{padding-left:1.2rem}.marche li{margin:1rem 0}
.code{font:700 2.75rem/1.2 ui-monospace,monospace;letter-spacing:.35rem;text-align:center;margin:.5rem 0;
padding:.6rem 0 .6rem .35rem;border:2px dashed var(--accent);border-radius:.9rem;background:var(--teinte)}
label{display:flex;gap:.7rem;align-items:center;padding:.5rem 0}
input[type=checkbox]{width:1.35rem;height:1.35rem;flex:none;accent-color:var(--accent)}
input[type=file]{display:block;width:100%;font:inherit;margin:.75rem 0 0;padding:.9rem;
border:2px dashed var(--bord);border-radius:.9rem}
"""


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
            return "La liaison a échoué. Recommence."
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
            s["ton"] = "erreur"
            s["message"] = ("Ce n'est pas le compte Polyfin déjà lié. Utilise « Tout arrêter et effacer » "
                            "avant d'en lier un autre.")
        elif self.store.lier(s["sub"], s["groupes"], attente["polyfin_id"], attente["nom"], attente["jeton"],
                             attente["appareil"]):
            self.oublier(self.liaisons, s["sub"])
            self.travail.revoquer()
            self.reveil.set()
            return
        else:
            s["ton"], s["message"] = "erreur", "Ce compte Polyfin est déjà lié à une autre personne."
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
        message, ton = "Tes données sont effacées du service.", "ok"
        if restantes:
            message += (" %d playlist(s) n'ont pas pu être supprimées : supprime-les dans Polyfin." % restantes)
            ton = "attention"
        if self.store.revocation_en_attente(sub):
            message += (" L'accès à ton compte n'est pas encore retiré : nouvel essai chaque minute. Tu "
                        "peux aussi déconnecter l'appareil « Recommandations musicales » ou « Demande de … » "
                        "dans Polyfin.")
            ton = "attention"
        s["message"], s["ton"] = message, ton

    def depot_permis(self, sub):
        with self.verrou:
            recents = [t for t in self.depots.get(sub, []) if t > time.time() - 86400]
            self.depots[sub] = recents + [time.time()] if len(recents) < MAX_DEPOTS_JOUR else recents
            return len(recents) < MAX_DEPOTS_JOUR


HOTE = ('<p class="hote">Tes données sont sur le <strong>serveur de la maison</strong>, géré par Paul, qui héberge '
        "ce service pour le foyer. Il peut techniquement y accéder.</p>")
ESSENTIEL = (
    '<ul class="points">'
    "<li><strong>Il lit tes écoutes</strong> et crée ses playlists. Pour ça, Polyfin lui donne un accès complet "
    "à ton compte : relie un compte d'écoute ordinaire, <strong>jamais un compte administrateur</strong>.</li>"
    "<li><strong>Des noms d'artistes et de titres sortent</strong>, sans ton nom : vers ListenBrainz et les "
    "sources de musique.</li>"
    "<li><strong>Hors de la maison</strong>, ton fichier Spotify passe par Cloudflare, une société extérieure "
    "qui le voit en clair.</li>"
    "<li><strong>Tu peux tout effacer.</strong> Les copies de sauvegarde, gardées hors de la maison, "
    "disparaissent environ 5 semaines après.</li></ul>")
CONSENTEMENT = (
    "<ul>"
    "<li>Polyfin donne au service un <strong>accès complet à ton compte</strong>. Si tu es administrateur de "
    "Polyfin, il a aussi tous les droits d'administration : <strong>ne relie pas un compte "
    "administrateur</strong>. Il ne s'en sert que pour lire tes écoutes et écrire ses playlists.</li>"
    "<li><strong>Ne saisis jamais un code Quick Connect reçu de quelqu'un d'autre</strong> : seulement celui "
    "que cette page t'affiche.</li>"
    "<li>Hors de la maison, tout passe par Cloudflare (service extérieur), <strong>qui voit en clair</strong> "
    "ce que tu envoies, dont le ZIP Spotify.</li>"
    "<li>« Se déconnecter » ferme seulement la session de cette page. Les sessions Authentik et Cloudflare "
    "restent ouvertes : sur un appareil partagé, ferme-les aussi.</li>"
    "<li>Des noms d'artistes et de titres sont envoyés à ListenBrainz (service public), sans ton nom. Ils "
    "sont aussi recherchés dans Polyfin, dont les <strong>extensions</strong> musicales interrogent des "
    "services extérieurs avec ces mots.</li>"
    "<li>Sont gardés : la liaison, les écoutes de ton export (date, durée, artiste, titre), les titres et "
    "<strong>noms de playlists</strong>. Paul, l'<strong>administrateur</strong> de la maison, peut "
    "techniquement lire cette base et ses <strong>sauvegardes</strong>.</li>"
    "<li>Des copies des sauvegardes sont gardées hors de la maison, chez Cloudflare. Après un effacement, "
    "elles gardent tes données environ <strong>5 semaines</strong> (plus si la sauvegarde hebdomadaire ne "
    "tourne pas), et une <strong>restauration</strong> peut ramener des données effacées.</li>"
    "<li>Sans visite de cette page pendant <strong>30 jours</strong>, le calcul s'arrête jusqu'à ta prochaine "
    "connexion. Tu peux tout arrêter et effacer à tout moment.</li></ul>")


def page(titre, corps, rafraichir=False):
    meta = '<meta http-equiv="refresh" content="4">' if rafraichir else ""
    return ('<!doctype html><html lang="fr"><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<meta name="color-scheme" content="light dark">%s<title>%s</title>'
            '<link rel="stylesheet" href="/style.css"><h1>%s</h1>%s</html>') % (meta, titre, titre, corps)


def avis(ton, texte):
    """`texte` est du HTML : échapper avant d'appeler."""
    return '<p class="avis %s" role="%s">%s</p>' % (ton, "alert" if ton == "erreur" else "status", texte)


def carte(contenu):
    return '<section class="carte">%s</section>' % contenu


def etapes(courante):
    """`courante` de 1 à 3 ; 4 quand tout est fait."""
    lignes = []
    for i, nom in enumerate(("Accepter", "Relier Polyfin", "Tes playlists"), 1):
        classe, etat = (("fait", ", faite") if i < courante else
                        ("ici", ", en cours") if i == courante else ("apres", ", à venir"))
        lignes.append('<li class="%s" aria-label="Étape %d : %s%s"%s>%s</li>'
                      % (classe, i, nom, etat, ' aria-current="step"' if i == courante else "", nom))
    return '<ol class="etapes">%s</ol>' % "".join(lignes)


def formulaire(s, action, bouton, champs="", classe="premier"):
    return ('<form class="%s" method="post" action="%s"><input type="hidden" name="csrf" value="%s">%s'
            '<button>%s</button></form>') % (classe, action, s["csrf"], champs, bouton)


def pied(s):
    return (formulaire(s, "/deconnexion", "Se déconnecter", classe="discret")
            + "<small>Ferme cette page seulement : ta session Authentik reste ouverte.</small>")


def vue(app, s, message, ton="ok"):
    c = app.store.compte(s["sub"])
    attente = app.lire(app.liaisons, s["sub"])
    blocs = ['<p class="bonjour">Bonjour %s.</p>' % html.escape(s["nom"]), HOTE]
    if message:
        blocs.append(avis(ton, html.escape(message)))
    if attente and "jeton" in attente:
        contenu = ("<h2>Est-ce bien ton compte ?</h2><p>Code approuvé par le compte Polyfin "
                   "<strong>%s</strong>.</p>" % html.escape(attente["nom"]))
        if attente["admin"]:
            contenu += avis("attention", "Ce compte est administrateur de Polyfin : le service aurait tous ses "
                                         "droits. Mieux vaut refuser et relier un compte ordinaire.")
        contenu += ("<p>Confirme seulement si c'est <em>ton</em> compte.</p>"
                    + formulaire(s, "/confirmer", "Oui, c'est mon compte")
                    + formulaire(s, "/refuser", "Non, refuser", classe="second"))
        blocs += [etapes(2), carte(contenu)]
        return page("Mes recommandations", "".join(blocs) + pied(s))
    if attente:
        contenu = (
            '<h2>Relie ton compte Polyfin</h2><ol class="marche">'
            '<li>Ouvre Polyfin avec <em>ton</em> compte.<a class="bouton" href="%s/admin/me/quick-connect" '
            'target="_blank" rel="noopener">Ouvrir Connexion rapide</a></li>'
            '<li>Saisis ce code :<p class="code">%s</p></li>'
            "<li>Polyfin doit afficher « <strong>%s</strong> ». Alors seulement, approuve.</li></ol>"
            % (html.escape(app.polyfin_public), html.escape(attente["code"]),
               html.escape(attente.get("nom_appareil", ""))))
        contenu += avis("attention", "Ne saisis que le code affiché ici, jamais un code envoyé par quelqu'un "
                                     "d'autre. Pas d'autre écran de saisie : il ne montre pas qui demande.")
        contenu += ('<p class="doux">Cette page se met à jour seule.</p>'
                    + formulaire(s, "/annuler", "Annuler", classe="second"))
        blocs += [etapes(2), carte(contenu)]
        return page("Mes recommandations", "".join(blocs) + pied(s), rafraichir=True)
    if not c:
        contenu = ("<h2>Deux playlists chaque semaine</h2><p><em>Recommandations</em> et <em>Nouveautés</em>, "
                   "privées, directement dans Polyfin.</p>" + ESSENTIEL
                   + "<details><summary>En savoir plus</summary>%s</details>" % CONSENTEMENT
                   + formulaire(s, "/activer", "J'accepte : activer mes recommandations"))
        blocs += [etapes(1), carte(contenu)]
        return page("Mes recommandations", "".join(blocs) + pied(s))
    resume = json.loads(c["resume"])
    etats = {"en_attente": ("info", "Premier calcul prévu dans la minute."),
             "en_cours": ("info", "Calcul en cours (quelques minutes)."),
             "ok": ("ok", "Dernier calcul réussi."),
             "echec": ("erreur", "Le dernier calcul a échoué ; nouvel essai automatique."),
             "reconnecter": ("erreur", "Polyfin a révoqué l'accès. Reconnecte ton compte.")}
    contenu = "<h2>Tes playlists</h2>" + avis(*etats[c["etat"]])
    if "message" in resume:
        contenu += "<p>%s</p>" % html.escape(resume["message"])
    elif resume:
        contenu += ("<p>Recommandations : %d titres. Nouveautés trouvées : %d.</p>"
                    % (resume.get("recommandations", 0), resume.get("nouveautes", 0)))
    contenu += ('<p class="doux">Compte Polyfin lié : <strong>%s</strong>. Actif jusqu\'au %s ; chaque visite '
                "prolonge de 30 jours.</p>"
                % (html.escape(c["polyfin_nom"]),
                   time.strftime("%d/%m/%Y", time.gmtime(c["confirme"] + VALIDITE))))
    if c["etat"] == "reconnecter":
        contenu += formulaire(s, "/activer", "Reconnecter Polyfin")
    else:
        contenu += formulaire(s, "/actualiser", "Actualiser maintenant")
    blocs += [etapes({"ok": 4, "reconnecter": 2}.get(c["etat"], 3)), carte(contenu)]
    blocs.append(carte(
        "<h2>Ajouter ton Spotify <small>(facultatif)</small></h2>"
        "<p>Sur Spotify : Compte › Confidentialité › Télécharger vos données. Puis dépose ici le ZIP reçu, "
        "sans le décompresser.</p>"
        '<form id="depot" data-csrf="%s"><input id="zip" type="file" accept=".zip" aria-label="ZIP Spotify" '
        'multiple required><button>Envoyer</button></form><p id="etat" role="status" class="avis"></p>'
        '<p class="doux">Écoutes Spotify gardées : %d.</p>'
        "<details><summary>En savoir plus</summary><p>« Données du compte » (quelques jours) contient les "
        "playlists et l'année écoulée ; « Historique de streaming étendu » (jusqu'à 30 jours) contient tout. "
        "Seuls la date, la durée, l'artiste et le titre sont gardés. Le ZIP n'est pas conservé.</p></details>"
        % (s["csrf"], app.store.nombre_ecoutes(s["sub"]))))
    listes = app.store.listes(s["sub"])
    if listes:
        lignes = []
        for x in listes:
            suite = " (importation demandée)" if x["choisie"] else (
                " (importée : %d sur %d trouvés)" % (x["trouves"], len(x["titres"])) if x["liste"] else "")
            lignes.append('<label><input type="checkbox" name="liste" value="%s"><span>%s, %d titre%s%s</span></label>'
                          % (html.escape(x["nom"]), html.escape(x["nom"]), len(x["titres"]),
                             "s" if len(x["titres"]) > 1 else "", suite))
        blocs.append(carte("<h2>Tes anciennes playlists</h2>"
                           + formulaire(s, "/importer", "Importer la sélection", "".join(lignes), "second")))
    case = ('<label><input type="checkbox" name="playlists" value="oui"><span>Supprimer aussi les playlists '
            "créées dans Polyfin</span></label>")
    blocs.append(carte(
        "<details><summary>Arrêter et effacer</summary><p>Efface ta liaison et tes données. Les sauvegardes les "
        "gardent environ 5 semaines.</p>%s</details>"
        % formulaire(s, "/effacer", "Tout arrêter et effacer", case, "danger")))
    blocs.append("<details><summary>Ce que tu as accepté</summary>%s</details>" % CONSENTEMENT + pied(s))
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
        # `same-origin` et non `no-referrer` : sinon le navigateur envoie « Origin: null » avec les formulaires,
        # que le contrôle d'origine refuse. Rien ne part vers un autre site.
        fixes = (("Content-Type", type_), ("Content-Length", str(len(corps))), ("Cache-Control", "no-store"),
                 ("Content-Security-Policy", "default-src 'none'; style-src 'self'; script-src 'self'; "
                  "connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"),
                 ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "same-origin"))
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
            self.repondre(502, page("Erreur", avis("erreur", "Service indisponible. Réessaie.")))

    def do_POST(self):
        try:
            self.post()
        except Quota as quota:
            self.repondre(507, page("Plus de place", avis("erreur", html.escape(str(quota)))))
        except Exception as erreur:
            journal.error("requete en echec : %s", type(erreur).__name__)
            self.repondre(502, page("Erreur", avis("erreur", "Service indisponible. Réessaie.")))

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
                return self.repondre(400, page("Connexion", avis("erreur", "Connexion refusée.")
                                                  + '<a class="bouton" href="/connexion">Recommencer</a>'))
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
            return self.repondre(200, page("Mes recommandations", HOTE + carte(
                "<h2>Deux playlists chaque semaine</h2><p>Faites pour toi, dans Polyfin.</p>"
                '<a class="bouton" href="/connexion">Se connecter</a>')))
        if not app.travail.groupes_admis & set(s["groupes"]):
            return self.repondre(403, page("Mes recommandations",
                                           avis("attention", "Ce service n'est pas encore ouvert à ton compte.")
                                           + pied(s)))
        echec = app.terminer_liaison(s)
        if echec:
            return self.repondre(200, vue(app, s, echec, "erreur"))
        return self.repondre(200, vue(app, s, s.pop("message", None), s.pop("ton", "ok")))

    def post(self):
        app = self.app
        s = self.session()
        chemin = urllib.parse.urlsplit(self.path).path
        admis = bool(s and app.travail.groupes_admis & set(s["groupes"]))
        if not s or not (admis or chemin == "/deconnexion"):
            return self.repondre(403, "Session expirée : recharge la page.", "text/plain; charset=utf-8")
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
                s["message"], s["ton"] = "Actualisation demandée.", "ok"
            else:
                s["message"], s["ton"] = "Déjà actualisé il y a moins d'une heure.", "attention"
        elif chemin == "/importer" and c:
            app.store.choisir(s["sub"], champs.get("liste", [])[:MAX_IMPORT])
            app.store.demander(s["sub"])
            app.reveil.set()
            if champs.get("liste"):
                s["message"], s["ton"] = "Import demandé.", "ok"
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
            return self.repondre(409, "Active d'abord tes recommandations.", texte)
        if not app.depot_permis(s["sub"]):
            self.close_connection = True
            return self.repondre(429, "Trop d'envois aujourd'hui. Réessaie demain.", texte)
        if not app.un_depot.acquire(blocking=False):
            self.close_connection = True
            return self.repondre(429, "Un autre envoi est en cours. Réessaie dans une minute.", texte)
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
            if bilan["listes_ignorees"] or bilan["ecoutes_ignorees"]:
                s["ton"] = "attention"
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
