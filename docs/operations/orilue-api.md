# API de lecture Orilue (PLT-1021, activation PLT-1179)

Statut : **activée dans Git le 31/12/2026** (go de Paul, données fictives seulement) : rôles, migrations `0001` à `0009`, client
Authentik et un pod. `RUNTIME` le 31/12/2026 : image tirée, base jointe, pod prêt (`app-orilue` `Synced` et `Healthy`).
`NOT_TESTED` : un jeton réel d'Authentik. Aucune donnée réelle avant la preuve d'isolation et l'accord de Paul.
La preuve d'isolation est le ticket PLT-1022.

Sources, dans le dépôt Orilue au commit `a061600` : `docs/architecture/api-image.md`, `settings.py` et `app.py` de
`src/orilue/entrypoints/api/`, `db/migrations/`, ADR 0011 et 0012.

## Réglages temporaires de la preuve (PLT-1207)

En place le temps de la preuve d'isolation, retirés le jour même par la PR de retrait, quel que soit le verdict :

- `apps-orilue-proof.yaml` : clients publics `orilue-proof-other` et `orilue-proof-agent`, réservés au groupe `test-users` ;
- règle de la portée `orilue.read` : variantes écrites en dur pour les jetons à refuser ;
- `ORILUE_OIDC_DELEGATED_PARTIES=orilue-proof-agent` ;
- `orilue-mcp` à `replicas: 0` : rien ne doit écrire pendant la preuve, et son image attend la `0013`.

Déroulé : dépôt Orilue, `docs/runbooks/isolation-proof-day.md`, commit `a061600dde9186dd5aa580a8ac8a6dfe8664a644` (Orilue#34).
Ordre : migrations `0012` et `0013`, puis `prepare`, `prove`, `teardown`. La base doit être vide : à jouer avant d'ouvrir un espace. Ni
`person_space.py open` ni `allow` entre `prepare` et `teardown` : `teardown` vide le schéma.

## Contenu

| Fichier | Rôle à l'activation |
|---|---|
| `kustomization.yaml` | Deployment, deux ExternalSecret (base, tirage de l'image) et politique réseau (namespace `orilue`) |
| `database/` | mot de passe du rôle `orilue_api` et accès à PostgreSQL (namespace `databases`) |
| `k8s/infrastructure/auth/authentik/extra/blueprints/apps-orilue-api.yaml` | client Authentik `orilue-api`, portée `orilue.read`, groupe `test-users` |

Le contrat `tests/harness/orilue-api-dormant-contract-test.sh` joue en CI. Il exige toujours une image épinglée par digest.
Sa variable `dormant` vaut 0 depuis l'activation ; à 1, il refuse tout import et tout replica. Il compare aussi les réglages de l'API et le
client Authentik.

## Réglages

| Argument Orilue | Variable lue par l'image | Valeur |
|---|---|---|
| `issuer` | `ORILUE_OIDC_ISSUER` | `https://auth.smadja.dev/application/o/orilue-api/` |
| `audience` | `ORILUE_OIDC_AUDIENCE` | `orilue-api` |
| `jwks_url` | `ORILUE_OIDC_JWKS_URL` | `https://auth.smadja.dev/application/o/orilue-api/jwks/` |
| `authorized_parties` (`azp`) | `ORILUE_OIDC_AUTHORIZED_PARTIES` | `orilue-api` |
| `read_scope` | `ORILUE_READ_SCOPE` | `orilue.read` |
| `delegated_parties` | `ORILUE_OIDC_DELEGATED_PARTIES` | absente, sauf pendant la preuve : tout jeton d'agent est refusé |
| `database_conninfo` (vide) | `PGHOST`, `PGDATABASE`, `PGUSER`, `PGSSLMODE` ; `PGPORT`, `PGPASSWORD` | Secret `orilue-api-db` |

Sauf `ORILUE_OIDC_DELEGATED_PARTIES`, `PGPORT` et `PGPASSWORD`, une variable absente ou vide arrête le processus (code 1).
Au démarrage, l'API se connecte à PostgreSQL et refuse un rôle qui a une autre appartenance que `orilue_runtime`.

`algorithms` (RS256) et `leeway_seconds` (0) gardent leur valeur par défaut. Le jeton d'accès dure 5 minutes,
sans refresh token. L'ADR 0011 accepte 10 minutes au plus.

**À confirmer dans PLT-1022, en premier** : le code source actuel d'Authentik ajoute `azp` au jeton d'accès, avec
l'identifiant du client (`IDToken.to_access_token`, lu pendant la relecture de la PR). Sa documentation n'en parle pas,
et la version installée n'est pas vérifiée. Si `azp` manque, l'API refuse chaque jeton (401).

## Routes

Trois routes `GET`, sans paramètre, avec le même jeton et les mêmes lignes visibles (ADR 0012) :

- `/v1/private-records` : JSON, 100 enregistrements au plus par propriétaire, 1000 et 20 Mio au plus par page ;
- `/v1/private-records/export` : la même page en CSV ;
- `/v1/private-records/summary` : nombre, date la plus ancienne et la plus récente.

Il n'y a pas de route de santé : les sondes testent le port 8080.

## Accès au registre

Le paquet `ghcr.io/smadjapaul/orilue-api` refuse la lecture anonyme (vérifié le 22/12/2026). L'ExternalSecret `orilue-api-ghcr-pull`
reprend le modèle de `factory-review` et d'`optio` : clé Doppler existante `APP_FACTORY_ARC_GHCR_READ_TOKEN`, aucun secret à créer.
L'image a été tirée le 31/12/2026. Si un pod reste en `ImagePullBackOff`, Paul contrôle que ce jeton a
`read:packages` et que son compte lit le paquet.

## Pourquoi un service permanent, et son coût

PLT-821 refuse un service permanent sans raison. La raison ici : PostgreSQL filtre les lignes selon un
identifiant que toute session du rôle `orilue_runtime` peut choisir. Il faut donc un processus qui valide le
jeton avant la base. Un CronJob ne répond pas à une requête, et l'ADR 0011 écarte la validation dans
PostgreSQL ou dans la passerelle.

- Avant l'activation : 0 pod, 0 Mio.
- Après : un pod, 96 Mio demandés, 512 Mio au plus, 10m CPU demandés. Orilue mesure environ 50 Mio à l'import et
  un pic de 290 Mio pour une requête extrême (ADR 0012). Le nombre de requêtes simultanées n'est pas limité. Aucun volume, aucune sauvegarde de plus.
- Si PLT-1022 échoue ou si aucun client n'arrive : revenir à zéro replica.

## Activation (faite dans PLT-1179)

Cette section sert aussi à refaire l'activation. La séquence SQL des étapes 2 et 3 a passé le 31/12/2026 sur un PostgreSQL 18.4 local
jetable, sans données : neuf migrations, cinq tables à `orilue_owner`, `orilue` et `orilue_api` gardent `CONNECT`.

Le pipeline existant utilise les schémas `fdw`, `landing` et `mart` de la même base ; les migrations créent le schéma `orilue`. Aucun nom commun.

### 1. Première PR : rôles et réseau (faite dans PLT-1179)

1. Mettre `dormant=0` dans le contrat : c'est la levée visible du verrou. Garder `replicas: 0`.
2. Ajouter `../../../optional/orilue-api/database` à `k8s/infrastructure/database/pg-shared-homelab/kustomization.yaml`.
3. Ajouter `pg-orilue--api` aux `resourceNames` de `eso-k8s-reader-rbac.yaml`, même dossier.
4. Ajouter à `cluster.yaml` les rôles `orilue_owner`, `orilue_runtime` et `orilue_ingestion` (`login: false`), puis `orilue_api`
   (`login: true`, `passwordSecret: {name: pg-orilue--api}`), tous sans `superuser`, `createdb` ni `createrole`, et sans `inRoles` :
   la migration `0001` refuse un membre de `orilue_runtime`. La `0006` exige `orilue_ingestion`, même sans ingestion.
5. Ajouter `orilue-api` à la liste `app.kubernetes.io/name` exclue par `clusterwide-dns-kubeapi`
   (`k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml`). Les politiques Cilium s'additionnent :
   sans cette exclusion, l'API garde le DNS ouvert à tout nom. Le contrat la refuse.

### 2. Migrations `0001` à `0009` (passées le 31/12/2026)

Un administrateur les passe après la synchronisation de la première PR, dans une session superuser de l'instance, sur la base `orilue`.

1. Créer l'identité de migration en SQL, **hors** de `managed.roles` : CNPG retire à un rôle qu'il gère toute appartenance absente
   de `inRoles`, et `inRoles` ne règle pas `SET` ni `INHERIT`.

   ```sql
   CREATE ROLE orilue_migration NOLOGIN;
   GRANT orilue_owner TO orilue_migration WITH ADMIN FALSE, SET TRUE, INHERIT FALSE;
   GRANT CONNECT, CREATE ON DATABASE orilue TO orilue_migration;
   ```

2. Dans une même session `psql` avec `ON_ERROR_STOP=1`, exécuter `SET SESSION AUTHORIZATION orilue_migration`, puis les neuf fichiers de
   `db/migrations/`, une seule fois et dans l'ordre. Prendre les fichiers au commit qui sert de tag à l'image. Chaque fichier est une
   transaction : après une erreur, corriger la cause et reprendre au fichier qui a échoué, avec le même `SET`.
   Les passer toutes avant de démarrer l'API : l'image lit la colonne `exported_bytes` de la `0009`. La `0009` réécrit la table
   `private_record` et échoue si une ligne stockée dépasse la limite de taille.
3. Revenir au superuser, puis ouvrir la base au rôle de service, car `PUBLIC` a perdu ce droit. Sans le `RESET`, le `GRANT` n'a
   aucun effet : `psql` affiche un simple avertissement et rend le code 0. La requête de contrôle doit donner `t`.

   ```sql
   RESET SESSION AUTHORIZATION;
   GRANT CONNECT ON DATABASE orilue TO orilue_api;
   SELECT has_database_privilege('orilue_api', 'orilue', 'CONNECT');
   ```

4. Toujours en superuser, retirer l'identité de migration : `REVOKE CONNECT, CREATE ON DATABASE orilue FROM orilue_migration`, puis `DROP ROLE orilue_migration`.
   Les tables appartiennent à `orilue_owner` et restent.

### Migrations `0010` et `0011` (PLT-1185, passées le 02/01/2027)

Elles ajoutent la table des directions et les droits de deux rôles sans connexion. `cluster.yaml` déclare ces rôles et leurs deux comptes,
`orilue_mcp_reader` et `orilue_mcp_writer`. Le script donne `CONNECT` à ces deux comptes. Seul le serveur `orilue-mcp` lit leurs mots de passe. Aucun pod ne redémarre. Elles ne passent pas par un Job : comme pour les neuf premières, un administrateur les lance.

`scripts/orilue-sql-0011.sh` écrit le SQL : contrôle du serveur et de la `0009`, identité `orilue_migration` recréée, fichiers du commit de
l'image, identité retirée, contrôle final. Depuis le clone homelab-infra, après la synchronisation des quatre rôles :

```bash
set -euo pipefail
sql="$(bash <kube-ops>/scripts/orilue-sql-0011.sh passer <Orilue>)"
just kubectl -n databases exec -i svc/pg-shared-homelab-rw -c postgres -- \
  psql -U postgres -d orilue -X -v ON_ERROR_STOP=1 -qAt -f - <<<"$sql"
```

Attendu : `ORILUE_SQL_0011=PASS passer`. Après une erreur, corriger et relancer la même commande : une migration déjà passée est sautée.
Retour arrière : mettre `orilue-mcp` à `replicas: 0` dans Git,
puis la même commande avec `retirer`. Si une direction
ou une délégation d'écriture existe, il retire la `0011`, s'arrête avant la `0010` et ne perd aucune ligne ; `passer` remet la `0011`.

Joué le 01/01/2027 sur PostgreSQL 18.7 local : aller, retour (schéma de la `0009` retrouvé), reprise après une erreur. L'API démarre avec
l'image `f54a3b6` ou `81596a5`, avant et après. Sur la base réelle, la
preuve d'isolation qui les exige a passé le 02/01/2027 ; la refaire après toute nouvelle migration.

### Migrations `0012` et `0013` (PLT-1207)

La `0012` admet les mesures déclarées (une contrainte, aucun droit). La `0013` ajoute `orilue.open_agent_space` et la table vide
`agent_opening` : un droit change, donc la preuve d'isolation se refait. Tant que la table est vide, rien ne s'ouvre seul (ADR 0017 d'Orilue).

`scripts/orilue-sql-0013.sh` suit le modèle ci-dessus et exige la `0011`. Depuis le clone homelab-infra :

```bash
set -euo pipefail
sql="$(bash <kube-ops>/scripts/orilue-sql-0013.sh passer <Orilue>)"
just kubectl -n databases exec -i svc/pg-shared-homelab-rw -c postgres -- \
  psql -U postgres -d orilue -X -v ON_ERROR_STOP=1 -qAt -f - <<<"$sql"
```

Attendu : `ORILUE_SQL_0013=PASS passer`. Après une erreur, relancer la même commande : une migration déjà passée est sautée.

Retour arrière : `orilue-mcp` à `replicas: 0` dans Git, puis la même commande avec `retirer`. Les espaces ouverts restent. **Dès qu'une
personne a déclaré une mesure**, le retour de la `0012` est refusé, sans perte, et l'ancienne image ne lit plus le cap de cette personne :
corriger alors vers l'avant.

Joué le 02/01/2027 sur PostgreSQL 18.7 local (STATIC) : aller, seconde fois, retour (schéma de la `0011` retrouvé), reprise après une erreur
entre les deux. Le code `a061600` et `f1f3f4f9` démarre avec et sans la `0013`, pour l'API et pour le serveur des outils. Sur la base
réelle : `NOT_TESTED`.

### 3. Seconde PR : client et API (faite dans PLT-1179)

1. Ajouter `inRoles: [orilue_runtime]` à `orilue_api` dans `cluster.yaml`. Sans cette appartenance, l'API refuse de démarrer.
2. Déplacer le blueprint vers `k8s/infrastructure/auth/authentik/extra/blueprints/apps-orilue-api.yaml`, l'ajouter à
   `extra/kustomization.yml`, et ajouter ses deux objets à `authentik-objects.inventory.tsv` : l'application `orilue-api` et le
   provider `k8s.smadja.dev/platform/orilue-api`.
3. Ajouter `../../../optional/orilue-api` à `k8s/applications/platform/orilue/kustomization.yaml` et
   `extraPaths: [k8s/optional/orilue-api]` à `argocd-app.yaml`, même dossier.
4. Mettre `replicas: 1`.
5. Mettre à jour la raison d'observabilité dans `app-test.yaml` : elle dit « aucun service servi ».

Il n'y a ni Service ni route. PLT-1022 joint le pod par `port-forward`.

## Retour arrière

- Après l'étape 1 seule : revert de la PR. Argo CD retire `Password`, `ExternalSecret` et la politique réseau. Les quatre rôles restent, dont
  `orilue_api` avec son mot de passe, ainsi que le Secret `pg-orilue--api` (`Orphan`). Pour tout retirer, avant les migrations : passer les
  quatre rôles à `ensure: absent`, puis supprimer le Secret à la main.
- Après, arrêt immédiat : `replicas: 0`, fusionné dans Git. Argo CD supprime le pod.
- Après, image fautive : remettre dans Git la référence précédente, digest compris (`81596a5` avant `a061600`).
- Migrations `0010` à `0013` : voir plus haut. `0001` à `0009` : aucun script de retour. Les laisser en place : sans pod, rien ne les utilise. L'ADR 0012 décrit le retrait des
  objets des `0007` à `0009`.
- Après, retrait complet :
  1. Retirer l'import de l'API. Argo CD supprime le Deployment, l'ExternalSecret et la politique réseau.
  2. Déclarer l'application et le provider `state: absent` dans `apps-retired.yaml`. Retirer le blueprint ne suffit pas.
  3. Révoquer `CONNECT` au rôle `orilue_api` (sinon PostgreSQL refuse de le supprimer), le mettre à `ensure: absent`, puis retirer l'import de `database/`. Le Secret `pg-orilue--api` reste
     (`Orphan`) : le supprimer à la main.
- Couper une seule personne : supprimer sa ligne `external_identity`. L'effet est immédiat à la requête suivante.
- Les données ne sont jamais supprimées : l'API lit seulement.
