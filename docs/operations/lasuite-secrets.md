# La Suite : cartographie des secrets (PRD-146, PRD-154)

La Suite (`k8s/optional/lasuite`, namespace `lasuite`) est un candidat dormant : aucun
ApplicationSet ne l'importe, donc aucun changement runtime. Ce document cartographie ses
secrets (noms seulement) et nomme le contrôle de présence.

Depuis PRD-154 (D-2026-11-20-04), un secret produit et consommé dans le même cluster n'est
plus dans Doppler : il est généré dans le cluster (External Secrets Operator). Doppler ne
garde que ce qui sort du cluster : OIDC (Authentik), S3 (stockage média), preuve WOPI
(clés RSA de l'éditeur).

## Cartographie des 10 clés Doppler

Seules clés que les ExternalSecrets lisent dans le ClusterSecretStore `doppler-cluster`
(`secrets.yaml`, `office-secret.yaml`) ; les identifiants de la chaîne de sauvegarde sont
des clés de plateforme, hors de cette liste.

| Clé | Consommateur | Rôle |
|---|---|---|
| `APP_LASUITE_DOCS_OIDC_CLIENT_ID` | `lasuite-docs-runtime` | Client OIDC de Docs (Authentik) |
| `APP_LASUITE_DOCS_OIDC_CLIENT_SECRET` | `lasuite-docs-runtime` | Secret OIDC de Docs (Authentik) |
| `APP_LASUITE_DOCS_S3_ACCESS_KEY_ID` | `lasuite-docs-runtime` | Identifiant S3 du stockage média |
| `APP_LASUITE_DOCS_S3_SECRET_ACCESS_KEY` | `lasuite-docs-runtime` | Secret S3 du stockage média |
| `APP_LASUITE_DRIVE_OIDC_CLIENT_ID` | `lasuite-drive-runtime` | Client OIDC de Drive (Authentik) |
| `APP_LASUITE_DRIVE_OIDC_CLIENT_SECRET` | `lasuite-drive-runtime` | Secret OIDC de Drive (Authentik) |
| `APP_LASUITE_DRIVE_S3_ACCESS_KEY_ID` | `lasuite-drive-runtime` | Identifiant S3 du stockage média |
| `APP_LASUITE_DRIVE_S3_SECRET_ACCESS_KEY` | `lasuite-drive-runtime` | Secret S3 du stockage média |
| `APP_LASUITE_OFFICE_WOPI_PROOF_PRIVATE_PEM` | `lasuite-office-proof` | Clé privée de la preuve WOPI |
| `APP_LASUITE_OFFICE_WOPI_PROOF_PUBLIC_PEM` | `lasuite-office-proof` | Clé publique de la preuve WOPI |

Les valeurs OIDC viennent aussi d'Authentik (blueprints `apps-lasuite-docs.yaml` et `apps-lasuite-drive.yaml`, importés dans le ConfigMap `authentik-blueprints`).

## Secrets internes (générés dans le cluster)

| Cible | Clé | Source |
|---|---|---|
| `lasuite-docs-runtime` | `DJANGO_SECRET_KEY` | générateur ESO `lasuite-docs-django-secret-key` (T4) |
| `lasuite-drive-runtime` | `DJANGO_SECRET_KEY` | générateur ESO `lasuite-drive-django-secret-key` (T4) |
| `lasuite-office-admin` | `username`, `password` | générateur ESO `lasuite-office-admin` (T5) |
| `lasuite-docs-runtime` | `REDIS_URL`, `DJANGO_CELERY_BROKER_URL` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `lasuite-drive-runtime` | `REDIS_URL`, `DJANGO_CELERY_BROKER_URL` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `apps.yaml` (Yhub) | `REDIS` | valeur en clair, Service `lasuite-valkey` (sans mot de passe) |
| `apps.yaml` (Yhub) | `POSTGRES` | Secret CNPG `lasuite-yhub-db-app`, clé `uri` (généré par CNPG) |

Les noms des Secrets cibles et les clés lues par les charts ne changent pas : `apps.yaml`
lit toujours `lasuite-docs-runtime`, `lasuite-drive-runtime` et `lasuite-office-admin`.
Seule l'URI PostgreSQL de Yhub change de source (Secret CNPG `<cluster>-app` au lieu de
Doppler), conformément à `k8s/CLAUDE.md`.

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

- Relevé Doppler (présence des 10 clés) : preuve runtime, `bash scripts/doppler-presence-check.sh`.
- Restauration CNPG prouvée : preuve runtime, `barman-cloud` vers un cluster jetable.
- Broker Celery persistant et défaut-deny Cilium du namespace `lasuite` (aucune
  `CiliumNetworkPolicy` aujourd'hui, ni Valkey ni CNPG) : hors PRD-146.
- Activation de la base dormante : la rotation Doppler ci-dessus ( ExternalSecret mixte
  en `CreatedOnce`) reste à rejouer au moment de l'activation.
