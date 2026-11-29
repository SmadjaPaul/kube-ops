# Diagnostic du `.frm` MySQL 8.4 de Fleet (PLT-605)

Statut : diagnostic livré et testé sur une instance 8.4 représentative
(`FLEET_MYSQL_FRM_ORPHAN_CHECK_CONTRACT=PASS`). L'exécution sur l'instance Fleet de production
reste à faire par l'opérateur : depuis le pod de travail, l'accès au cluster est bloqué
(`scripts/kubectl-ro.sh auth whoami` → `KUBE_ACCESS=BLOCKED`, pas de session Doppler).

## Contexte

Fleet est revenu à MySQL 8.4.13 (`k8s/optional/fleet/mysql.yaml`, image
`mysql:8.4.13`). Un fichier `.frm` hérité de MySQL 5.7 reste dans le datadir et bloque la
conversion du même datadir vers 9.7.4 (PLT-600). Avant de décider quoi que ce soit sur ce
fichier, il faut établir deux faits, en lecture seule :

1. la table `mdm_android_configuration_profiles` existe dans le dictionnaire 8.4 ;
2. le fichier `.frm` trouvé dans le datadir est orphelin : MySQL 8.4 ne lit plus les `.frm`
   (la définition fait foi dans le dictionnaire transactionnel), le serveur n'utilise donc
   pas ce fichier.

## Ce que fait le diagnostic

`scripts/fleet-mysql-frm-orphan-check.sh` :

- interroge le dictionnaire par `SELECT` sur `information_schema.tables` (deux requêtes :
  `SELECT VERSION()` et la recherche de la table) ;
- liste les `.frm` du datadir (`find`, lecture seule) et compare la liste avant/après ;
- affiche les faits et un statut `FLEET_MYSQL_FRM_ORPHAN_CHECK=PASS|FAIL|BLOCKED`
  (code de retour 0, 1, 2).

## Ce que le diagnostic ne fait pas

- il ne supprime pas le `.frm` et ne déplace aucun fichier ;
- il ne modifie pas l'image MySQL ni le StatefulSet ;
- il n'exécute aucune commande de mutation : uniquement des `SELECT`, et le mot de passe est
  lu dans une variable d'environnement sans jamais être affiché ;
- il n'écrit rien dans le dépôt.

La suppression du `.frm` est un lot séparé, décidé par Paul : le fichier est de toute façon
la preuve d'un état antérieur, et la donnée n'est jamais l'unique copie (Safety).

## Utilisation

Dans le conteneur MySQL de Fleet (identité opérateur ; l'identité `agent-operator` n'a pas
d'`exec`) :

```bash
kubectl -n fleet exec -i fleet-mysql-fast-0 -- bash -s -- --datadir /var/lib/mysql/data \
  < scripts/fleet-mysql-frm-orphan-check.sh
```

Options utiles : `--host H --port P` (serveur TCP au lieu du socket local),
`--password-env NOM` (variable d'environnement du mot de passe, `MYSQL_ROOT_PASSWORD` par
défaut), `--database`, `--table`, `--mysql-bin`, `--expect-version`.

## Sortie attendue sur l'instance Fleet

```text
server_version=8.4.13
dictionary_table=fleet.mdm_android_configuration_profiles
dictionary_table_present=yes
dictionary_table_type=BASE TABLE
dictionary_table_engine=InnoDB
frm_file=/var/lib/mysql/data/fleet/mdm_android_configuration_profiles.frm
frm_file_present=yes
frm_orphan=yes
frm_orphan_reason=mysql_8_4_does_not_read_frm_files
ibd_file_present=yes
CHECK fleet_mysql_dictionary_table PASS
CHECK fleet_mysql_frm_orphan PASS
CHECK fleet_mysql_read_only PASS
CHECK fleet_mysql_frm_list_unchanged PASS
mutations=0
FLEET_MYSQL_FRM_ORPHAN_CHECK=PASS
```

`PASS` = la table existe dans le dictionnaire 8.4 et le `.frm` est orphelin. `FAIL` = le
diagnostic a tourné mais les faits ne sont pas ceux attendus (table absente du dictionnaire,
`.frm` absent). `BLOCKED` = l'environnement a empêché le diagnostic (client `mysql` absent,
datadir illisible, serveur injoignable, version autre que 8.4 : le raisonnement « 8.4 ne lit
pas les `.frm` » ne vaut que pour 8.4).

## Preuve

```bash
bash tests/harness/fleet-mysql-frm-orphan-check-test.sh
```

Le test construit une instance 8.4 représentative (client `mysql` simulé qui répond comme un
serveur 8.4.13, datadir 8.4 avec le `.ibd` de la table et le `.frm` hérité de 5.7) et vérifie
que le diagnostic y indique explicitement que la table existe et que le fichier est orphelin,
que les requêtes journalisées sont toutes des `SELECT`, que le `.frm` est toujours là après
l'exécution, que le mot de passe n'apparaît pas dans la sortie, et que le script ne contient
aucun verbe SQL ni commande shell de mutation.

## Reste à faire

1. Exécuter le diagnostic sur l'instance Fleet 8.4 de production (commande ci-dessus) et
   joindre la sortie : c'est la preuve `RUNTIME` du caractère orphelin.
2. Décider, dans un lot distinct, de la suppression du `.frm` (copie vérifiée avant toute
   suppression, puis conversion 8.4 → 9.7.4 du datadir).
