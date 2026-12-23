# Exploitation d'Optio (PLT-339)

## Composants

Namespace `optio`. Chart `oci://ghcr.io/jonwiggins/optio` v0.30.0, Argo CD.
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

## Version 0.30.0 (0.26.12 → 0.30.0)

Statut : STATIC, plus un essai local (images officielles, base PostgreSQL 18 jetable). RUNTIME : NOT_TESTED.

| Pin | 0.26.12 | 0.30.0 |
|---|---|---|
| chart `optio` | `5eb539f6…` | `2d58a318…` |
| `optio-api` (API, `optio-secret-sync`, `optio-triage-watch`) | `ce2f4bc7…` | `439cc6a4…` |
| `optio-web` | `bbeb0c48…` | `0a2a4b8f…` |
| `optio-agent-base` (tag seul ; digest en commentaire de `values.yaml`) | `26777a45…` | `556ebd05…` |

**Rendu.** Seuls changent les labels de version, les images, le tag d'agent, la somme de contrôle et sept
variables nouvelles qui gardent le comportement actuel (un pod par dépôt, aucun groupe requis à la connexion).
Rôles, volumes et Redis sont identiques.

**Base.** 22 migrations, appliquées au démarrage de l'API. Elles ajoutent des tables et des colonnes ; aucune
table ni colonne n'est supprimée. PostgreSQL 18 du chart ne nous concerne pas (base CNPG externe).
Une migration est sans retour : `1797041800_trigger_secret_digests.sql` remplace par une empreinte le secret des
déclencheurs `pylon`, `alertmanager`, `datadog` et `jenkins`.

**Ruptures amont sans effet lu ici.** Connexion Codex par app-server retirée ; CLI Optio sur Node 22.12 au moins ;
filtres de commentaires GitHub en syntaxe RE2 ; webhooks signés. Nous n'utilisons aucun webhook entrant.

**Changement de comportement.** Une tâche dont l'agent travaille encore sur sa PR n'est plus signalée ni reprise en
double. Un check GitHub `neutral` compte comme réussi ; la 0.26.12 le lit comme un échec et peut relancer un agent.

**`neutral` n'est pas un verdict.** `factory-review-attempt` en `neutral` veut dire « essai sans verdict ».

- Fusion par Optio : non. Le dispatch crée chaque tâche avec `autoMerge: false`, qui prime sur le réglage du dépôt.
- Fin de tâche : non. Optio ne termine une tâche que sur une PR mergée (code 0.30.0 exécuté : `noop` si elle est ouverte).
- Fusion par factory-merge sur kube-ops : refusée, le check `factory-review` doit être `success`
  (`tests/harness/optio-neutral-check-test.sh`).
- Effet restant : le dispatch peut écrire « PR prête, merge attendu » dans Linear avant le verdict. Se fier au check
  `factory-review` de la PR.

### Essai local

| Étape | Résultat |
|---|---|
| base créée par l'API 0.26.12, avec un dépôt, un secret, une tâche et un Job | PASS, 142 migrations |
| API 0.30.0 sur la même base | PASS, 164 migrations, mêmes données relues, tâche créée |
| retour à l'API 0.26.12 sur la base migrée | PASS, données relues, tâche créée, réglage de dépôt écrit |
| scripts de `optio-secret-sync` et `optio-triage-watch` avant, après et au retour | mêmes sorties |
| `config/repo-*.yaml` lus par l'API 0.30.0 | PASS, neuf dépôts à `maxConcurrentTasks: 1` |

Limite : petite base neuve, sans cluster, sans connexion OIDC et sans pod d'agent.

### Avant le merge

1. Désactiver le travail « Orchestrateur sans LLM » dans Optio ; attendre qu'aucune tâche ne tourne.
2. **Sauvegarde obligatoire** : dump logique de la base `optio` du jour. Preuve : ligne
   `uploaded pg-shared-homelab/optio/<horodatage>.dump` du Job `pg-shared-homelab-dump` (04:20, R2, 14 jours).
   La sauvegarde continue CNPG existe aussi, mais elle restaure tout le cluster partagé. Lecture seule :

   ```bash
   bash scripts/kubectl-ro.sh get cronjob pg-shared-homelab-dump -n databases -o jsonpath='{.status.lastSuccessfulTime}'
   job="$(bash scripts/kubectl-ro.sh get jobs -n databases -o name --sort-by=.metadata.creationTimestamp |
     grep pg-shared-homelab-dump | tail -n 1)"
   bash scripts/kubectl-ro.sh logs "$job" -n databases -c upload | grep 'uploaded pg-shared-homelab/optio/'
   ```

### Après le merge

1. `just verify-delivery homelab optio`, connexion OIDC, dernier Job `optio-secret-sync` en succès.
2. Une tâche réelle Pi jusqu'à sa PR : l'image Pi dérive toujours d'`optio-agent-node:0.26.4`.
3. Réactiver le travail « Orchestrateur sans LLM ».

### Retour arrière

1. Désactiver le travail « Orchestrateur sans LLM », attendre la fin des tâches, puis `git revert` du commit de
   montée. La base reste migrée : l'API 0.26.12 l'accepte (essai local, sans déclencheur entrant). L'amont demande
   de restaurer le dump (notes 0.28.0), car l'ancienne API ne lit pas les nouveaux secrets de webhook : avec un tel
   déclencheur, ressaisir son secret ou passer à l'étape 2.
2. En dernier recours, restaurer la seule base `optio` depuis le dump (`pg_restore`, NOT_TESTED sur `optio`). Les
   écritures postérieures au dump sont perdues : geste destructif, accord de Paul.
