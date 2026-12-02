# La Suite : cartographie des secrets Doppler (PRD-146)

La Suite (`k8s/optional/lasuite`, namespace `lasuite`) est un candidat dormant : aucun
ApplicationSet ne l'importe, donc aucun changement runtime. Ce document cartographie ses
secrets (noms seulement) et nomme le contrôle de présence.

## Cartographie des 18 clés Doppler

Seules clés que les ExternalSecrets lisent dans le ClusterSecretStore `doppler-cluster`
(`secrets.yaml`, `office-secret.yaml`) ; les identifiants de la chaîne de sauvegarde sont
des clés de plateforme, hors de cette liste.

| Clé | Consommateur | Rôle |
|---|---|---|
| `APP_LASUITE_DOCS_DJANGO_SECRET_KEY` | `lasuite-docs-runtime` | Django de Docs : signature des sessions |
| `APP_LASUITE_DOCS_OIDC_CLIENT_ID` | `lasuite-docs-runtime` | Client OIDC de Docs (Authentik) |
| `APP_LASUITE_DOCS_OIDC_CLIENT_SECRET` | `lasuite-docs-runtime` | Secret OIDC de Docs (Authentik) |
| `APP_LASUITE_DOCS_REDIS_URL` | `lasuite-docs-runtime` | URL Valkey de Docs (cache et broker Celery) |
| `APP_LASUITE_DOCS_S3_ACCESS_KEY_ID` | `lasuite-docs-runtime` | Identifiant S3 du stockage média |
| `APP_LASUITE_DOCS_S3_SECRET_ACCESS_KEY` | `lasuite-docs-runtime` | Secret S3 du stockage média |
| `APP_LASUITE_DRIVE_DJANGO_SECRET_KEY` | `lasuite-drive-runtime` | Django de Drive : signature des sessions |
| `APP_LASUITE_DRIVE_OIDC_CLIENT_ID` | `lasuite-drive-runtime` | Client OIDC de Drive (Authentik) |
| `APP_LASUITE_DRIVE_OIDC_CLIENT_SECRET` | `lasuite-drive-runtime` | Secret OIDC de Drive (Authentik) |
| `APP_LASUITE_DRIVE_REDIS_URL` | `lasuite-drive-runtime` | URL Valkey de Drive (cache et broker Celery) |
| `APP_LASUITE_DRIVE_S3_ACCESS_KEY_ID` | `lasuite-drive-runtime` | Identifiant S3 du stockage média |
| `APP_LASUITE_DRIVE_S3_SECRET_ACCESS_KEY` | `lasuite-drive-runtime` | Secret S3 du stockage média |
| `APP_LASUITE_OFFICE_ADMIN_PASSWORD` | `lasuite-office-admin` | Mot de passe administrateur d'OnlyOffice |
| `APP_LASUITE_OFFICE_ADMIN_USERNAME` | `lasuite-office-admin` | Compte administrateur d'OnlyOffice |
| `APP_LASUITE_OFFICE_WOPI_PROOF_PRIVATE_PEM` | `lasuite-office-proof` | Clé privée de la preuve WOPI |
| `APP_LASUITE_OFFICE_WOPI_PROOF_PUBLIC_PEM` | `lasuite-office-proof` | Clé publique de la preuve WOPI |
| `APP_LASUITE_YHUB_POSTGRES_URI` | `lasuite-yhub-runtime` | URI PostgreSQL de Yhub |
| `APP_LASUITE_YHUB_REDIS_URL` | `lasuite-yhub-runtime` | URL Valkey de Yhub (collaboration) |

Les valeurs OIDC viennent aussi d'Authentik (blueprints `apps-lasuite-docs.yaml` et `apps-lasuite-drive.yaml`, importés dans le ConfigMap `authentik-blueprints`).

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

## Qualification CNPG et Valkey

Trois clusters CNPG (`databases.yaml`) archivent leurs WAL vers l'ObjectStore
`lasuite-cnpg-r2` (bucket R2 `homelab-backup-cnpg`, préfixe `homelab/lasuite`, rétention
14 j) et sont sauvegardés chaque jour (`backup.yaml`) ; la restauration se fait depuis
l'archive barman, avec les identifiants en lecture seule (`R2_CNPG_RESTORE_RO_ACCESS_KEY_ID`,
`R2_CNPG_RESTORE_RO_SECRET_ACCESS_KEY`), dans un cluster jetable, comme
`docs/operations/pg-shared-app-restore-drill.md`. Le cache Valkey (`valkey.yaml`) est sans
persistance : `requests` 50m/128Mi, `limits` 1 CPU/512Mi, `emptyDir` borné à 256 Mio
(limites CPU en cœur entier : semgrep refuse en CI une limite fractionnaire).

## Reste

- Relevé Doppler (présence des 18 clés) : preuve runtime, `bash scripts/doppler-presence-check.sh`.
- Restauration CNPG prouvée : preuve runtime, `barman-cloud` vers un cluster jetable.
- Broker Celery persistant et défaut-deny Cilium du namespace `lasuite` (aucune
  `CiliumNetworkPolicy` aujourd'hui, ni Valkey ni CNPG) : hors PRD-146.
