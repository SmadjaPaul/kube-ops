# La Suite : cartographie des secrets (PRD-146, PRD-154, PRD-155)

La Suite (`k8s/optional/lasuite`, namespace `lasuite`) est un candidat dormant : aucun
ApplicationSet ne l'importe, donc aucun changement runtime. Ce document cartographie ses
secrets (noms seulement) et nomme le contrôle de présence.

Depuis PRD-154 (D-2026-11-20-04), un secret produit et consommé dans le même cluster n'est
plus dans Doppler : il est généré dans le cluster (External Secrets Operator). Depuis
PRD-155, les manifests de `k8s/optional/lasuite` ne lisent plus dans Doppler que les clés S3
et l'endpoint R2 (stockage média).

## Cartographie des 5 clés Doppler

Seules clés que les ExternalSecrets lisent dans le ClusterSecretStore `doppler-cluster`
(`secrets.yaml`, `office-secret.yaml`) ; les identifiants de la chaîne de sauvegarde sont
des clés de plateforme, hors de cette liste.

| Clé | Consommateur | Rôle |
|---|---|---|
| `R2_LASUITE_DOCS_ACCESS_KEY_ID` | `lasuite-docs-runtime` | Identifiant S3 du stockage média |
| `R2_LASUITE_DOCS_SECRET_ACCESS_KEY` | `lasuite-docs-runtime` | Secret S3 du stockage média |
| `R2_LASUITE_DRIVE_ACCESS_KEY_ID` | `lasuite-drive-runtime` | Identifiant S3 du stockage média |
| `R2_LASUITE_DRIVE_SECRET_ACCESS_KEY` | `lasuite-drive-runtime` | Secret S3 du stockage média |
| `R2_S3_ENDPOINT` | `lasuite-docs-runtime`, `lasuite-drive-runtime` | Endpoint S3 R2 (pas un credential) |

Les clients OIDC (identifiants) sont des littéraux Git ; leurs secrets naissent dans le cluster (`oidc-lasuite--docs`, `oidc-lasuite--drive`).

Hors de `k8s/optional/lasuite`, Authentik (namespace `auth`) lit encore dans Doppler :

- `APP_E2E_USER_PASSWORD` et `APP_E2E_SECOND_USER_PASSWORD` (comptes `e2e-user` et
  `e2e-user-secondary`), inchangées : hors du périmètre de PRD-155.

## Secrets internes (générés dans le cluster)

| Cible | Clé | Source |
|---|---|---|
| `lasuite-docs-runtime` | `DJANGO_SECRET_KEY` | générateur ESO `lasuite-docs-django-secret-key` (T4) |
| `lasuite-drive-runtime` | `DJANGO_SECRET_KEY` | générateur ESO `lasuite-drive-django-secret-key` (T4) |
| `lasuite-office-admin` | `username`, `password` | générateur ESO `lasuite-office-admin` (T5) |
| `lasuite-docs-oidc`, `lasuite-drive-oidc` | `OIDC_RP_CLIENT_ID`, `OIDC_RP_CLIENT_SECRET` | copie `k8s-auth` des sources T3 `oidc-lasuite--*` |
| `lasuite-office-proof` | `proof_key`, `proof_key.pub` | Job `lasuite-office-proof-key` (openssl, idempotent) |
| `lasuite-docs-runtime` | `REDIS_URL`, `DJANGO_CELERY_BROKER_URL` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `lasuite-drive-runtime` | `REDIS_URL`, `DJANGO_CELERY_BROKER_URL` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `apps.yaml` (Yhub) | `REDIS` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `apps.yaml` (Yhub) | `POSTGRES` | Secret CNPG `lasuite-yhub-db-app`, clé `uri` (généré par CNPG) |

Les noms des Secrets cibles et les clés lues par les charts ne changent pas : `apps.yaml`
lit toujours `lasuite-docs-runtime`, `lasuite-drive-runtime` et `lasuite-office-admin` ; seul le client
OIDC vient désormais de `lasuite-docs-oidc` et `lasuite-drive-oidc`.
Seule l'URI PostgreSQL de Yhub change de source (Secret CNPG `<cluster>-app` au lieu de
Doppler), conformément à `k8s/CLAUDE.md`.

## Secrets générés dans le cluster (PRD-155)

Les sources `oidc-lasuite--docs` et `oidc-lasuite--drive` vivent dans le namespace `auth`
(`k8s/infrastructure/auth/authentik/extra/`) : générateurs ESO `Password` en `CreatedOnce` +
`Orphan`, lus en `get` par le seul Role `eso-k8s-auth-reader` (`resourceNames`). Les copies lisent
le store `k8s-auth`.

La preuve WOPI naît du Job `lasuite-office-proof-key` (hook Argo `Sync`, vague -1, idempotent) : ni
ESO ni le chart ne produisent de clé PEM RSA. Son identité et sa politique réseau sont en vague -2,
le Namespace en vague -3, `personal-office` en vague 0. Un hook `PostSync` attendrait la santé de
`personal-office`, qui attend ce Secret.

### Bascule d'Authentik en deux temps

Authentik 2026.8.6 n'applique un blueprint à la découverte que si le sha512 du fichier change
(`authentik/blueprints/v1/tasks.py`, `check_blueprint_v1_file`) ; `!Env` est résolu à l'application
(`common.py`, `Env.resolve`) et n'entre pas dans ce hash. Changer la source du Secret et redémarrer
le worker ne suffit donc pas.

1. Temps 1 : les sources et les copies existent, Authentik lit encore Doppler.
   Preuve : `oidc-lasuite--docs` et `oidc-lasuite--drive` `SecretSynced` dans `auth`.
2. Temps 2 (PR séparée, après cette preuve) : `envFrom` passe aux Secrets `oidc-lasuite--*` et le
   label `smad.dev/reconcile` des deux blueprints change, donc leur hash aussi. L'ordre compte :
   Reloader ignore la création d'un Secret (`reloadOnCreate: false`), un worker démarré sans le
   Secret garde une variable vide.
3. Preuve : date de dernière application des deux blueprints dans l'UI Authentik (Personnalisation >
   Plans), puis connexion OIDC. La relecture sans geste n'est pas prouvée au runtime : si la date ne
   bouge pas après une heure (découverte horaire), appliquer le blueprint à la main (▶).

La Suite ne doit pas être activée entre les deux temps : Authentik et l'application n'auraient pas
la même valeur.

### Mots de passe e2e

Le dépôt est public et un job de PR lit tout ce que son runner monte : aucun mot de passe e2e n'est
donné à un scale set de PR ni au workflow `lasuite-wopi.yaml`. Ce workflow échoue donc à son contrôle
des variables tant qu'aucune source sûre n'existe ; les scénarios (`tests/e2e`) se lancent depuis un
poste de confiance avec `scripts/lasuite-wopi-e2e.sh` (usage en tête du script). Les secrets restent en
mémoire, le processus de test ne reçoit ni `KUBECONFIG` ni jeton Doppler, la recette est démarrée puis
remise à zéro. Dernière ligne : `LASUITE_WOPI_E2E=PASS`, `PARTIAL` ou `FAIL`. Exécution réelle :
NOT_TESTED (le propriétaire lance la commande : elle saisit des mots de passe dans Authentik).

## Contrôle de présence

`scripts/doppler-presence-check.sh` répond `PRESENT` ou `ABSENT` par nom, sans lire de
valeur : il passe par `scripts/doppler-safe.sh names`, qui ne demande à Doppler que la
liste des noms.

```bash
bash scripts/doppler-presence-check.sh          # infrastructure/prd
```

Codes de retour : 0 toutes les clés présentes, 1 au moins une absente, 2 cartographie
illisible ou Doppler injoignable. Aucun relevé n'est versionné : le pod d'agent n'a pas
d'accès Doppler à ce jour.

## Rotation

Les valeurs générées ne tournent pas (`refreshPolicy: CreatedOnce`) : ajouter une clé à
un ExternalSecret existant n'a aucun effet. La rotation se fait en renommant
l'ExternalSecret et le générateur `Password`, en gardant `target.name` : ESO le traite
comme nouveau, génère une valeur et met à jour le Secret existant sur place
(`docs/operations/secrets-generated-runbook.md`).

Conséquence : les ExternalSecrets mixtes (`doppler-cluster` + générateur) lisent leurs
clés Doppler une seule fois, à la création du Secret. Une rotation d'une clé OIDC ou S3
demande donc la même gesture (renommer l'ExternalSecret, garder `target.name`), pas un
simple changement dans Doppler.

## Qualification CNPG et Valkey

Trois clusters CNPG (`databases.yaml`) archivent leurs WAL vers l'ObjectStore
`lasuite-cnpg-r2` (bucket R2 propre `homelab-backup-lasuite`, préfixe `cnpg`, rétention
14 j, identité `R2_LASUITE_BACKUP_WRITER_*`) et sont sauvegardés chaque jour (`backup.yaml`) ;
la restauration se fait depuis l'archive barman, avec les identifiants en lecture seule
(`R2_LASUITE_BACKUP_READER_ACCESS_KEY_ID`, `R2_LASUITE_BACKUP_READER_SECRET_ACCESS_KEY`,
Doppler `infrastructure/prd`), dans un cluster jetable, comme
`docs/operations/pg-shared-app-restore-drill.md`. Le cache Valkey (`valkey.yaml`) est sans
persistance : `requests` 50m/128Mi, `limits` 1 CPU/512Mi, `emptyDir` borné à 256 Mio
(limites CPU en cœur entier : semgrep refuse en CI une limite fractionnaire). Chaque
cluster CNPG déclare son rôle propriétaire (`bootstrap.initdb.owner`), condition pour que
CNPG génère le Secret `<cluster>-app` (clé `uri`) utilisé par les applications.

## Preuves du 08/12/2026 (RUNTIME)

- ExternalSecrets `oidc-lasuite--docs`, `oidc-lasuite--drive` et leurs deux équivalents E2E : `SecretSynced`.
- Authentik : plans « Apps - La Suite Docs » et « Drive » `successful`, appliqués le 03/12 à 01:04 UTC (44 min après le temps 2) ; « Apps - La Suite E2E » `successful` le 07/12.
- Les fournisseurs `lasuite-docs` et `lasuite-drive` portent la valeur du Secret du cluster (comparaison sans affichage).
- Mots de passe e2e : générés par OpenTofu (homelab-infra, `terraform/doppler/generated-app-secrets.tf`), aucune saisie.
- Preuve WOPI : Secret `e2e-lasuite-office-proof` présent, clé publiée par la discovery.
- Connexion OIDC Docs et Drive : PRD-52, 07/12 (E2E).
- Clés Doppler S3 de production : 5 sur 5 présentes (`doppler-presence-check.sh --project cluster --config prd`).
- Restauration CNPG et médias : `k8s/optional/lasuite-e2e/README.md`.

## Reste

- Retrait des clés Doppler sans lecteur (OIDC x4, preuve WOPI x2) :
  `terraform/doppler/generated-app-secrets.tf` de homelab-infra génère encore les secrets clients
  OIDC (et des clés internes de PRD-154), une PR y est nécessaire. `APP_E2E_*` y reste.
- Source sûre des mots de passe e2e pour une exécution automatique des scénarios WOPI.
- Broker Celery persistant : hors PRD-146.
- Activation de la base de production : `k8s/optional/lasuite-e2e/README.md`, « Passage en production ».
