# Optio : limites de capacité (PLT-519)

Ce document fait foi pour le nombre d'agents Optio simultanés sur `homelab` (namespace `optio`, chart
`oci://ghcr.io/jonwiggins/optio` 0.26.12). Exploitation : `docs/operations/optio.md`, tickets : `docs/operations/optio-intake.md`.

## Plafonds natifs

| Plafond | Valeur | Où le changer |
|---|---|---|
| Tâches de dépôt simultanées, tous dépôts | `OPTIO_MAX_CONCURRENT=2` | `k8s/applications/platform/optio/kustomization.yaml` (patch du Deployment `optio-api`, conteneur `api`) |
| Agent par dépôt | `maxConcurrentTasks: 1` | `k8s/applications/platform/optio/config/repo-*.yaml` |
| Reprises automatiques par tâche | `OPTIO_MAX_AUTO_RESUMES=3` | idem, même patch |
| Agents par pod et pods du dépôt `kube-ops` | 5 agents par pod, 2 pods | réglages du dépôt dans l'interface Optio : hors Git (travail privé) |

Le chart 0.26.12 n'expose aucune valeur pour les deux variables `OPTIO_MAX_*` (amont : 5 agents, 10 reprises) : le
patch les pose.

Le worker compte les tâches `provisioning` et `running` et retient la plus petite limite du dépôt :
`maxConcurrentTasks`, ou agents par pod × pods (`apps/api/src/workers/task-worker.ts`, v0.26.12). Une tâche en trop
reste en file dans Optio. Optio ne distingue pas lecture et écriture : une tâche en lecture seule prend aussi la
place de son dépôt. Hors de ce décompte, avec leur propre limite par défaut : les Jobs (dispatch, triage ;
`OPTIO_MAX_WORKFLOW_CONCURRENT`, 5), les agents persistants (`OPTIO_MAX_PERSISTENT_AGENT_TURNS_RUNNING`, 5), les revues
natives (`OPTIO_PR_REVIEW_WORKER_CONCURRENCY`, 4 ; coupées par `reviewEnabled: false`) et les sessions interactives.

Le dispatch garde 3 places par défaut (`--slots`) et ne connaît pas la limite par dépôt. Trois tickets du même dépôt
peuvent donc prendre les trois places : un seul tourne, et aucun autre dépôt n'est servi.

## Quotas du namespace `optio` (`k8s/applications/platform/optio/quota.yaml`)

| Objet | Valeur | Portée |
|---|---|---|
| ResourceQuota `optio-agents` | PVC 24, stockage 240 Gi, requêtes CPU 8 et mémoire 24 Gi, limites CPU 40 et mémoire 80 Gi | namespace entier : API, Redis, agents |
| ResourceQuota `optio-agent-pods` | 12 pods | pods **sans** PriorityClass : API (1 pod) + Redis (1 pod) ⇒ **10 pods d'agents** au plus |
| LimitRange `optio-container-defaults` | requêtes 250m / 512Mi, limites 2 CPU / 4Gi par conteneur, PVC 20 Gi au plus | conteneurs et volumes sans valeur explicite |

Le CronJob de maintenance `optio-secret-sync` porte la PriorityClass `optio-maintenance`
(`k8s/infrastructure/security/optio-agents/priorityclass.yaml`) : il ne compte pas dans les 12 pods.
Chaque pod d'agent porte 2 PVC (home, workspace) de 10 Gi : 24 PVC et 240 Gi ⇒ 12 pods de dépôt au plus,
moins les PVC orphelins conservés (PLT-661), qui occupent aussi le quota.

## Dépôts admis sur Pi

Les dépôts de `pi.admit` (`scripts/optio/pi-release.json`) n'ont pas de quota propre : leurs pods de dépôt
sont comptés par le quota `optio-agent-pods` (10 pods au plus) comme ceux des autres dépôts. Admettre
`website` (profil `web`, merge humain inchangé) ouvre un dépôt de plus à la file, pas une capacité de plus.
Le coupe-circuit Pi (PLT-691) peut suspendre une admission après des échecs qualifiés, sans modifier aucun
fichier Git.

## Ce que consomme un agent

`k8s/applications/platform/optio/values.yaml` ne fixe pas de ressources pour les agents : un conteneur qui
n'en déclare pas retombe sur le LimitRange (250m / 512Mi de requête, 2 CPU / 4Gi de limite). Les réglages
du dépôt `kube-ops` (mémoire 2 à 8 Gi, CPU 0.5 à 4) sont plus larges : 2 agents à 8 Gi = 16 Gi au plus,
sous le quota mémoire du namespace (80 Gi). À un agent par pod : 0.75 CPU et 2.3 Gi de requête.

## Ce que consomme le setup du pod

`.optio/setup.sh` écrit les outils de contrôle dans `$HOME/.local/bin` et le python épinglé dans
`$HOME/.local/python`, donc dans le PVC home de 10 Gi du pod : environ 600 Mio au total, dont 55 Mio pour
`helm` et 58 Mio pour `kubectl` (PLT-655). Le budget de démarrage est de 240 s ; passé ce délai, les outils
restants sont signalés ABSENT et le pod démarre quand même. Cette empreinte reste marginale devant les 10 Gi
du PVC home : elle ne change pas le nombre de pods d'agents que le quota autorise.

## Lever une limite

1. `k8s/applications/platform/optio/quota.yaml` **avant** `OPTIO_MAX_CONCURRENT` : sinon l'API server
   refuse le pod (`Forbidden: exceeded quota`) et Optio cesse de prendre du travail en silence.
2. `OPTIO_MAX_CONCURRENT` et `OPTIO_MAX_AUTO_RESUMES` dans `k8s/applications/platform/optio/kustomization.yaml`.
3. `maxConcurrentTasks` dans `config/repo-*.yaml` ; agents par pod et pods restent dans l'interface Optio.
4. `mise run check` → PR → merge → Argo réconcilie ; retour arrière : revert du commit, pour le plafond global seulement.

Le manifeste l'emporte sur la valeur déjà en base et sur l'interface. Retirer `maxConcurrentTasks` d'un manifeste
ne remet pas l'ancienne valeur : elle reste à 1. Pour l'augmenter, écrire la nouvelle valeur dans le manifeste.

Changer `OPTIO_MAX_CONCURRENT` redémarre l'API. D'après le code, les tâches en cours continuent dans leur pod et l'API les
reprend ; si elles dépassent le plafond, aucune n'est arrêtée, les suivantes attendent.

Essai local (image 0.26.12, base jetable, 22/12/2026) : trois dépôts à 10 en base passent à 1 dès la lecture des
manifestes. Une deuxième tâche du même dépôt reste en file (`Repo concurrency saturated`, `max: 1`) ; une troisième
tâche, sur un autre dépôt, aussi (`Global concurrency saturated`).
Les tâches « en cours » étaient posées à la main dans la base : aucun agent réel n'a tourné.

Les volumes d'agents sont conservés avec leur StatefulSet (PLT-661,
`k8s/infrastructure/security/optio-agents/volume-retention.yaml`) : le travail non poussé d'une tâche
`needs_attention` survit à la suppression du StatefulSet. Les PVC orphelins occupent quand même une
place du quota de 24 : leur nettoyage est décrit dans [optio-entretien.md](optio-entretien.md).

## Surveillance et preuve

`k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml` : `OptioAgentVolumesNearlyFull` (75 % des PVC),
`OptioAgentSlotsStuck` (plus de place depuis 3 h). Preuve STATIC : valeurs lues dans Git, cluster non vérifié.

Le bilan hebdomadaire (`bash scripts/optio/factory-report.sh --weekly`, voir
`docs/operations/optio-factory-report.md`) classe les blocages de la factory par cause : un quota atteint
y apparaît en cause `quota`, un budget de requêtes épuisé en cause `budget de requêtes`, avec le nombre de
tâches et de tickets touchés. Une cause récurrente donne un seul ticket à ouvrir, que la fiche de capacité
suit d'une semaine à l'autre.

## Audit statique des tickets candidats (PLT-722)

`scripts/optio/ticket-quality-audit.py` relit un export de tickets et signale les défauts de préparation
(dépôt absent, ambigu ou non admis ; preuve de fin non définie ; dépendance sans état connu, y compris
archivée ; verrou incohérent ; périmètre réparti en sous-tickets). Les constats sont des recommandations :
ni label, ni clôture, ni appel de modèle. Preuve STATIC : sortie JSON déterministe du script sur une
fixture synthétique (`tests/harness/optio-ticket-quality-audit-test.sh`) ; le contrat d'entrée réutilisable
est décrit dans l'en-tête du script.

Un lot dont la forme ne permet pas de lire les tickets est refusé (code 2) : un rapport sans constat ne
vaut pas « lot relu ». Le constat « dépendance archivée » n'atteint que les exports qui portent le champ
d'archivage du bloqueur (`archivedAt` ou `archived`) : c'est l'appelant qui l'ajoute à l'export.
