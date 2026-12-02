# La Suite : cartographie des secrets (PRD-146, PRD-154, PRD-155)

La Suite (`k8s/optional/lasuite`, namespace `lasuite`) est un candidat dormant : aucun
ApplicationSet ne l'importe, donc aucun changement runtime. Ce document cartographie ses
secrets (noms seulement) et nomme le contrôle de présence.

Depuis PRD-154 (D-2026-11-20-04), un secret produit et consommé dans le même cluster n'est
plus dans Doppler : il est généré dans le cluster (External Secrets Operator). Depuis
PRD-155, Doppler ne garde plus que les clés S3 (stockage média).

## Cartographie des 4 clés Doppler

Seules clés que les ExternalSecrets lisent dans le ClusterSecretStore `doppler-cluster`
(`secrets.yaml`, `office-secret.yaml`) ; les identifiants de la chaîne de sauvegarde sont
des clés de plateforme, hors de cette liste.

| Clé | Consommateur | Rôle |
|---|---|---|
| `APP_LASUITE_DOCS_S3_ACCESS_KEY_ID` | `lasuite-docs-runtime` | Identifiant S3 du stockage média |
| `APP_LASUITE_DOCS_S3_SECRET_ACCESS_KEY` | `lasuite-docs-runtime` | Secret S3 du stockage média |
| `APP_LASUITE_DRIVE_S3_ACCESS_KEY_ID` | `lasuite-drive-runtime` | Identifiant S3 du stockage média |
| `APP_LASUITE_DRIVE_S3_SECRET_ACCESS_KEY` | `lasuite-drive-runtime` | Secret S3 du stockage média |

Les clients OIDC (identifiants) sont des littéraux Git ; leurs secrets naissent dans le cluster (`oidc-lasuite--docs`, `oidc-lasuite--drive`).

## Secrets internes (générés dans le cluster)

| Cible | Clé | Source |
|---|---|---|
| `lasuite-docs-runtime` | `DJANGO_SECRET_KEY` | générateur ESO `lasuite-docs-django-secret-key` (T4) |
| `lasuite-drive-runtime` | `DJANGO_SECRET_KEY` | générateur ESO `lasuite-drive-django-secret-key` (T4) |
| `lasuite-office-admin` | `username`, `password` | générateur ESO `lasuite-office-admin` (T5) |
| `lasuite-docs-oidc`, `lasuite-drive-oidc` | `OIDC_RP_CLIENT_ID`, `OIDC_RP_CLIENT_SECRET` | copie `k8s-auth` des sources T3 `oidc-lasuite--*` |
| `lasuite-arc-e2e` | `E2E_USER_PASSWORD`, `E2E_SECOND_USER_PASSWORD` | copie `k8s-auth` de `oidc-arc-runners-kube-ops-pr--e2e` (T3) |
| `lasuite-office-proof` | `proof_key`, `proof_key.pub` | Job `lasuite-office-proof-key` (openssl, idempotent) |
| `lasuite-docs-runtime` | `REDIS_URL`, `DJANGO_CELERY_BROKER_URL` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `lasuite-drive-runtime` | `REDIS_URL`, `DJANGO_CELERY_BROKER_URL` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `apps.yaml` (Yhub) | `REDIS` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `apps.yaml` (Yhub) | `POSTGRES` | Secret CNPG `lasuite-yhub-db-app`, clé `uri` (généré par CNPG) |

Les noms des Secrets cibles et les clés lues par les charts ne changent pas : `apps.yaml`
lit toujours `lasuite-docs-runtime`, `lasuite-drive-runtime` et `lasuite-office-admin`.
Seule l'URI PostgreSQL de Yhub change de source (Secret CNPG `<cluster>-app` au lieu de
Doppler), conformément à `k8s/CLAUDE.md`.

## Secrets générés dans le cluster (PRD-155)

Les sources vivent dans le namespace `auth` (`k8s/infrastructure/auth/authentik/extra/`) :
`oidc-lasuite--docs`, `oidc-lasuite--drive`, `oidc-arc-runners-kube-ops-pr--e2e` sont des
générateurs ESO `Password` en `CreatedOnce` + `Orphan`, lus en `get` par le seul Role
`eso-k8s-auth-reader` (`resourceNames`). Les copies lisent le store `k8s-auth`.
La preuve WOPI naît du Job `lasuite-office-proof-key` (PostSync, idempotent) : ni ESO ni le
chart ne produisent de clé PEM RSA. Les blueprints sont appliqués sans geste : `values.yaml`
injecte les sources en `envFrom`, Stakater Reloader relance le worker (délai = durée du
rollout) et le blueprint `!Env` est relu au démarrage.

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
`lasuite-cnpg-r2` (bucket R2 `homelab-backup-cnpg`, préfixe `homelab/lasuite`, rétention
14 j) et sont sauvegardés chaque jour (`backup.yaml`) ; la restauration se fait depuis
l'archive barman, avec les identifiants en lecture seule (`R2_CNPG_RESTORE_RO_ACCESS_KEY_ID`,
`R2_CNPG_RESTORE_RO_SECRET_ACCESS_KEY`), dans un cluster jetable, comme
`docs/operations/pg-shared-app-restore-drill.md`. Le cache Valkey (`valkey.yaml`) est sans
persistance : `requests` 50m/128Mi, `limits` 1 CPU/512Mi, `emptyDir` borné à 256 Mio
(limites CPU en cœur entier : semgrep refuse en CI une limite fractionnaire). Chaque
cluster CNPG déclare son rôle propriétaire (`bootstrap.initdb.owner`), condition pour que
CNPG génère le Secret `<cluster>-app` (clé `uri`) utilisé par les applications.

## Reste

- Relevé Doppler (présence des 4 clés S3) : preuve runtime, `bash scripts/doppler-presence-check.sh`.
- Suppression des 6 clés Doppler retirées (OIDC x4, preuve WOPI x2) et des secrets GitHub `E2E_PASSWORD` / `E2E_USER_B_PASSWORD` : geste opérateur.
- Restauration CNPG prouvée : preuve runtime, `barman-cloud` vers un cluster jetable.
- Broker Celery persistant et défaut-deny Cilium du namespace `lasuite` (aucune
  `CiliumNetworkPolicy` aujourd'hui, ni Valkey ni CNPG) : hors PRD-146.
- Activation de la base dormante : la rotation Doppler ci-dessus ( ExternalSecret mixte
  en `CreatedOnce`) reste à rejouer au moment de l'activation.
