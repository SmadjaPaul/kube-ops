# Diagnostic du `.frm` MySQL 8.4 de Fleet (PLT-605)

Statut : diagnostic livré et testé sur une instance 8.4 représentative
(`FLEET_MYSQL_FRM_ORPHAN_CHECK_CONTRACT=PASS`). L'exécution sur l'instance Fleet de production
reste à faire par l'opérateur : accès au cluster bloqué dans le pod (`KUBE_ACCESS=BLOCKED`).

## Contexte

Fleet est revenu à MySQL 8.4.13 (`k8s/optional/fleet/mysql.yaml`). Un `.frm` hérité de MySQL 5.7
(`fleet/mdm_android_configuration_profiles.frm`) reste dans le datadir et bloque la conversion
vers 9.7.4 (PLT-600). Le diagnostic établit en lecture seule que la table existe dans le
dictionnaire 8.4 et que le `.frm` est orphelin : 8.4 ne lit plus les `.frm`, la définition fait
foi dans le dictionnaire transactionnel.

## Usage

Dans le conteneur MySQL de Fleet (identité opérateur ; `agent-operator` n'a pas d'`exec`) :

```bash
kubectl -n fleet exec -i fleet-mysql-fast-0 -- bash -s -- --datadir /var/lib/mysql/data \
  < scripts/fleet-mysql-frm-orphan-check.sh
```

Options : `--host H --port P` (TCP), `--password-env NOM` (défaut `MYSQL_ROOT_PASSWORD`),
`--database`, `--table`, `--mysql-bin`, `--expect-version`.

## Sortie

`PASS` (code 0) : table présente dans le dictionnaire 8.4 et `.frm` orphelin. `FAIL` (1) :
diagnostic exécuté, faits différents (table absente, `.frm` absent). `BLOCKED` (2) :
environnement bloquant (client `mysql` absent, datadir illisible, serveur injoignable, version
≠ 8.4). Lignes notables : `dictionary_table_present=yes`, `frm_orphan=yes`,
`frm_orphan_reason=mysql_8_4_does_not_read_frm_files`, `mutations=0`.

## Ce que le diagnostic ne fait pas

Aucune suppression, aucun déplacement de fichier, aucun changement d'image ni de StatefulSet,
aucune commande de mutation (deux `SELECT` sur `information_schema`, un `find` en lecture), rien
d'écrit dans le dépôt ; le mot de passe n'est jamais affiché. La suppression du `.frm` est un
lot distinct, décidé par Paul (copie vérifiée avant toute suppression).

## Preuve et reste à faire

```bash
bash tests/harness/fleet-mysql-frm-orphan-check-test.sh
```

Le test construit une instance 8.4 représentative (client `mysql` simulé qui répond comme un
8.4.13, datadir 8.4 avec l'`.ibd` de la table et le `.frm` hérité de 5.7) et vérifie le verdict
explicite, le caractère SELECT-only des requêtes journalisées, l'intégrité du datadir, l'absence
du mot de passe dans la sortie, l'absence de verbe SQL ou de commande de mutation, et les cas `FAIL` / `BLOCKED`.

Reste à faire : (1) exécuter le diagnostic sur l'instance Fleet 8.4 de production et joindre la
sortie (preuve `RUNTIME`) ; (2) décider, dans un lot distinct, de la suppression du `.frm`.
