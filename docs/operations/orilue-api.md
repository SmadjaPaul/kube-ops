# API de lecture Orilue : préparée, dormante (PLT-1021)

Statut : **DORMANT**. Aucune racine Argo CD n'importe `k8s/optional/orilue-api`. Le Deployment porte
zéro replica. Aucune image de l'API n'est publiée. La preuve d'isolation est le ticket PLT-1022.

Source des réglages : `create_app` et `OidcSettings` du dépôt Orilue, son ADR 0011 et son contrat OIDC
(commit `f069b90`).

## Contenu

| Fichier | Rôle à l'activation |
|---|---|
| `kustomization.yaml` | Deployment, ExternalSecret et politique réseau (namespace `orilue`) |
| `database/` | mot de passe du rôle `orilue_api` et accès à PostgreSQL (namespace `databases`) |
| `authentik-blueprint.staged.yaml` | client Authentik `orilue-api`, portée `orilue.read`, groupe `test-users` |

Le contrat `tests/harness/orilue-api-dormant-contract-test.sh` joue en CI. Il refuse un import ou un
replica tant que l'image n'a pas de digest. Il compare aussi les réglages de l'API et le client Authentik.

## Réglages

| Argument Orilue | Variable proposée | Valeur |
|---|---|---|
| `issuer` | `ORILUE_OIDC_ISSUER` | `https://auth.smadja.dev/application/o/orilue-api/` |
| `audience` | `ORILUE_OIDC_AUDIENCE` | `orilue-api` |
| `jwks_url` | `ORILUE_OIDC_JWKS_URL` | `https://auth.smadja.dev/application/o/orilue-api/jwks/` |
| `authorized_parties` (`azp`) | `ORILUE_OIDC_AUTHORIZED_PARTIES` | `orilue-api` |
| `read_scope` | `ORILUE_READ_SCOPE` | `orilue.read` |
| `database_conninfo` | variables `PG*` de libpq | Secret `orilue-api-db` |

`algorithms` (RS256) et `leeway_seconds` (0) gardent leur valeur par défaut. Le jeton d'accès dure 5 minutes,
sans refresh token. L'ADR 0011 accepte 10 minutes au plus.

**À confirmer dans PLT-1022, en premier** : le code source actuel d'Authentik ajoute `azp` au jeton d'accès, avec
l'identifiant du client (`IDToken.to_access_token`, lu pendant la relecture de la PR). Sa documentation n'en parle pas,
et la version installée n'est pas vérifiée. Si `azp` manque, l'API refuse chaque jeton (401).

## Pourquoi un service permanent, et son coût

PLT-821 refuse un service permanent sans raison. La raison ici : PostgreSQL filtre les lignes selon un
identifiant que toute session du rôle `orilue_runtime` peut choisir. Il faut donc un processus qui valide le
jeton avant la base. Un CronJob ne répond pas à une requête, et l'ADR 0011 écarte la validation dans
PostgreSQL ou dans la passerelle.

- Avant l'activation : 0 pod, 0 Mio.
- Après : un pod, 96 Mio demandés, 256 Mio au plus, 10m CPU demandés. Orilue mesure environ 50 Mio à l'import ;
  la charge n'est pas mesurée. Aucun volume, aucune sauvegarde de plus.
- Si PLT-1022 échoue ou si aucun client n'arrive : revenir à zéro replica.

## Ce qui manque avant l'activation

Dans Orilue :

1. un point d'entrée qui lit les variables ci-dessus et appelle `create_app` ;
2. un serveur ASGI épinglé dans les dépendances (aucun aujourd'hui), à l'écoute sur le port 8080, sans journal
   d'accès avec la query string (ADR 0011) ;
3. un Dockerfile : utilisateur non root numérique, racine en lecture seule, certificats racine publics ;
4. une publication `ghcr.io/smadjapaul/orilue-api`, `linux/amd64`, que le cluster peut tirer. Si le paquet est privé, ajouter
   un `imagePullSecret`.

Dans la base `orilue`, non préparé ici :

1. une identité de migration dédiée, membre de `orilue_owner` avec `SET TRUE, INHERIT FALSE`. Le champ
   `inRoles` de CNPG ne règle pas ces options ;
2. les migrations `0001` à `0005`, dans l'ordre ;
3. `GRANT CONNECT ON DATABASE orilue TO orilue_api`, car `PUBLIC` a perdu ce droit.

## Activation (décision de Paul)

Première PR, base de données :

1. Ajouter `../../../optional/orilue-api/database` à `k8s/infrastructure/database/pg-shared-homelab/kustomization.yaml`.
2. Ajouter `pg-orilue--api` aux `resourceNames` de `eso-k8s-reader-rbac.yaml`, même dossier.
3. Ajouter à `cluster.yaml` les rôles `orilue_owner` et `orilue_runtime` (`login: false`), puis `orilue_api` (`login: true`,
   `passwordSecret: {name: pg-orilue--api}`), tous sans `superuser`, `createdb` ni `createrole`.
4. Passer les migrations.
5. Ajouter ensuite `inRoles: [orilue_runtime]` à `orilue_api`. La migration `0001` refuse cette appartenance si elle existe déjà.

6. Ajouter `orilue-api` à la liste `app.kubernetes.io/name` exclue par `clusterwide-dns-kubeapi`
   (`k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml`). Les politiques Cilium s'additionnent :
   sans cette exclusion, l'API garde le DNS ouvert à tout nom. Le contrat la refuse.

Le contrat traite l'étape 1 comme un import : l'image doit donc déjà avoir son digest dans `deployment.yaml`.

Seconde PR, client et API :

1. Déplacer le blueprint vers `k8s/infrastructure/auth/authentik/extra/blueprints/apps-orilue-api.yaml`, l'ajouter à
   `extra/kustomization.yml`, et ajouter ses deux objets à `authentik-objects.inventory.tsv` : l'application `orilue-api` et le
   provider `k8s.smadja.dev/platform/orilue-api`.
2. Ajouter `../../../optional/orilue-api` à `k8s/applications/platform/orilue/kustomization.yaml` et
   `extraPaths: [k8s/optional/orilue-api]` à `argocd-app.yaml`, même dossier.
3. Mettre `replicas: 1`.
4. Mettre à jour la raison d'observabilité dans `app-test.yaml` : elle dit « aucun service servi ».

Il n'y a ni Service ni route. PLT-1022 joint le pod par `port-forward`.

## Retour arrière

- Avant l'activation : revert de la PR. Aucun objet du cluster ne change.
- Après, arrêt immédiat : `replicas: 0`, fusionné dans Git. Argo CD supprime le pod.
- Après, retrait complet :
  1. Retirer l'import de l'API. Argo CD supprime le Deployment, l'ExternalSecret et la politique réseau.
  2. Déclarer l'application et le provider `state: absent` dans `apps-retired.yaml`. Retirer le blueprint ne suffit pas.
  3. Révoquer `CONNECT` au rôle `orilue_api`, le mettre à `ensure: absent`, puis retirer l'import de `database/`. Le Secret `pg-orilue--api` reste
     (`Orphan`) : le supprimer à la main.
- Couper une seule personne : supprimer sa ligne `external_identity`. L'effet est immédiat à la requête suivante.
- Les données ne sont jamais supprimées : l'API lit seulement.
