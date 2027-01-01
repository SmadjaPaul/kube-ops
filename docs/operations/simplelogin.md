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
