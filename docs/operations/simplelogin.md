# Alias e-mail (SimpleLogin)

Statut au 2027-01-01 : manifestes en brouillon, rien déployé. Décision de po : SimpleLogin auto-hébergé sur OKE, envoi par
Migadu, domaine des alias `al.smadja.dev` (31/12/2026). Suivi : PRD-236. Conception : homelab-infra,
`docs/architecture/alias-email-simplelogin.md`.

- Manifestes : `k8s/applications/tools/simplelogin`. `base` et `database` ne dépendent d'aucun cluster ; `oke` porte le
  volume, le dossier de l'archive et la source des secrets.
- Image : `images/simplelogin` (l'image officielle est `amd64` seulement, OKE est `arm64`). Le digest de l'index (`4.85.4@sha256:20b3d64e…`, version a448ffb) est posé dans
  `base/deployment.yaml` et `base/relais.yaml`.
- Réception : Migadu reçoit `al.smadja.dev` et range tout dans la boîte `relais@al.smadja.dev` (règle `*`). Le relais
  (`base/relais-scripts/relais.py`) lit cette boîte par IMAP et remet chaque message à l'`email_handler`, destinataire d'origine en
  enveloppe. Aucun port 25 ouvert. Le message traité passe dans le dossier `Traites`.
- Envoi : SimpleLogin remet au gouverneur (`base/relais-scripts/gouverneur.py`), qui garde le message dans PostgreSQL (schéma
  `gouverneur`, donc dans l'archive R2) et l'envoie par Migadu tant que le budget glissant de 24 h n'est pas atteint
  (70 % de `RELAY_DAILY_LIMIT` : Micro 20, Mini 100). Un message refusé (5xx) reste en file, état `rejete`. Le relais se
  remplace par configuration (`RELAY_HOST`, `RELAY_PORT`, `RELAY_USER`, `RELAY_PASSWORD`).
- Secrets (Doppler `cluster/prd`) : `APP_SIMPLELOGIN_FLASK_SECRET`, `APP_SIMPLELOGIN_OIDC_CLIENT_SECRET`,
  `APP_SIMPLELOGIN_RELAIS_PASSWORD`, `R2_SIMPLELOGIN_WRITER_*`. Noms seulement ici.
- Entrée : aucune route publique. Le nom `alias.smadja.dev`, son tunnel et l'exception de pays demandent l'accord nommé de po.
- Connexion : Authentik (`apps-simplelogin.yaml`), administrateurs seulement pour l'instant. L'ouverture à `family`, `friends` et `professional` va avec la fiche du guide d'accueil (`accueil.json` et sa copie) et la route publique, après accord de po. Inscription fermée.

## Règle d'usage des alias (po, 01/01/2027)

- Un alias par site, créé par la personne, Bitwarden ou un agent : nom du site et suffixe aléatoire (`fnac.k7x2@al.smadja.dev`). Le suffixe aléatoire est l'option de création par défaut de SimpleLogin (suffixe signé) ; ne pas la remplacer par un suffixe fixe.
- Aucune réception générale : `al.smadja.dev` est un domaine d'alias fourni par l'instance (`ALIAS_DOMAINS`), pas un domaine propre d'une personne, donc SimpleLogin n'offre ni « catch-all » ni création automatique par réception. Une adresse sans alias reçoit un 5xx de l'`email_handler`. Le catch-all `*` de Migadu ne sert qu'à tout livrer à `relais@`.
- Le relais déplace un refus 5xx vers le dossier IMAP `Rejetes` (vérifié par test unitaire, cas « refuse » ; NOT_TESTED sur une vraie boîte). Surveiller la taille de `Rejetes` : un envahissement par du spam n'atteint ni SimpleLogin ni le quota d'envoi.
- `al.smadja.dev` cloisonne les sites entre eux, mais ne rend pas anonyme : le domaine désigne po. Pour un service où le domaine ne doit pas se relier à po, utiliser un alias d'un domaine public partagé, sur demande expresse.
- Alias vers la boîte Migadu de po par défaut. Le compte e-mail d'un grand fournisseur n'est plus utilisé. Hors alias (boîte directe) : tout ce qui doit marcher sans le homelab (banque, impôts, comptes d'hébergeurs, récupération de l'accès au coffre).
- Création par un agent : par l'API de SimpleLogin (clé d'API par personne, créée depuis son compte). NOT_TESTED.
- Limites Migadu : le plan Micro (200 réceptions et 20 envois par jour) est trop juste pour environ 50 personnes avec une réception généralisée ; Mini (1 000 et 100) est le minimum probable. Le gouverneur plafonne l'envoi à 70 % de `RELAY_DAILY_LIMIT`.

## Non prouvé (NOT_TESTED)

- Le chemin `/code/.venv/bin/python` dans l'image, `flask db upgrade && python init_app.py` et `/health` : à lire au premier démarrage.
- Migadu : en-tête qui porte l'adresse d'origine après la règle `*` (le relais essaie `X-Original-To`, `Delivered-To`,
  `Envelope-To`, puis `To` et `Cc`) ; expéditeur d'enveloppe accepté (le gouverneur impose `relais@`, ce qui perd le routage des rebonds).
- Plan Micro : 200 réceptions et 20 envois par jour sont étroits pour 50 personnes ; Mini probable.
- Conditions Migadu : l'automatisation est interdite (risque accepté par po le 31/12).

## Avant de vraies données

- [ ] `RESTORE_PROOF=PASS` : base restaurée hors Oracle, copie relue.
- [ ] Réception réelle : un message à `x@al.smadja.dev` arrive dans la boîte de la personne.
- [ ] Envoi réel : une réponse par l'alias part avec l'alias comme expéditeur.
- [ ] Accord de po sur le quota (100 alias par personne, proposé) et sur l'entrée publique.

## Retour arrière

Revert de la PR ; la base et l'archive restent (`Prune=false`). Pour tout couper sans retirer : `replicas: 0` sur `simplelogin-relais`.
