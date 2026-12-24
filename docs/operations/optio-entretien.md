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

Chaque jour à 13:23 UTC, le CronJob `optio-volume-scan` (namespace `optio`) fait la simulation et n'a aucun droit de
suppression de volume. Son journal (`logs job/<job> -n optio` pendant 24 h, puis Loki,
`{namespace="optio", pod=~"optio-volume-scan-.*"}`) donne une ligne `WOULD_DELETE` ou `SKIP` par instance, précédée de ses pertes.
Une instance simulée depuis moins de 6 jours et que rien n'a montée depuis n'est pas rescannée
(`SKIP reason=already_simulated at=<date>`) : son résultat est dans le journal de ce jour-là (Loki garde 7 jours).
`--apply` est donc possible du 2e au 6e jour après la simulation. Un scan lancé du Mac compte aussi, mais son résultat
n'est pas dans Loki : les dix orphelins scannés le 24/12/2026 sont sautés jusqu'au passage du 31/12. Le Job échoue
(`no_scan_completed`, alerte `KubeJobFailed`) si aucun scan du passage n'a pu lire son volume.

Outil (PLT-942), avec une identité admin :

- `bash scripts/optio/orphan-pvc-janitor.sh [<statefulset>]` : simulation, tous les orphelins ou un seul. Une instance
  nommée est toujours rescannée, ce qui relance son délai de 48 h. La
  première ligne est l'empreinte du contrôle (`ORPHAN_SCRIPTS=<sha256>` : les deux scripts et `pi.admit`).
- `bash scripts/optio/orphan-pvc-janitor.sh --apply <statefulset> <empreinte>` : supprime les **deux** volumes de
  cette seule instance, `workspace` et `home`. `<empreinte>` est le `fingerprint=` de la simulation approuvée : il
  couvre ses lignes `LOSES=`, `REFLOG=` et `CHECK_ON_GITHUB=`, et le script refuse si l'une a changé.

**Ce que `--apply` perd.** Seul le travail Git bloque. Le reste est annoncé par une ligne `LOSES=` (dossier de
tête, nombre de fichiers, octets), puis supprimé : transcriptions Claude Code (`claude_sessions`) et Pi
(`pi_sessions`), `optio/runs`, fichiers ignorés par Git, tout le contenu de `home`, commits que seul un reflog
atteint (`git/reflog:<n>`, SHA dans `REFLOG=`), fichiers inconnus dans `.git` (`git/inconnu`). Ces fichiers n'ont pas de copie complète ; `task_logs` coupe les résultats d'outils à 300
caractères. Paul approuve cette perte à chaque commande, au vu de la simulation, puis une fois pour toutes dans
la PR qui automatisera la suppression.

Conditions avant `--apply`, à vérifier à la main :

1. même `ORPHAN_SCRIPTS` que la simulation, relancée pour cette instance si l'empreinte a changé ;
2. au moins 48 h depuis la simulation (un scan compte comme un usage) ;
3. chaque commit des références `origin/*` du volume est contenu dans une branche ou une PR sur GitHub : contrôler
   chaque SHA de `CHECK_ON_GITHUB=` (`origin/main` du volume, qu'un agent a pu déplacer, et les pointes qu'elle ne
   contient pas) avec
   `gh api repos/<dépôt>/commits/<sha>/pulls` (une PR suffit ; sinon chercher la branche) ;
4. aucune tâche Optio en attente sur le dépôt (`needs_attention`, `pr_opened`) ;
5. un volume à la fois : une instance par commande, résultat relu avant la suivante ;
6. `LOSES=` de la simulation approuvé par Paul, par son empreinte.

Le script refuse de lui-même une instance dont les PVC ne sont pas exactement `home-<sts>-0` et
`workspace-<sts>-0`, un volume monté, créé ou utilisé il y a moins de 48 h (`lastPodRefAt` de Longhorn : l'heure de
suppression du StatefulSet n'est enregistrée nulle part), un StatefulSet recréé entre-temps, et ce que
`scripts/optio/orphan-pvc-scan.sh` (lecture seule) bloque : commit absent de `origin/*`, stash, fichier modifié ou
non suivi, `.env`, base, clé ou état Terraform ignorés, exclusion git locale inconnue, opération git en cours, dépôt hors des worktrees déclarés ou dans
`home`, origine hors de `pi.admit` (`scripts/optio/pi-release.json`), chemin illisible.

Limites : un commit que ni référence ni reflog n'atteint n'est pas vu, et le reflog d'un worktree déjà retiré est
perdu ; un `lost+found` à root, illisible, est toléré ; le dépôt propre à chaque volume n'est pas vérifiable, le PVC
n'en porte pas le nom. Le script ne touche jamais au quota.

Le nom `optio-repo-<hash>` est `sha256(JSON.stringify([repoUrl, clé d'isolation]))` tronqué à 24
caractères (Optio 0.26.12, `apps/api/src/services/pod-isolation.ts`) ; la clé d'isolation (label de pod
`optio.isolation`) dérive du workspace, du propriétaire, de la finalité (travail ou revue) et du profil
d'identifiants de la tâche (réglages, secrets de pod, options d'agent). Un même dépôt a donc plusieurs
StatefulSets si ces valeurs changent, chacun avec ses 2 PVC. Le StatefulSet qu'Optio recrée avec les
mêmes valeurs adopte ses volumes (19/12/2026 : `optio-repo-1c26f288…` recréé 12 jours après sa création) ;
avec d'autres valeurs il en crée de nouveaux et l'ancien volume reste orphelin. Un PVC ne doit pas être
supprimé tant que son StatefulSet peut revenir : la relecture du janitor le vérifie.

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
