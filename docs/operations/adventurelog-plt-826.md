# PLT-826 — Personal Experiences : AdventureLog, Immich et l'agenda

**Conclusion : AdventureLog v0.14.0 est qualifié et n'est pas déclaré.** Neuf points sur dix passent (version,
licence, image, API, OIDC, ACL, export/restauration, Immich, coût CPU/RAM) ; le dixième échoue : AdventureLog exige
l'extension PostgreSQL **PostGIS**, absente de la base partagée `pg-shared-homelab` et des images CNPG. L'application
n'est donc pas déclarée ; le parcours s'appuie sur RustiCal, Miniflux, Karakeep et Immich, sans double synchronisation.

Niveau de preuve : **STATIC**. Le contrat a été revu à la source (tag `v0.14.0` et documentation amont) et l'arbre
déclaré par Git est contrôlé par `scripts/adventurelog-readiness.py` ; aucun état de cluster lu, aucun secret demandé.

## Qualification (sources : tag `v0.14.0` et documentation amont)

| Point | Verdict | Fait | Source |
|---|---|---|---|
| Version | PASS | v0.14.0 « Abisko », publiée le 24/11/2026 | GitHub, release `v0.14.0` |
| Licence | PASS | GPL-3.0 : hébergement interne admis, pas de redistribution | `LICENSE`, API GitHub |
| Image | PASS | `ghcr.io/seanmorley15/adventurelog:v0.14.0`, index multi-architecture linux/amd64 et linux/arm64, digest `sha256:9b375cba…` | API GHCR, 08/12/2026 |
| API | PASS | API REST documentée (schéma OpenAPI), clés d'API par utilisateur et à portée limitée, serveur MCP | `backend/server/API.md`, `configuration/api_keys.md`, `mcp_server.md` |
| OIDC | PASS | django-allauth, fournisseur « OpenID Connect », callback `/accounts/oidc/<fournisseur>/`, redirect `^https://<site>/accounts/oidc/.*$` | `configuration/social_auth/authentik.md` |
| ACL | PASS | serveur signé-seul : `DISABLE_REGISTRATION=True`, `ALLOW_PUBLIC_ACCESS=False`, `SOCIALACCOUNT_ALLOW_SIGNUP=False` ; login local conservé (`FORCE_SOCIALACCOUNT_LOGIN=False`) | `configuration/environment_variables.md` |
| Export et restauration | PASS | serveur : `scripts/backup.sh` (base SQL, média, env) puis `scripts/restore.sh` ; par compte : export dans Réglages → Données et stockage ; réimport : `manage.py import_backup` | `configuration/backups.md` |
| Immich | PASS | intégration documentée, par compte, clé en lecture seule (`asset.read`, `asset.view`, `album.read`, `library.read`, `user.read`), copie locale désactivée : des références, pas des copies | `configuration/immich_integration.md` |
| Coût CPU/RAM | PASS | `GUNICORN_WORKERS=2`, `GUNICORN_THREADS=4`, memcached embarqué dans l'image, ni Redis ni Valkey ; v0.14.0 annonce une mémoire réduite | `configuration/environment_variables.md` |
| Base de données | **FAIL** | `django.contrib.gis` et moteur `django.contrib.gis.db.backends.postgis` : PostGIS obligatoire | `backend/server/main/settings.py` |

## La porte bloquante : PostGIS

- AdventureLog sert la carte et les coordonnées par GeoDjango (`PointField`, SRID 4326) ; sans `postgis`, la base ne
  démarre pas. L'amont utilise d'ailleurs `postgis/postgis:16-3.5` comme base.
- La base partagée `pg-shared-homelab` tourne l'image `ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie` et ne
  déclare aucune extension PostGIS (`k8s/infrastructure/database/pg-shared-homelab/cluster.yaml`).
- Les images CNPG ne publient pas de variante PostGIS : la sonde de tags du 08/12/2026 renvoie 404 sur
  `18.4-standard-trixie-postgis`, `17.7-standard-bookworm-postgis` et `postgis`, et la documentation CNPG ne
  mentionne pas PostGIS.

La porte `base_postgis` lit la structure du manifeste (`spec.postgresql.extensions`, avec `yq`) : une mention
textuelle de PostGIS ne l'ouvre pas. La porte `deployed_tree` suit le contrat des descripteurs : les deux formes
(`argocd-app.yaml` et `argocd-app.<cluster>.yaml`) déclarent une application.

Options, dont la décision revient à Paul :

1. **Image PostgreSQL avec PostGIS pour CNPG** : à construire et publier ailleurs (ce dépôt ne construit pas
   d'images), puis à basculer sur `pg-shared-homelab` ; l'image est partagée par toutes les bases (Miniflux, Optio,
   …) : redémarrage de l'instance et reprise à prouver.
2. **Instance PostGIS dédiée dans le namespace de l'app** : contredit D-2026-11-13-02 (une base = une `Database`
   de `pg-shared`), perd l'archivage WAL et le drill de restauration CNPG, stockage en tier bulk
   (`tests/harness/db-storage-tier-guard-test.sh`).
3. **Ne pas déclarer AdventureLog** — option retenue pour ce lot : le parcours reste sur RustiCal, Miniflux,
   Karakeep, Vikunja et Immich, comme le prévoit le repli du ticket.

## Le parcours, et qui fait autorité

| Étape | Autorité | Ce qui reste interdit |
|---|---|---|
| Découvrir une idée | Miniflux (flux RSS choisis), Karakeep (article retenu), SearXNG à la demande | scraping systématique, API Engagement, FFRandonnée, RSS-Bridge sans besoin réel |
| Proposer | Vikunja (engagements) | double synchronisation Vikunja ↔ RustiCal |
| Planifier | **RustiCal fait autorité des rendez-vous** (CalDAV) | une seconde application d'agenda |
| Vivre et retrouver | Immich (photos, lecture seule) | copie de photo ou de GPS brut vers Orilue : ni l'une ni l'autre ; seules des références et des agrégats |
| Garder la trace | `experience_summary` (PLT-823) | agrégat sans consentement individuel pour une expérience commune |

Aucun manifeste de `k8s/` ne cite une source hors périmètre ; la porte `agenda_authority` refuse un second CalDAV.

## Ce que Git ne peut pas déclarer

Si la porte base s'ouvre, Git déclare le Deployment (image épinglée par digest), le Service, l'HTTPRoute
`adventurelog.smadja.dev` sur `Gateway/internal`, la CiliumNetworkPolicy par défaut deny, le compte `adventurelog`
dans `pg-shared`, le schedule Velero du volume média et les ExternalSecrets (rôle base, secret OIDC, clé Django).
En revanche Git ne peut pas déclarer l'application sociale OIDC, la clé d'API Immich en lecture seule (gestes du
propriétaire), le premier compte administrateur, ni une restauration prouvée : à prouver par un drill `pg_dump`
plus archive du volume média.

## Recette fictive

`tests/fixtures/personal-experience/itinerary.ics` porte les quatre étapes (idée, proposition, sortie validée,
souvenir) en données fictives : il s'importe dans RustiCal par CalDAV pour rejouer l'étape « événement d'agenda »
sans toucher aux données réelles ; le contrat refuse dans cette fixture toute adresse, tout organisateur, toute
localisation et toutes coordonnées GPS. Parcours réel, supervisé par le propriétaire : une idée est retenue dans
Miniflux ou Karakeep, la proposition est adaptée à l'agenda, la validation crée l'événement RustiCal, l'expérience
et les références photos Immich s'y rattachent, les agrégats alimentent `experience_summary` (PLT-823, hors de ce lot).

## Vérifier

```sh
python3 -I scripts/adventurelog-readiness.py
bash tests/harness/adventurelog-qualification-contract-test.sh
```

Statuts : qualification STATIC = PASS ; porte `base_postgis` = NO_GO ; admission = NO_GO ; parcours réel = NOT_TESTED ; restauration = NOT_PROVEN.

## Reste

- Décision de plateforme sur PostGIS (option 1 ou 2 ci-dessus) ; déclaration d'`adventurelog` (Application Argo, base,
  volume média, OIDC Authentik, schedule Velero) après ouverture de la porte ; parcours réel : USER ; `experience_summary` : PLT-823.
