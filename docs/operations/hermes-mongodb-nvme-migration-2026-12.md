# Hermes et MongoDB LibreChat : volumes sur le NVMe, départ à neuf (PLT-885)

Statut : préparé, **non appliqué**. Niveau de preuve : STATIC.

## Pourquoi

Les deux disques de `tank` (14 To) ne s'arrêtent jamais : ~11 écritures par seconde chacun
(mesure du 15/12/2026, RUNTIME). Avec Loki (PR séparée,
`loki-nvme-migration-2026-12.md`), les écrivains restants sont `hermes-data` (~20 Ko/s)
et `librechat-mongodb` (~4 Ko/s). Les mettre sur `longhorn-fast` laisse `tank` sans écriture
permanente, étape préalable à la veille de `sda`/`sdb`.

## Décision de Paul (conversation du 15/12/2026)

Départ à neuf accepté : les données actuelles ne sont **pas** reprises
(mémoire et sessions Hermes classées `IRREPLACEABLE`, conversations LibreChat `USEFUL`).
La classe de données reste inchangée (`backup-coverage-classes.tsv`).
Les anciens volumes `longhorn-bulk` sont `Retain` : les supprimer plus tard, sur ordre de Paul.
Les dernières sauvegardes hors site (R2) restent la seule voie de reprise des anciennes données.

## Changements

- `hermes-personal/applicationset.template.json` et ApplicationSet généré : `hermes-data` en `longhorn-fast` (5 Gi).
- `hermes-engineering/values.json` : idem.
- `personal-librechat-application.yaml` : `mongodb.persistence.storageClass: longhorn-fast` (10 Gi).
- `tests/harness/db-storage-bulk-exceptions.tsv` : ligne MongoDB retirée (le test échoue sur une ligne sans objet).

`storageClassName` d'une PVC est immuable : la synchro Argo seule échoue. Les applications
`hermes-engineering`, `hermes-t-6e91c2a8` et `personal-librechat` n'ont pas de synchro automatique,
donc rien ne change avant la procédure.
MongoDB : ne **jamais** régénérer le secret `librechat-mongodb` (`ignoreDifferences` en place).
Un volume neuf s'initialise avec le mot de passe du secret existant.

## Procédure (agent admin ou Paul, après le merge, une charge à la fois)

Avant : lire `docs/registre-operations.md` (Atlas) et y inscrire l'opération avant de la déclarer finie.

```bash
cd homelab-infra
just kubectl -n librechat scale deployment librechat-mongodb --replicas=0
just kubectl -n librechat get pvc librechat-mongodb -o jsonpath='{.spec.storageClassName}'
just kubectl -n librechat delete pvc librechat-mongodb
```

Puis synchroniser l'application `personal-librechat` (Argo recrée la PVC en `longhorn-fast`
et remet le déploiement à son nombre de réplicas). Même séquence pour :

| Namespace | Déploiement | PVC | Application Argo |
|---|---|---|---|
| `hermes-engineering` | `hermes` | `hermes-data` | `hermes-engineering` |
| `hermes-t-6e91c2a8` | `hermes` | `hermes-data` | `hermes-t-6e91c2a8` |

1. La classe lue avant suppression doit être `longhorn-bulk`. Sinon, arrêter.
2. La suppression de la PVC laisse le PV en `Released` (`Retain`) : le noter, ne pas le supprimer.
3. Vérifier après chaque synchro : PVC en `longhorn-fast`, pod prêt, application `Synced`/`Healthy`.
4. LibreChat : se connecter et créer une conversation. Hermes : lancer une session d'essai.
   Les comptes et réglages stockés dans ces volumes sont à recréer (départ à neuf).

## Preuves attendues (RUNTIME)

- PVC `longhorn-fast` pour les trois volumes.
- `sum(rate(node_disk_writes_completed_total{device=~"sd[ab]"}[30m]))` proche de 0 une fois Loki aussi déplacé.
- Écritures NVMe supplémentaires attendues : ~25 Ko/s (~2 Go/jour, estimation).

## Retour arrière

Revert de la PR, puis même procédure. Les données écrites depuis la bascule sont perdues.
