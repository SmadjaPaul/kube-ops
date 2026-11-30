# Diagnostic du `.frm` MySQL 8.4 de Fleet (PLT-605)

Preuve `STATIC` seulement : `tests/harness/fleet-mysql-frm-orphan-check-test.sh`, client `mysql` simulé
et fichiers vides, aucun `mysqld` 8.4 réel. L'exécution sur Fleet de production reste à faire.

Fleet est revenu à MySQL 8.4.13 (`k8s/optional/fleet/mysql.yaml`). Un `.frm` hérité de MySQL 5.7
(`fleet/mdm_android_configuration_profiles.frm`) bloque la conversion vers 9.7.4 (PLT-600).

## Usage

Dans le conteneur MySQL de Fleet (identité opérateur ; `agent-operator` n'a pas d'`exec`) :

```bash
kubectl -n fleet exec -i fleet-mysql-fast-0 -- bash -s -- --datadir /var/lib/mysql/data \
  < scripts/fleet-mysql-frm-orphan-check.sh
```

Options : `--help`.

## Sortie

- `PASS` (code 0) : table présente dans le dictionnaire 8.4 ET fichier `.frm` présent ;
  `frm_orphan=yes`, `read_only=yes`, `mutations=0`.
- `FAIL` (1) : table ou fichier absent (`frm_orphan=no`, motif dans `frm_orphan_reason`), requête
  non `SELECT` refusée (`read_only=no`), ou liste des `.frm` modifiée.
- `BLOCKED` (2) : client `mysql` ou mot de passe absent, datadir illisible, serveur injoignable,
  version différente de 8.4.

## Limites

Aucune suppression, aucun déplacement, aucun changement d'image ni de StatefulSet. La suppression
du `.frm` est un lot distinct (copie vérifiée avant toute suppression).
