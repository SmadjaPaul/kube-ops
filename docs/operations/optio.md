# Exploitation d'Optio (PLT-339)

## Composants

Namespace `optio`. Chart `oci://ghcr.io/jonwiggins/optio` v0.26.12, Argo CD.
Pods : `optio-api` (API port 4000 + conteneur `web` port 3000), Redis in-cluster (sans TLS ni auth,
accès limité par CiliumNetworkPolicy), pods d'agents créés à la demande (label `managed-by=optio`,
quota 2).

## Accès

**Gateway/internal uniquement** (`optio.smadja.dev`) — aucune exposition publique (MANDAT 30). Linear est interrogé en sortie ; aucun webhook entrant.

## Connexion Authentik

Fournisseur OIDC `auth.smadja.dev/application/o/optio/`. PKCE activé, `trustEmail: true`,
scopes `openid email profile groups`, session 168 h.
Secrets : `optio-oidc` (clés `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET`) depuis Doppler.

## Répartition des routes HTTP

| Préfixe | Backend | Raison |
|---|---|---|
| `/api/internal` | aucun (erreur Gateway) | Réservé aux agents via le Service cluster ; jamais exposé |
| `/ws` | `optio-api:4000` | WebSockets, cookie de session + Origin de confiance |
| `/api` + `Authorization: Bearer …` | `optio-api:4000` | PAT/CLI ; le proxy web supprimerait l'en-tête |
| `/` (tout le reste) | `optio-web:3000` | Proxy web : convertit le cookie en token, gère le défi de connexion |

## Isolation réseau des pods d'agents

CiliumNetworkPolicy default-deny ingress/egress. Les pods d'agents ne sortent que vers :
DNS, `optio-api`, `agentgateway`, récepteur OTLP Alloy et une liste FQDN sur 443.
Le NetworkPolicy du chart est **désactivé** (additivité Cilium : l'activer annulerait la liste FQDN).

## Secrets (noms uniquement, jamais de valeur)

| Secret (namespace `optio`) | Clés |
|---|---|
| `optio-db` | `DATABASE_URL` |
| `optio-app` | `OPTIO_ENCRYPTION_KEY` |
| `optio-oidc` | `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET` |
| `optio-admins` | `OPTIO_DEPLOYMENT_ADMINS` |
| `optio-github-app` | `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID`, `GITHUB_APP_PRIVATE_KEY` |
| `optio-llm-pi` | `OPENAI_API_KEY` (clé virtuelle Agentgateway `optio-pi`, générée dans le cluster) |
| `optio-ghcr-pull` | `.dockerconfigjson` (lecture GHCR, clé Doppler `APP_FACTORY_ARC_GHCR_READ_TOKEN`) |

Mot de passe DB : secret `pg-optio` (namespace `databases`), généré dans le cluster (T1, `CreatedOnce`, `Orphan`).

## Base de données et sauvegarde

Cluster CNPG `pg-shared-homelab` (namespace `databases`), base `optio`, rôle `optio`.
Connexion TLS : `pg-shared-homelab-rw.databases.svc.cluster.local:5432`.
`CONNECT FROM PUBLIC` révoqué par un Job PostSync.

Sauvegarde : barman-cloud, ObjectStore `pg-shared-homelab-r2` (R2), daily 03:40 UTC, WAL archivé.
RPO objectif 5 min — **NON VÉRIFIÉ** (drill : `docs/operations/pg-shared-app-restore-drill.md`).

## Retour arrière

Argo CD avec `selfHeal`. Modifier `values.yaml` ou `kustomization.yaml` sur une branche `claude/`,
`mise run check` → PR → merge → Argo réconcilie. Vérifier : `just verify-delivery homelab optio`.
Effet de `rbac.clusterRole.create: false` sur les pages de vue d'ensemble du cluster : **NON VÉRIFIÉ**.

## Version 0.26.12 (0.26.9 → 0.26.12, PLT-773)

Statut : STATIC (rendu `kustomize build --enable-helm` comparé : labels de version, images API/web, tag
d'agent, image Redis, somme de contrôle de la ConfigMap). RUNTIME : NOT_TESTED.

| Pin | 0.26.9 | 0.26.12 |
|---|---|---|
| chart `optio` | `3bc5bf3c…` | `5eb539f6…` |
| `optio-api` (API, `optio-secret-sync`, `optio-triage-watch`, drill de rotation) | `5848e948…` | `ce2f4bc7…` |
| `optio-web` | `2701f261…` | `bbeb0c48…` |
| `optio-agent-base` (tag seul ; digest en commentaire de `values.yaml`) | `5b71eece…` | `26777a45…` |
| Redis (défaut du chart) | `redis:7-alpine` `6ba19c50…` | `redis:7.4.12-alpine3.22` `7f7d30b7…` |

Ce qui change pour nous : 0.26.10 reprend une tâche dont la CI est rouge quand le suivi de PR la voit en
premier (reprise native, active seulement sur les tâches `autoResume: true` d'agent-harness, PLT-773), recrée un pod de dépôt
dont le StatefulSet a été supprimé, et ajoute **une migration** (colonne d'espace de travail des
fournisseurs de tickets, appliquée au démarrage). 0.26.11 et 0.26.12 : correctifs de sécurité, aucune
migration. Redis n'a pas de persistance : son redémarrage vide la file, le réconciliateur la reconstruit
(NOT_TESTED).

Preuve Pi : `dispatch.sh` n'accepte qu'une preuve enregistrée sous `0.26.12`. `pi-release.json` n'en porte
aucune : l'admission de `agent-harness` ne change pas. L'image Pi dérive toujours d'`optio-agent-node:0.26.4`.

Changement de comportement : à partir de 0.26.10, une tâche dont la CI est rouge peut passer en
`needs_attention` même avec `autoResume: false` (aucune reprise lancée) ; sur une tâche `autoResume: true`, Optio reprend d'abord (plafond), puis `needs_attention`.

Avant le merge : dump logique de la base `optio` du jour (Job `pg-shared-homelab-dump` `Complete`, ligne
`uploaded pg-shared-homelab/optio/<horodatage>.dump` dans ses journaux), aucune tâche `running`.
Après : `just verify-delivery homelab optio`, connexion OIDC, un passage du dispatch en succès.

Retour arrière : `git revert <commit de montée>` (un seul commit). La colonne ajoutée par la migration
reste en base ; l'API 0.26.9 ne la lit pas (NOT_TESTED). En cas d'échec, restaurer la seule base `optio`
depuis le dump quotidien (`k8s/infrastructure/database/pg-shared-homelab/dump-cronjob.yaml`, bucket
`homelab-backup-pgdump`, rétention 14 jours, `pg_restore`, NOT_TESTED). Les écritures postérieures au dump
sont perdues : geste destructif, accord de Paul.
