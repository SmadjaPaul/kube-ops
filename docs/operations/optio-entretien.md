# Optio : entretien automatique des pods (PLT-518)

Le CronJob `optio-secret-sync` (`k8s/applications/platform/optio/secret-sync.yaml`, namespace
`optio`) passe toutes les 15 minutes et fait deux choses dans le même run : resynchroniser les
secrets privés d'Optio et nettoyer les pods d'agents inactifs.
Exploitation : [optio.md](optio.md) — routage privé : [optio-gateway.md](optio-gateway.md) —
prise des tickets : [optio-intake.md](optio-intake.md).

## Ce que fait l'entretien

1. **Secrets** — pour l'utilisateur Optio configuré, écrit dans le magasin chiffré d'Optio
   (portée `user`) `OPTIO_GATEWAY_URL`, `OPTIO_GATEWAY_KEY`, puis `CLAUDE_AUTH_MODE=gateway`
   (écrite en dernier), plus `LINEAR_INTAKE_KEY` si la clé Linear est présente. Une valeur déjà à
   jour n'est pas réécrite ; chaque ligne journalisée vaut `SYNC_STATUS=PASS <NOM> unchanged|written`.
2. **Nettoyage** — une tâche de dépôt (`kind=repo`) arrêtée depuis plus de 2 h sans être `completed`
   (`needs_attention`, `pr_opened`) et sans `recovery_required` passe
   `worktree_state = 'removed'` (les tâches `failed` et `cancelled` sont libérées par Optio lui-même
   après 2 h, `OPTIO_PRESERVED_WORKTREE_RETENTION_MS=7200000`, PLT-963) ; une ligne de pod de dépôt en erreur (`pool=repo`), sans pod ni
   agent actif, de plus de 15 min est supprimée. Optio supprime ensuite le StatefulSet inactif ;
   ses volumes sont **conservés** (PLT-661, `k8s/infrastructure/security/optio-agents/volume-retention.yaml`,
   `whenDeleted: Retain`) : le travail non poussé d'une tâche `needs_attention` reste sur le volume
   du dépôt, jusqu'au nettoyage des PVC orphelins décrit plus bas.

Un seul run à la fois (`concurrencyPolicy: Forbid`, `backoffLimit: 2`, `activeDeadlineSeconds:
300`) ; il compte hors quota de pods d'agents (PriorityClass `optio-maintenance`), donc des slots
d'agents saturés ne l'arrêtent pas.

## Ce qui est perdu

- **Le travail non poussé** d'une tâche nettoyée : le worktree d'une tâche `failed` ou `cancelled`
  est supprimé par Optio et son pod d'agent arrêté ; pour une tâche `needs_attention`, le worktree
  reste sur le volume `workspace` du dépôt (PLT-661 : les volumes survivent à leur StatefulSet) et
  n'est perdu qu'au nettoyage des PVC orphelins. Les commits déjà poussés ne sont pas touchés.
- **La trace** d'une ligne de pod en erreur : la ligne est supprimée de la base, son diagnostic
  disparaît avec elle.
- **Rien** pour une tâche marquée `recovery_required` : elle n'est jamais nettoyée.

## Les PVC orphelins (PLT-661)

Les volumes d'un dépôt sont conservés quand son StatefulSet est supprimé : c'est le comportement
attendu d'Optio amont (`apps/api/src/services/k8s-workload-service.ts:272-275`, tag `v0.26.4` :
« PVCs created by volumeClaimTemplates are NOT deleted (they persist for reuse) »). Un PVC dont le
StatefulSet n'existe plus est donc **orphelin** : il occupe une place du quota (24 PVC) et porte les
worktrees (`/workspace/tasks/<taskId>`) des tâches du dépôt.

Nettoyage, quand l'alerte `OptioAgentVolumesNearlyFull` sonne ou avant qu'elle sonne :

1. Lister les PVC et les StatefulSets du namespace :
   `kubectl get pvc -n optio -l managed-by=optio -o custom-columns=NAME:.metadata.name,TYPE:.metadata.labels.optio\.type`
   et `kubectl get statefulset -n optio -l managed-by=optio -o name`.
   Un PVC `home-<statefulset>-<ordinal>` ou `workspace-<statefulset>-<ordinal>` dont le StatefulSet
   `<statefulset>` n'est plus dans la seconde liste est orphelin.
2. **Garde** : ne rien supprimer tant qu'une tâche est en `needs_attention` ou `pr_opened` — son travail
   peut n'être pas poussé, et Optio laisse son worktree en place pour ces états. Le janitor libère une
   tâche de dépôt arrêtée depuis 2 h (`worktree_state='removed'`) ; le worktree d'une tâche
   `needs_attention` ou `pr_opened` libérée reste dans le volume orphelin. Récupérer d'abord ce travail
   (monter le PVC orphelin, lire `/workspace/tasks/<taskId>`), puis passer à l'étape 3.
3. Supprimer le PVC orphelin : `kubectl delete pvc <nom> -n optio` (le volume Longhorn suit : `Delete`).
4. Revérifier le quota : `kubectl get resourcequota optio-agents -n optio -o yaml` (`used`/`hard`).

Le StatefulSet qu'Optio recrée pour le dépôt adopte ses volumes : un PVC ne doit pas être supprimé
tant que le dépôt peut revenir.

## Vérifier le dernier passage

1. Jobs du namespace : `bash scripts/kubectl-ro.sh get jobs -n optio`
2. Journaux du dernier Job (nom `optio-secret-sync-<suffixe>`) :
   `bash scripts/kubectl-ro.sh logs -n optio job/<job>` — attendu : les lignes `SYNC_STATUS=PASS`
   puis `JANITOR_STATUS=PASS released=<n> pruned=<n>`. `SYNC_STATUS=FAIL` : lire le nom de
   l'erreur, jamais de valeur de secret.
3. Horodatage du CronJob : `bash scripts/kubectl-ro.sh get cronjob -n optio optio-secret-sync`
   (`lastScheduleTime`, `lastSuccessfulTime`).
4. Alerte `OptioMaintenanceStale` : aucun run réussi depuis 1 h
   (`k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml`).

Seul le dernier Job réussi et les deux derniers échecs sont conservés (`successfulJobsHistoryLimit:
1`, `failedJobsHistoryLimit: 2`) et un Job est supprimé 24 h après sa fin : l'absence de Job ne
prouve donc pas un échec.
