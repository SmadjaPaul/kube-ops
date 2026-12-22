# Écritures CI, OOM et évictions des runners (PLT-935)

Fiche de capacité et runbook du volume d'écritures des runners CI et de leur
stabilité. La mesure vient de **Prometheus**, jamais d'une mesure physique de
l'hôte (PLT-885, ticket PLT-935) : pas de SMART, pas de compteur de disque lu
sur la machine, seulement les métriques du cluster.

## Les cinq workloads mesurés

Un workload est un scale set ARC, c'est-à-dire une Application
`k8s/optional/github-actions-arc-*` : son `releaseName` est le nom du scale set
et son namespace est celui des pods runner.

| Workload | Scale set ARC | Namespace |
| --- | --- | --- |
| `homelab-infra-ci` | `homelab-infra-ci-arc` | `arc-runners` |
| `website` | `website-ci-arc` | `arc-runners-website` |
| `agent-harness` | `agent-harness-ci-arc` | `arc-runners-agent-harness` |
| `kube-ops-pr` | `kube-ops-pr-ci-arc` | `arc-runners-kube-ops-pr` |
| `kube-ops` | `kube-ops-ci-arc` | `arc-runners-kube-ops` |

Le namespace `arc-runners` héberge aussi le scale set `homelab-iac-pilot-arc`
et le namespace `arc-runners-agent-harness` le scale set
`agent-harness-agents-arc` : aucun des deux n'est l'un des cinq workloads
mesurés. Le rapport les montre par namespace, il ne les attribue pas à un
workload : le total par namespace dépasse donc le total par workload, c'est
attendu.

## Les deux bases

| Base | Valeur | Rôle |
| --- | --- | --- |
| Référence | 134 Go/jour | niveau de comparaison du volume des cinq workloads réunis |
| Plafond | 290 Go/jour | seuil au-delà duquel l'alerte `CIRunnerWritesAboveCeiling` se déclenche |

1 Go = 10^9 octets. Les deux bases viennent de PLT-885 et sont reprises par
PLT-935 ; la valeur comparée à ces bases vient de Prometheus, pas de l'hôte.

## Où la mesure vit

| Élément | Emplacement |
| --- | --- |
| Tableau de bord | `CI Writes & Stability` (uid `ci-writes-stability`), dossier `40 — Software Factory`, ConfigMap `grafana-ci-writes-dashboard` |
| Règles Prometheus | `k8s/infrastructure/monitoring/prometheus-stack/ci-writes-rules.yaml` |
| Script de rapport | `scripts/ci-write-measurement.sh` |
| Contrats | `tests/harness/ci-writes-dashboard-test.sh`, `tests/harness/ci-write-measurement-test.sh` |

Ce document ne couvre pas le cache de providers OpenTofu des jobs
`homelab-infra` (volume `homelab-infra-ci-tf-plugin-cache`) : son alerte de
remplissage et sa procédure de purge sont dans
[ci-tf-plugin-cache.md](ci-tf-plugin-cache.md) (PLT-997).

Les quatre règles d'enregistrement lues par le tableau de bord :

| Série | Sens |
| --- | --- |
| `kubeops:ci_writes_bytes:1d` | octets écrits sur 24 h par workload |
| `kubeops:ci_writes_bytes_namespace:1d` | octets écrits sur 24 h par namespace (référence) |
| `kubeops:ci_oom_kills:1d` | conteneurs runner OOMKilled par workload |
| `kubeops:ci_evictions:1d` | pods runner évincés par workload |

Les cinq alertes : `CIRunnerWritesAboveReference` (warning, 134 Go/jour),
`CIRunnerWritesAboveCeiling` (critical, 290 Go/jour), `CIRunnerWritesUnattributed`
(warning : un namespace écrit alors que son workload n'a aucune série attribuée, les
deux alertes de volume sous-estiment alors le total), `CIRunnerOOMKilled`,
`CIRunnerEvicted`.

## Produire le rapport versionné

```bash
bash scripts/ci-write-measurement.sh --days 1 --cluster homelab \
  --sortie docs/operations/ci-writes-<date>.md
```

La lecture passe par `scripts/kubectl-ro.sh` (proxy de lecture Prometheus du
cluster, identité `agent-operator`) : c'est le seul chemin de lecture autorisé
pour un agent. Sans accès, le script sort en **2** et n'écrit aucun rapport :
aucune valeur n'est inventée. Un rapport versionné porte donc toujours des
valeurs réellement lues.

## Méthode

| Mesure | Source |
| --- | --- |
| Écritures | `increase(container_fs_writes_bytes_total{...}[1d])`, pseudo-conteneur `POD` exclu (les écritures du pod sont déjà celles de ses conteneurs) |
| Attribution par workload | le nom du pod runner porte le nom du scale set (`<scale-set>-...`) |
| OOM | `max_over_time(kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}[1d]) > 0`, compté par pod |
| Évictions | `max_over_time(kube_pod_status_reason{reason="Evicted"}[1d]) > 0`, compté par pod |

L'attribution par workload ne peut pas passer par les séries de
kube-state-metrics : un runner qui a terminé n'existe plus, ses écritures
restent pourtant dans l'historique cAdvisor. Le nom du pod, lui, reste dans
l'étiquette de la série.

## Limites connues

- Une série absente sur la fenêtre (workload ou namespace) s'affiche « aucune
  série » : c'est une absence, pas un zéro mesuré. Un zéro est un zéro observé.
- L'attribution par workload repose sur la convention de nom du pod runner
  (`<scale-set>-...`). Le rapport vérifie que chaque workload tient dans son
  namespace : il annonce « attribution non établie » si un workload dépasse
  son propre namespace, ou si aucun workload n'est attribué alors que les
  namespaces écrivent (le nom du pod ne porte pas le scale set) ; les valeurs
  par namespace font alors foi. Une fenêtre sans aucune écriture s'annonce
  « aucune mesure ».
- Le total ne somme que les workloads qui ont une série. Avec moins de cinq, il
  s'affiche « Total CI partiel (k/5) » et un verdict « sous » une base est non
  conclusif ; sans aucune série, ni total ni verdict (« non mesuré »). Une réponse
  Prometheus en erreur, du cluster ou d'un fichier `--input`, sort en 3.
- La fenêtre par défaut est 24 h, celle des bases de PLT-885. Avec `--days N`,
  les Go/jour affichés et comparés aux bases sont le volume de la fenêtre
  divisé par N ; le total de la fenêtre reste affiché à côté.
- Avec `--input`, le rapport annonce le fichier comme source et précise qu'il
  ne prouve rien au niveau RUNTIME : seule une lecture du cluster en fait foi.

## Preuve

| Niveau | Ce que ce niveau établit | Comment |
| --- | --- | --- |
| STATIC | les règles, le tableau de bord, le script et leurs contrats | `tests/harness/ci-writes-dashboard-test.sh`, `tests/harness/ci-write-measurement-test.sh` |
| RECONCILED | Argo a appliqué les règles et le tableau de bord | `just verify-delivery homelab infra-monitoring-prometheus-stack` |
| RUNTIME | les valeurs réelles par workload | `bash scripts/ci-write-measurement.sh` (lecture Prometheus) |
| USER | — | sans objet : aucune action utilisateur dans ce ticket |

État à la livraison de la PR : STATIC seulement (tests ci-dessus). RECONCILED et RUNTIME
restent à produire après le merge, par les commandes du tableau ; ce document ne les
affirme pas.

La mesure d'écriture du 2026-11-12 (runners ARC, 391 Go/jour tous scale sets
confondus) reste la référence d'avant PLT-214 et PLT-417, qui ont déplacé les
écritures des runners vers la RAM et le tier bulk :
[compute-baseline-2026-11-12.md](compute-baseline-2026-11-12.md).
