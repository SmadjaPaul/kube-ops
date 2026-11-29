# Précontrôle de sauvegarde Velero du jour — fleet-mysql-fast (PLT-606)

Précontrôle **en lecture seule** exigé avant toute action destructive sur le
StatefulSet `fleet-mysql-fast` (namespace `fleet`, PVC `data-fleet-mysql-fast-0`,
`k8s/optional/fleet/mysql.yaml`). Découpé de PLT-600 : le précontrôle ne supprime
aucun fichier, ne change aucune image et ne supprime aucun pod.

## Usage

```bash
bash scripts/fleet-mysql-backup-precheck.sh [--cluster homelab|oracle-a1] [--date AAAA-MM-JJ]
```

- `--cluster` : `homelab` par défaut (le namespace `fleet` n'existe pas sur `oracle-a1`).
- `--date` : journée UTC à vérifier (par défaut la journée en cours). La journée est
  celle de l'horloge Velero : le Schedule `velero-daily-fleet` part à 02:35 UTC.

## Ce qui est lu

Uniquement via le chemin de lecture unique `scripts/kubectl-ro.sh`
(`scripts/lib/kube-read.sh`), dans le namespace `velero` :

- `schedules.velero.io` : le Schedule qui couvre le namespace `fleet`
  (`k8s/infrastructure/controllers/velero/schedules/daily-fleet.yaml`).
- `backups.velero.io` : les Backups produits par ce Schedule (sélecteur
  `velero.io/schedule-name`), celui de la journée demandée.
- `podvolumebackups.velero.io` : preuve complémentaire, le PVC
  `data-fleet-mysql-fast-0` est-il dans ce Backup (non décisif).

Aucune écriture : ni `kubectl-rw.sh`, ni suppression, ni patch.

## Verdict

| Verdict | Signification | Code de sortie |
|---|---|---|
| `PRECHECK=PASS` | le Backup du jour existe et est `Completed` | 0 |
| `PRECHECK=FAIL` | Backup du jour absent (`backup_absent`), dans un autre état (`backup_not_completed`) ou aucun Schedule ne couvre `fleet` (`no_schedule`) | 1 |
| `PRECHECK=BLOCKED` | lecture du cluster impossible (`blocked_lecture_schedules`, `blocked_lecture_backups`) | 2 |

Sortie informative : `FLEET_MYSQL_BACKUP`, `FLEET_MYSQL_BACKUP_PHASE`,
`FLEET_MYSQL_BACKUP_COMPLETED_AT`, `FLEET_MYSQL_BACKUP_SCHEDULE`,
`FLEET_MYSQL_BACKUP_DATE`, `FLEET_MYSQL_PVC_BACKUP`,
`FLEET_MYSQL_LAST_BACKUP*` (dernier Backup connu, pour contexte).

## Portée de la preuve

`PRECHECK=PASS` prouve l'état **RUNTIME** du Backup du jour (`Completed`) et sa
présence dans le cluster. Il ne prouve pas qu'une restauration fonctionne : la
restauration reste démontrée par un drill (`just backup-audit`, runbooks de
restauration). Un Backup `Completed` est le préalable à l'action, pas sa garantie.

## Test

`tests/harness/fleet-mysql-backup-precheck-test.sh` : hors ligne (faux
`kubectl-ro.sh` et fixtures JSON), il couvre le Backup du jour `Completed`, son
absence, un état non `Completed`, l'absence de Schedule, la surcharge `--date`,
la lecture impossible, et vérifie qu'aucun appel mutant n'est émis.
