# Diagnostic du `.frm` MySQL 8.4 de Fleet (PLT-605)

Preuve `STATIC` seulement : `tests/harness/fleet-mysql-frm-orphan-check-test.sh`, client `mysql` simulé
et fichiers vides, aucun `mysqld` 8.4 réel. L'exécution sur Fleet de production reste à faire.

Fleet est revenu à MySQL 8.4.13 (`k8s/optional/fleet/mysql.yaml`). Un `.frm` hérité de MySQL 5.7
(`fleet/mdm_android_configuration_profiles.frm`) bloque la conversion vers 9.7.4 (PLT-600).

## Cause réelle (24/12/2026) : ne pas retirer de fichier, ne pas monter en 9.7

La prémisse ci-dessus est écartée par une lecture des sources (preuve `STATIC`, non rejouée sur un serveur) :

- MySQL 9.6 retire `MD5()` et `SHA1()` du serveur ; une table dont une colonne générée les appelle cesse de
  fonctionner après la montée ([manuel 9.7](https://dev.mysql.com/doc/refman/9.7/en/legacy-hashing-component.html)).
- Le schéma de Fleet v4.95.0 a cinq colonnes `GENERATED ALWAYS AS (... md5(...))`. La première table concernée,
  par ordre alphabétique, est `mdm_android_configuration_profiles`, celle nommée par l'erreur.
- Fleet ne prend pas en charge MySQL 9.7 ([fleetdm/fleet#40898](https://github.com/fleetdm/fleet/issues/40898), ouverte).
- La base a été chargée par dump logique dans un datadir 8.4 neuf (PLT-344) : aucun `.frm` hérité n'est attendu.
  Le nom `.frm` du message `MY-013135` désigne la définition de la table (lecture non confirmée sur le serveur).

Fleet reste en MySQL 8.4 (règle Renovate dédiée). Reprendre la montée avec une version de Fleet qui corrige
#40898. `frm_file_present=no` est le résultat attendu du diagnostic ci-dessous.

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
