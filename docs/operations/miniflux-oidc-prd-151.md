# PRD-151 — geste propriétaire Miniflux OIDC

## Préconditions

1. La PR est mergée après revue de Paul. `mise run check` doit être vert.
2. Aucun secret n'est à créer dans Doppler (D-2026-11-20-04) : le secret client naît dans le cluster. Argo a réconcilié la source `oidc-miniflux` (ExternalSecret + générateur `Password`, namespace `auth`) et la copie `miniflux-oidc` (namespace `miniflux`, store `k8s-auth`). Les deux sont `SecretSynced`. Vérifier uniquement les états et les noms, jamais les données des Secrets. L'identifiant client `miniflux` est un littéral Git.

## Activation par Git

Le blueprint `k8s/infrastructure/auth/authentik/extra/blueprints/apps-miniflux.yaml` est dans la ConfigMap active `authentik-blueprints` (`extra/kustomization.yml`, `configMapGenerator`), comme les autres applications. Aucune instance n'est créée à la main dans l'interface (ni création d'instance ni bouton ▶ de Personnalisation → Plans) : Git reste la seule référence. Le label `blueprints.goauthentik.io/instantiate: "false"` a été retiré du blueprint, car il aurait empêché Authentik de l'instancier depuis le fichier monté.

Chemin : merge par Paul, sync Argo de l'application Authentik, nouveau hash de la ConfigMap, redémarrage du worker par Reloader (annotation `configmap.reloader.stakater.com/auto`), puis découverte et application du blueprint par le worker. Le worker reçoit `MINIFLUX_OIDC_CLIENT_SECRET` par `envFrom` du Secret `oidc-miniflux` (`optional: true`, voir `values.yaml`) ; Reloader surveille ce Secret. Si la variable est vide au moment de l'application (Secret créé après le démarrage du worker), l'instance échoue : redémarrage borné du worker, sans lire l'environnement ni les données des Secrets.

Contrôles de cohérence avec le Deployment Miniflux : redirect URI stricte `https://actualites.smadja.dev/oauth2/oidc/callback`, `client_id` littéral `miniflux`, endpoint de découverte `https://auth.smadja.dev/application/o/miniflux/` (slug `miniflux`), claim `groups`, administrateur `authentik-admins`, accès aux groupes `family` et `authentik-admins`.

## Vérification après activation

1. Statut de l'instance **Apps - Miniflux** (Personnalisation → Plans, lecture seule) : « Réussi ». Applications / Providers : `miniflux` présent avec le callback strict et les liaisons `family` et `authentik-admins`.
2. `curl -s -o /dev/null -w '%{http_code}\n' https://auth.smadja.dev/application/o/miniflux/.well-known/openid-configuration` renvoie 200 (et `/application/o/miniflux/` répond côté Authentik).
3. Si l'instance est en échec ou le worker n'a pas redémarré : redémarrage borné du worker (opérateur), puis nouveau contrôle. Aucune correction par clic dans l'interface.

Ensuite, exécuter `just app-test miniflux miniflux --phase runtime` depuis un poste sur le réseau privé. Qualifier séparément :

- le retour OIDC vers `https://actualites.smadja.dev/oauth2/oidc/callback` et une session Miniflux authentifiée pour un membre de `family` ;
- le refus d'une identité hors des groupes autorisés ;
- le rôle administrateur uniquement pour `authentik-admins` ;
- l'ajout d'un flux de test, son rafraîchissement et la lecture d'un article dans l'interface RSS.

Sans ce parcours navigateur réel, le login et le parcours RSS restent `NOT_TESTED`, même si le backend et le DNS répondent.
