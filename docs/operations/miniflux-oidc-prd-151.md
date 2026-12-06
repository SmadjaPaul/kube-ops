# PRD-151 — geste propriétaire Miniflux OIDC

## Préconditions

1. La PR est mergée après revue de Paul. `just check` doit être vert.
2. Aucun secret n'est à créer dans Doppler (D-2026-11-20-04) : le secret client naît dans le cluster. Argo a réconcilié la source `oidc-miniflux` (ExternalSecret + générateur `Password`, namespace `auth`) et la copie `miniflux-oidc` (namespace `miniflux`, store `k8s-auth`). Les deux sont `SecretSynced`. Vérifier uniquement les états et les noms, jamais les données des Secrets. L'identifiant client `miniflux` est un littéral Git.

## Geste réservé à Paul

Une fois les deux ExternalSecrets synchronisés, vérifier le rollout du worker Authentik et de Miniflux : les variables issues de SecretRef ne sont pas injectées rétroactivement dans un pod déjà démarré. Le worker référence explicitement le Secret `oidc-miniflux` dans son annotation Reloader (Reloader ignore la création d'un Secret : redémarrage borné du worker si la variable reste vide) ; Miniflux référence déjà son propre secret. Si Reloader n'a pas déclenché de rollout, demander à l'opérateur le redémarrage borné des Deployments concernés et attendre leur disponibilité. Ne pas lire l'environnement des conteneurs ni les données des Secrets.

Ouvrir [Authentik](https://auth.smadja.dev/if/admin/), aller à **Personnalisation → Plans**, puis créer une instance nommée **Apps - Miniflux** avec la source **Internal / Interne**. Copier le YAML exact de `k8s/infrastructure/auth/authentik/extra/blueprints/apps-miniflux.yaml` depuis le commit mergé, sans remplacer les tags `!Env` par des valeurs. Le fichier est volontairement absent de la ConfigMap active : il ne figure pas dans la liste des chemins locaux. Utiliser une instance désactivée pendant la préparation si l'interface le permet, vérifier qu'aucune instance homonyme n'existe, puis l'activer et l'appliquer explicitement lorsque les préconditions sont satisfaites. La [documentation Authentik](https://docs.goauthentik.io/customize/blueprints/working_with_blueprints/) décrit la source Internal ; si la version installée ne la propose pas, arrêter et qualifier le mécanisme de création d'une instance à contenu interne via l'API authentifiée avant toute écriture. Vérifier ensuite le statut de l'instance, Applications / Providers, le callback strict `https://rss.smadja.dev/oauth2/oidc/callback` et les liaisons de groupes `family` et `authentik-admins`. La copie interne est un geste propriétaire : Git reste la référence du YAML, et une modification ultérieure doit être réconciliée explicitement.

## Vérification après activation

Exécuter `just app-test miniflux miniflux --phase runtime` depuis un poste sur le réseau privé. Qualifier séparément :

- le retour OIDC vers `https://rss.smadja.dev/oauth2/oidc/callback` et une session Miniflux authentifiée pour un membre de `family` ;
- le refus d'une identité hors des groupes autorisés ;
- le rôle administrateur uniquement pour `authentik-admins` ;
- l'ajout d'un flux de test, son rafraîchissement et la lecture d'un article dans l'interface RSS.

Sans ce parcours navigateur réel, le login et le parcours RSS restent `NOT_TESTED`, même si le backend et le DNS répondent.
