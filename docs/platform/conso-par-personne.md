# Consommation par personne

PLT-1121. Stockage et jetons d'IA, par compte et par mois, dans le tableau Grafana « Consommation par personne ».
Version 1 : Immich (stockage) et Rakazo (jetons).

```text
tables de l'application ──> conso.releve() ──> exportateur CNPG ──> Prometheus ──> tableau Grafana
   (jamais exposées)        mois, identifiant,   05:00-05:10 UTC,     10 jours      lit le dernier relevé
                            total                une fois par jour
```

## Choix

- **Aucun service, aucun secret.** L'exportateur de chaque base existe déjà. Un Job, avec le compte propriétaire de la
  base, pose la fonction `conso.releve()`. L'exportateur ne peut qu'appeler cette fonction : il ne lit aucune table.
- **L'historique reste dans la base de l'application**, sauvegardée avec elle. Chaque relevé rend les 14 derniers mois, mois
  courant compris. La rétention de Prometheus (10 jours) et de Grafana Cloud (14 jours, offre gratuite) ne compte donc pas.
- **Autres pistes écartées.** Un flux Loki gardé 13 mois demande un CronJob et un accès de plus, n'est pas sauvegardé, et
  une requête Loki est limitée à 30 jours par défaut. Une table mensuelle demande un CronJob et un accès aux deux bases.

## Ce que disent les chiffres

| Mesure | Définition | Limite |
|---|---|---|
| Stockage Immich | Originaux encore présents, ajoutés avant la fin du mois. Mois courant : même calcul que les statistiques serveur d'Immich | Une suppression baisse aussi les mois passés. Sans miniatures, corbeille ni bibliothèque externe |
| Jetons Rakazo | `entree` (écriture de cache comprise), `sortie`, `cache` (relecture) | Un appel dont le fournisseur ne donne pas les jetons compte pour 0 |

Non mesurable aujourd'hui, jamais estimé : Fichiers, Karakeep, Textes partagés, et l'IA qui passe par une clé commune.
La règle de partage du coût n'est pas choisie : le tableau n'affiche aucun montant.

## Identifiant

C'est un **pseudonyme**, pas un anonymat : avec la liste, ou en recoupant les volumes, on retrouve la personne. Les métriques
restent donc des données personnelles, lues par l'administration seulement, et ne partent pas vers Grafana Cloud.

`c-…` : compte relié à Authentik, le même dans les deux applications. `l-…` : compte local d'une application. Aucun nom, e-mail
ni `sub` n'est dans Git ou dans les métriques. Pour savoir qui est `c-…`, un administrateur lit l'`uid` du compte dans
Authentik et calcule l'empreinte, puis garde la liste hors de Git et de Grafana :

```bash
printf '["https://auth.smadja.dev/application/o/rakazo/","%s"]' "$uid" | shasum -a 256 | cut -c1-12
```

Cet identifiant diffère de `p-…` ([accès IA par personne](acces-ia-par-personne.md)) : Rakazo ne garde que cette empreinte.

## Ajouter une source

Exposer dans Prometheus une métrique dont le nom finit par `conso_stockage_octets{app,personne,mois}` ou
`conso_ia_jetons{app,personne,mois,type}`. Le tableau l'additionne sans changement. Pour une base CNPG, copier `conso.yaml` d'Immich.

Contrôle : `bash tests/harness/conso-par-personne-test.sh` (vrai SQL, PostgreSQL jetable, deux comptes fictifs).

## Retour arrière

1. Revert de la PR. Argo CD retire les requêtes, l'alerte et le tableau, mais ni la fonction, qui est dans les bases, ni les
   deux Jobs : ce sont des hooks, qu'il n'élague pas. Les supprimer à la main : Job `immich-conso-releve` (namespace `immich`)
   et Job `rakazo-conso-releve` (namespace `databases`).
2. Dans chaque base (`immich`, `rakazo`), avec le compte propriétaire, retirer les droits et le schéma. Aucune donnée n'y est
   rangée :

```sql
REVOKE EXECUTE ON FUNCTION conso.releve() FROM cnpg_metrics_exporter;
REVOKE USAGE ON SCHEMA conso FROM cnpg_metrics_exporter;
DROP SCHEMA conso CASCADE;
-- Base rakazo seulement :
REVOKE CONNECT ON DATABASE rakazo FROM cnpg_metrics_exporter;
```

Les points déjà relevés s'effacent de Prometheus en 10 jours.
