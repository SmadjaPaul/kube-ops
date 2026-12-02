# Exploitation d'Optio (PLT-339)

## Composants

Namespace `optio`. Chart `oci://ghcr.io/jonwiggins/optio` v0.26.9, Argo CD.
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
`just check` → PR → merge → Argo réconcilie. Vérifier : `just verify-delivery homelab optio`.
Effet de `rbac.clusterRole.create: false` sur les pages de vue d'ensemble du cluster : **NON VÉRIFIÉ**.

## Version 0.26.9 (0.26.4 → 0.26.9, PLT-339)

Conclusion : montée de version sans migration de base ; le chart 0.26.9 est identique au chart 0.26.4
(seuls `version` et `appVersion` de `Chart.yaml` changent). Statut : STATIC (rendu `kustomize build
--enable-helm` comparé avant/après : labels de version, images API/web, tag d'agent, somme de contrôle de
la ConfigMap). RUNTIME : NOT_TESTED.

| Pin | 0.26.4 | 0.26.9 |
|---|---|---|
| chart `optio` | `a097a795…` | `3bc5bf3c…` |
| `optio-api` (API, `optio-secret-sync`, drill de rotation) | `31de15bb…` | `5848e948…` |
| `optio-web` | `0c68d82d…` | `2701f261…` |
| `optio-agent-base` (tag seul, non épinglé par digest : limite du chart, préfixe plus tag ; digest en commentaire de `values.yaml`) | `4c76bc13…` | `5b71eece…` |

Ce qui change pour nous : 0.26.6 (démarrage de pod : attente 300 s au lieu de 120 s,
`OPTIO_POD_READY_TIMEOUT_MS` ; Linear : recherche par identifiant, plus d'`issueSearch`), 0.26.7 (pod de
dépôt tardif récupéré par le contrôle de santé), 0.26.8 (tâche de ticket rangée dans l'espace de travail de
son dépôt ; `OPENCODE_API_KEY` devient une connexion d'agent, secret réservé ; nous n'en stockons pas),
0.26.9 (`needs_attention` → `completed` si la PR est mergée, `failed` si elle est fermée, au prochain
réconciliateur, 5 min ; correctif `ws`). Aucun champ de tâche, route ou variable utilisés par
`dispatch.sh`, `triage.py` ou `factory-report.sh` n'est modifié (diff amont 0.26.4…0.26.9 : aucun fichier de
routes de tâches, de schéma ni de migration).

Non couvert par la montée : l'image Pi (`factory-optio-pi`) dérive d'`optio-agent-node:0.26.4` et remplace
l'image des dépôts admis (`pi-image.yaml`). Le correctif 0.26.5 (marqueur de disponibilité des scripts
d'init, livré dans les images d'agent) n'y arrive qu'à la reconstruction de l'image Pi (agent-harness).
Les images Pi et OpenClaw gardent un `ws` vulnérable (amont, non corrigé en 0.26.9).

Preuve Pi : `scripts/optio/pi-release.json` et `dispatch.sh` exigent une tâche d'exécution enregistrée
sous Optio `0.26.4`. Ils ne sont pas modifiés ici : une preuve sous 0.26.9 exige un canari réel
(NOT_PROVEN tant qu'il n'existe pas).

Retour arrière 0.26.9 → 0.26.4 : `git revert <commit de montée>` (un seul commit : chart, digests API/web,
tag d'agent, `optio-secret-sync`, drill de rotation, documents). Pas de migration à défaire : le schéma
est inchangé, l'ancienne API relit la base telle quelle. Argo CD réconcilie ; un pod de dépôt déjà en
service garde son image jusqu'à son recyclage. Vérifier : `just verify-delivery homelab optio`.
Le retour arrière ne défait pas : (a) les tâches déjà passées de `needs_attention` à `completed` ou
`failed` par le réconciliateur 0.26.9 ; (b) une éventuelle mise à jour de la preuve Pi
(`pi-release.json`, constante `0.26.4` de `dispatch.sh`) faite après un canari 0.26.9 : la ramener à la main.
