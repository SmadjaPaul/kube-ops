# Optio : alertes de capacité (PLT-517)

Règles : `k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml` (PrometheusRule `optio-capacity`,
namespace `monitoring`). Les quatre sont `severity: warning` : visibles dans Prometheus et Alertmanager, et
notifiées sur ntfy par une sous-route dédiée (PLT-526, voir « Notification » plus bas).

Repères du namespace `optio` (`k8s/applications/platform/optio/quota.yaml`) : 24 PVC (240 Gi) et 12 pods
sans PriorityClass — `optio-api` et Redis en occupent 2 ; le CronJob de maintenance est hors quota
(PriorityClass `optio-maintenance`). Un pod d'agent garde 2 PVC (home, workspace) de 10 Gi.

## Notification (PLT-526)

La route par défaut d'Alertmanager envoie les `warning` et les `info` vers le receiver `null`
([alert-runbooks.md](alert-runbooks.md)). Une sous-route dédiée, placée avant ce fallback, envoie les
alertes Optio vers le receiver ntfy existant :

```yaml
- receiver: ntfy-critical
  matchers: ['alertname =~ "Optio.*"', 'severity = "warning"']
  group_wait: 5m
  group_interval: 30m
  repeat_interval: 12h
```

- **Où** : le topic ntfy des alertes `critical` — même receiver `ntfy-critical`, même secret
  `ALERTMANAGER_NTFY_URL`, aucune URL en clair. Aucun receiver, aucune URL et aucun secret nouveaux :
  c'est le routage qui change, pas le destinataire.
- **Quand** : première notification 5 min après le début de l'alerte (`group_wait`), puis au plus une
  toutes les 30 min (`group_interval`), et répétition de la même alerte après 12 h (`repeat_interval`).
  Les trois alertes partagent le groupe `namespace=optio` (hérité de la route par défaut) : une seule
  notification les liste.
- **Ce qui ne change pas** : les alertes `critical` gardent leur route dédiée, les autres `warning` et
  `info` continuent d'aller vers `null`, et les inhibitions sont inchangées. Seules les alertes dont le
  nom commence par `Optio` et dont la sévérité est `warning` sont concernées.

### Couper ces notifications

Supprimer la sous-route `alertname =~ "Optio.*"` de
`k8s/infrastructure/monitoring/prometheus-stack/values.yaml` (`alertmanager.config.route.routes`), puis
`mise run check` → PR → merge : Argo réconcilie et les trois alertes redeviennent muettes (receiver `null`),
sans autre effet de bord. Retour arrière : revert de la PR (ni receiver, ni URL, ni inhibition ajoutés).

## OptioAgentVolumesNearlyFull

- **Sens** : au moins 75 % des 24 PVC du quota (18) sont pris depuis 30 min — l'alerte compte les PVC,
  pas l'espace. À 24, plus aucun pod d'agent ne démarre : ses PVC ne peuvent plus être créés.
- **Cause probable** : les volumes des dépôts sont conservés (`whenDeleted: Retain`, PLT-661) : le PVC
  d'un StatefulSet supprimé reste orphelin et occupe une place du quota. Le janitor PLT-516 ne libère
  qu'une tâche de dépôt arrêtée depuis 2 h à l'état `needs_attention`, `failed`, `cancelled` ou
  `pr_opened` : un travail actif ou récent garde son StatefulSet et ses volumes.
- **Première vérification** : `bash scripts/kubectl-ro.sh get resourcequota optio-agents -n optio -o yaml`
  (`used`/`hard`), puis `bash scripts/kubectl-ro.sh get pvc -n optio` (nombre et âge) et
  `get statefulsets -n optio -l managed-by=optio` (les agents qui les tiennent). Les PVC orphelins
  sont ceux dont le StatefulSet n'existe plus : leur nettoyage est décrit dans
  [optio-entretien.md](optio-entretien.md), section « Les PVC orphelins (PLT-661) ».

## OptioOrphanAgentVolumes (PLT-942)

- **Sens** : au moins un PVC `home-` ou `workspace-optio-repo-<hash>-0` n'a plus de StatefulSet et le quota de
  volumes est pris à 75 % ou plus, les deux depuis 48 h : le délai ne court qu'une fois les 75 % atteints. Tant que la place ne manque pas, la fuite n'est que journalisée.
- **Première vérification** : le journal du CronJob `optio-volume-scan` (simulation quotidienne), puis la
  section « Les PVC orphelins (PLT-661) » de [optio-entretien.md](optio-entretien.md). Ne pas relever le quota.

## OptioAgentSlotsStuck

- **Sens** : les 12 places du quota de pods sont prises depuis 3 h. Aucun pod ne démarre plus dans le
  namespace : Optio ne prend plus de ticket, en silence.
- **Cause probable** : des pods d'agent ne sont pas libérés (le janitor du CronJob de maintenance n'a pas
  tourné, ou la tâche de dépôt est encore active). Le quota est global au namespace : `optio-api`, Redis
  et les pods de Job y comptent aussi.
- **Première vérification** : `bash scripts/kubectl-ro.sh get pods -n optio` (qui tient une place, depuis
  quand), puis `bash scripts/kubectl-ro.sh get resourcequota optio-agent-pods -n optio -o yaml`.

## OptioMaintenanceStale

- **Sens** : le CronJob `optio-secret-sync` (toutes les 15 min) n'a pas réussi depuis plus d'une heure.
  La clé privée de la passerelle et la clé d'intake Linear ne sont plus rafraîchies, et le janitor PLT-516
  ne libère plus les pods d'agents : c'est la cause amont des deux alertes ci-dessus.
- **Cause probable** : le Job échoue (`SYNC_STATUS=FAIL`) : variable d'entrée vide, base
  `pg-shared-homelab` injoignable, table interne absente de l'image épinglée. Ou le pod ne démarre pas
  (Secret d'entrée manquant : `optio-llm`, `optio-db`, `optio-app`), le CronJob est suspendu, ou le Job
  précédent bloque le suivant (`concurrencyPolicy: Forbid`, `activeDeadlineSeconds: 300`).
- **Première vérification** : `bash scripts/kubectl-ro.sh get cronjob optio-secret-sync -n optio -o yaml`
  (`lastScheduleTime`, `suspend`), `bash scripts/kubectl-ro.sh get jobs -n optio`, puis
  `bash scripts/kubectl-ro.sh logs -n optio job/<job>` : `SYNC_STATUS=FAIL` ou `JANITOR_STATUS=PASS`.

Limite (OptioMaintenanceStale) : un CronJob qui n'a jamais réussi n'a pas de série, l'alerte reste
muette ; vérifier alors `lastScheduleTime` et les Jobs. Jamais de valeur de secret affichée.
Contexte : [optio.md](optio.md), [intake Linear](optio-intake.md).
