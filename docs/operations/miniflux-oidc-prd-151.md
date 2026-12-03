# PRD-151 — geste propriétaire Miniflux OIDC

## Préconditions

1. Vérifier/provisionner les deux clés Doppler de l'étape propriétaire si nécessaire, de préférence avant le merge pour que le premier rollout puisse les recevoir. La PR de blueprint est mergée après revue de Paul. `just check` doit être vert.
2. Argo a réconcilié l'ExternalSecret `authentik-blueprint-miniflux` dans `auth` et le secret `miniflux-oidc` dans `miniflux`. Vérifier uniquement les états et les noms, jamais les données des Secrets.
3. Les deux entrées Doppler sont dans `cluster/prd` et portent le même client :
   `APP_MINIFLUX_OIDC_CLIENT_ID` (`miniflux`) et `APP_MINIFLUX_OIDC_CLIENT_SECRET`.

## Geste réservé à Paul

Avec son identité Doppler autorisée, vérifier d'abord les noms sans lire les valeurs :

```bash
bash scripts/doppler-safe.sh has APP_MINIFLUX_OIDC_CLIENT_ID -p cluster -c prd
bash scripts/doppler-safe.sh has APP_MINIFLUX_OIDC_CLIENT_SECRET -p cluster -c prd
```

Si une clé manque, créer le client secret dans le gestionnaire de secrets propriétaire, puis écrire les deux valeurs par le canal sûr Doppler. L'identifiant doit être `miniflux`; ne jamais passer une valeur dans un argument, une PR, un commentaire ou une sortie de terminal. Ne pas appliquer de blueprint avant que les deux ExternalSecrets soient `SecretSynced`.

Une fois les deux ExternalSecrets synchronisés, vérifier le rollout du worker Authentik et de Miniflux : les variables issues de SecretRef ne sont pas injectées rétroactivement dans un pod déjà démarré. Le worker référence explicitement le Secret Miniflux dans son annotation Reloader ; Miniflux référence déjà son propre secret. Si Reloader n'a pas déclenché de rollout, demander à l'opérateur le redémarrage borné des Deployments concernés et attendre leur disponibilité. Ne pas lire l'environnement des conteneurs ni les données des Secrets.

Ouvrir [Authentik](https://auth.smadja.dev/if/admin/), aller à **Personnalisation → Plans**, puis créer une instance nommée **Apps - Miniflux** avec la source **Internal / Interne**. Copier le YAML exact de `k8s/infrastructure/auth/authentik/extra/blueprints/apps-miniflux.yaml` depuis le commit mergé, sans remplacer les tags `!Env` par des valeurs. Le fichier est volontairement absent de la ConfigMap active : il ne figure pas dans la liste des chemins locaux. Utiliser une instance désactivée pendant la préparation si l'interface le permet, vérifier qu'aucune instance homonyme n'existe, puis l'activer et l'appliquer explicitement lorsque les préconditions sont satisfaites. La [documentation Authentik](https://docs.goauthentik.io/customize/blueprints/working_with_blueprints/) décrit la source Internal ; si la version installée ne la propose pas, arrêter et qualifier le mécanisme de création d'une instance à contenu interne via l'API authentifiée avant toute écriture. Vérifier ensuite le statut de l'instance, Applications / Providers, le callback strict `https://rss.smadja.dev/oauth2/oidc/callback` et les liaisons de groupes `family` et `authentik-admins`. La copie interne est un geste propriétaire : Git reste la référence du YAML, et une modification ultérieure doit être réconciliée explicitement.

## Vérification après activation

Exécuter `just app-test miniflux miniflux --phase runtime` depuis un poste sur le réseau privé. Qualifier séparément :

- le retour OIDC vers `https://rss.smadja.dev/oauth2/oidc/callback` et une session Miniflux authentifiée pour un membre de `family` ;
- le refus d'une identité hors des groupes autorisés ;
- le rôle administrateur uniquement pour `authentik-admins` ;
- l'ajout d'un flux de test, son rafraîchissement et la lecture d'un article dans l'interface RSS.

Sans ce parcours navigateur réel, le login et le parcours RSS restent `NOT_TESTED`, même si le backend et le DNS répondent.
