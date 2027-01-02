# Alias e-mail (SimpleLogin)

Statut au 2027-01-02 : déployé sur OKE ; interface web ouverte par le tunnel à 3 ou 4 personnes du groupe `alias-email` (décision de po du 02/01/2027) ; réception, rejet, restauration et réponse depuis l'alias prouvés (RUNTIME). Décision de po : SimpleLogin auto-hébergé sur OKE, envoi par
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
- Entrée : interface web seulement, par le tunnel Cloudflare d'OKE (`oke/networkpolicy.yaml`) ; nom public, refus de `/admin` à la bordure : homelab-infra, `terraform/cloudflare/oracle-a1.tf` (`enable_oracle_a1_simplelogin`). L'`email_handler` n'est jamais exposé. Le blocage par pays reste en place, sans exception.
- Connexion : Authentik (`apps-simplelogin.yaml`) : `alias-email` et `authentik-admins` (po, 02/01/2027) : le plan Micro de Migadu (20 envois par jour, budget de 14) ne sert que 3 ou 4 personnes, po a refusé le forfait Mini ; les membres s'ajoutent à la main dans Authentik, 4 au plus. La première connexion crée le compte. Tant que le CronJob `simplelogin-reconcile` reste suspendu (`RECONCILE_APPLY=0`), les réglages (suffixe aléatoire, nom du site) se posent à la main par le Mac. Inscription directe fermée. Fiche d'accueil : `accueil.json` et sa copie.

## Règle d'usage des alias (po, 01/01/2027)

- Un alias par site, créé par la personne, Bitwarden ou un agent : nom du site et suffixe aléatoire (`fnac.k7x2@al.smadja.dev`). Le suffixe aléatoire est l'option de création par défaut de SimpleLogin (suffixe signé) ; ne pas la remplacer par un suffixe fixe.
- Aucune réception générale : `al.smadja.dev` est un domaine d'alias fourni par l'instance (`ALIAS_DOMAINS`), pas un domaine propre d'une personne, donc SimpleLogin n'offre ni « catch-all » ni création automatique par réception. Une adresse sans alias reçoit un 5xx de l'`email_handler`. Le catch-all `*` de Migadu ne sert qu'à tout livrer à `relais@`.
- Le relais déplace un refus 5xx vers le dossier IMAP `Rejetes` (vérifié par test unitaire, cas « refuse », et prouvé RUNTIME le 01/01/2027 : `550 SL E515`, message rangé dans `Rejetes`). Surveiller la taille de `Rejetes` : un envahissement par du spam n'atteint ni SimpleLogin ni le quota d'envoi.
- `al.smadja.dev` cloisonne les sites entre eux, mais ne rend pas anonyme : le domaine désigne po. Pour un service où le domaine ne doit pas se relier à po, utiliser un alias d'un domaine public partagé, sur demande expresse.
- Alias vers la boîte Migadu de po par défaut. Le compte e-mail d'un grand fournisseur n'est plus utilisé. Hors alias (boîte directe) : tout ce qui doit marcher sans le homelab (banque, impôts, comptes d'hébergeurs, récupération de l'accès au coffre).
- Création par un agent : par l'API de SimpleLogin (clé d'API par personne, créée depuis son compte). Prouvé RUNTIME le 01/01/2027 (alias créé par `POST /api/alias/random/new`). Le `GET /api/v5/alias/options` renvoyait 500 (cache tldextract en lecture seule, correctif #3554).
- Limites Migadu : le plan Micro (200 réceptions et 20 envois par jour) est trop juste pour environ 50 personnes avec une réception généralisée ; Mini (1 000 et 100) est le minimum probable. Le gouverneur plafonne l'envoi à 70 % de `RELAY_DAILY_LIMIT`.

## Procédure pour toutes les personnes (validée par po le 01/01/2027, la même pour po)

1. Arrivée : le compte SimpleLogin se crée à la première connexion Authentik (OIDC, inscription fermée) avec un essai Premium de 7 jours. Le CronJob `simplelogin-reconcile` (`base/relais-scripts/reconcile.py`, actif et appliqué depuis le 02/01/2027, toutes les heures à :17) pose sur chaque compte actif le suffixe d'alias aléatoire, le générateur par mots et un essai Premium sans échéance (`trial_end` au 31/12/2099). Pas de `lifetime` : il lèverait le plafond d'alias (`MAX_NB_EMAIL_FREE_PLAN`, 100), que SimpleLogin applique aux comptes sans abonnement, essai compris (`can_create_num_aliases`, 4.85.4). Sans l'essai prolongé, le compte passerait en plan gratuit au bout de 7 jours : il garde ses alias, le plafond reste 100, mais perd les fonctions Premium. Aucune liste de personnes dans Git. Il ne crée ni ne supprime aucun compte ni alias. Boîte de destination : celle du compte (son adresse Authentik). Retour arrière : `suspend: true` (ou `RECONCILE_APPLY` à `"0"` pour un plan seul). Une fois actif, le script rétablit ces réglages chaque heure sur tous les comptes actifs, même après un choix contraire d'une personne.
2. Clé d'API : une par personne, créée par la personne dans SimpleLogin, rangée dans son coffre (collection « Agent », PRD-231), jamais lue par un administrateur. Révocation : suppression dans SimpleLogin. La clé d'amorçage de po (`APP_SIMPLELOGIN_API_KEY_PO`, Doppler cluster/prd) se remplace par une clé de son coffre.
3. Création d'un alias : par l'agent de la personne, par l'API (voie principale). Le générateur de Bitwarden (`POST {serveur}/api/alias/random/new?hostname=<site>`, en-tête `Authentication`) reste une option : son réglage (adresse, clé) est rangé par utilisateur dans l'état chiffré du client (`simpleLoginForwarder` : `token`, `baseUrl`, `domain`, clients Bitwarden `libs/tools/generator/core/src/integration/simple-login.ts`, lu le 01/01) ; aucun réglage d'organisation ni politique pour le préremplir. Le droit de création d'alias par l'agent d'un proche est un droit nouveau : accord nommé de po.
4. Départ : compte et alias désactivés 30 jours (courrier refusé en 5xx), puis suppression avec l'accord nommé de po.
5. Hors de la maison : route publique derrière Authentik, `email_handler` fermé (ouverte le 02/01/2027, accord de po).

## Réseau d'OKE pour la messagerie (homelab-infra#1393, accord de po du 01/01 à 21:53 UTC)

Le NSG des pods d'OKE admet TCP 993 (lecture IMAP) et 587 (envoi) vers Internet, car il ne sait pas nommer Migadu. Cilium borne les pods de `simplelogin` : 993 vers `imap.migadu.com` (relais) et 587 vers `smtp.migadu.com` (gouverneur). Les namespaces SANS isolation d'egress Cilium (kube-system, argocd, external-secrets, cnpg-system, cert-manager, netbird, observabilité, cloudflared, databases, arc-systems) peuvent aussi joindre ces ports : pods d'opérateurs, aucun code d'utilisateur. Isolés : simplelogin, vaultwarden, whoami, agent-token-renewer, arc-runners-oke.

## Preuves du 01/01/2027 (RUNTIME, session Mac)

- Migrations `alembic upgrade head` jusqu'à `d4f7a1b9e620`, `/health` 200, cinq pods Running.
- Réception : Migadu → `relais@` → relais → `email_handler` → boîte de po ; le gouverneur a envoyé 1 message sur un budget de 14.
- Rejet : adresse inconnue `550 SL E515 Email not exist`, message déplacé vers `Rejetes`.
- Sauvegarde : Backup `completed` ; son archive R2 a été lue par la restauration ci-dessous.
- Création d'alias par l'API : `POST /api/alias/random/new` crée un alias. `GET /api/v5/alias/options` renvoyait 500 (cache `tldextract` en lecture seule).
- Réponse depuis un alias : ÉCHEC le 01/01. Migadu n'écrit pas `Return-Path`, le relais passait `<>` et SimpleLogin jetait la réponse (`SL E206`). Correctif : repli sur `From` pour une vraie réponse seulement. À reprouver au runtime.
- Champs relevés : `User.random_alias_suffix`, `alias_generator`, `sender_format`, `default_mailbox_id`, `disabled` ; `AliasSuffixEnum` word=0 random_string=1 ; `AliasGeneratorEnum` word=1 uuid=2.
- Défauts corrigés au démarrage : `EMAIL_SERVERS_WITH_PRIORITY`, pilote `psycopg` v3, `GNUPGHOME`, `alembic`, NSG.

## Non prouvé (NOT_TESTED)

- Réponse depuis l'alias et ses en-têtes (l'adresse de po ne doit pas y paraître), passage du CronJob `simplelogin-reconcile` (champs `random_alias_suffix`, `alias_generator` et `trial_end` relevés ; le passage appliqué écrit ces trois champs).
- Migadu : en-tête qui porte l'adresse d'origine après la règle `*` (le relais essaie `X-Original-To`, `Delivered-To`,
  `Envelope-To`, puis `To` et `Cc`) ; expéditeur d'enveloppe accepté (le gouverneur impose `relais@`, ce qui perd le routage des rebonds).
- Plan Micro : 200 réceptions et 20 envois par jour sont étroits pour 50 personnes ; Mini probable.
- Conditions Migadu : l'automatisation est interdite (risque accepté par po le 31/12).

## Avant de vraies données

- [x] `RESTORE_PROOF=PASS` : base restaurée hors Oracle (voir « Restauration hors Oracle »).
- [x] Réception réelle : un message à `x@al.smadja.dev` arrive dans la boîte de la personne (01/01, RUNTIME).
- [x] Envoi réel : une réponse par l'alias part avec l'alias comme expéditeur (01/01, RUNTIME ; en-têtes lus par po dans Proton le 02/01).
- [x] Accord de po sur l'entrée publique et l'ouverture aux proches (02/01/2027).
- [ ] Accord de po sur le quota (100 alias par personne, proposé).
- [x] Plafond d'envoi : Micro gardé, 3 ou 4 personnes (po, 02/01/2027). Au-delà du budget du jour, les courriers attendent dans la file du gouverneur jusqu'au lendemain.

## Restauration hors Oracle (PRD-236)

L'espace gratuit d'Oracle est plein (200 Go sur 200) : une copie restaurée ne tient pas sur OKE à côté de la base vivante. L'essai se fait sur le homelab, avec `k8s/optional/simplelogin-restore-drill` (jeton R2 en lecture seule `R2_SIMPLELOGIN_RESTORE_RO_*`, image PostgreSQL identique à la production, sans archiveur WAL, règle réseau fermée). Rejeu : un agent mandaté applique ce dossier, attend `job/simplelogin-restore-verify` (ligne `SIMPLELOGIN_RESTORE=PASS`), compare les comptages avec la base vivante (lecture seule), puis supprime ce seul espace et ses volumes Longhorn avant la sauvegarde nocturne de Longhorn. Les PV `Retain` se relèvent par leur `claimRef` avant toute suppression.

Essai du 01/01/2027, 23:02 à 23:03 UTC (RUNTIME, session Mac) : `users=1 alias=6 mailbox=1 email_log=3 gouverneur_file=0 alembic=d4f7a1b9e620`, identique à la base vivante d'OKE. Durée : environ 1 min 30 s pour quelques Mo. Limite : comptages et schéma, pas de comparaison ligne à ligne.

RESTORE_PROOF=PASS cluster=simplelogin/simplelogin-db date=2027-01-01

## Retour arrière

Revert de la PR ; la base et l'archive restent (`Prune=false`). Pour tout couper sans retirer : `replicas: 0` sur `simplelogin-relais`.
