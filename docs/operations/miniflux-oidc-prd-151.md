# PRD-151 — geste propriétaire Miniflux OIDC

## Préconditions

1. La PR de blueprint est mergée après revue de Paul. `just check` doit être vert.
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

Ouvrir [Authentik](https://auth.smadja.dev/if/admin/), aller à **Personnalisation → Plans**, créer manuellement une instance depuis **Apps - Miniflux**, puis appliquer cette instance. Le blueprint porte `instantiate: false` pour que sa découverte ne crée pas automatiquement le client. Vérifier ensuite dans Applications / Providers le client, le callback strict `https://rss.smadja.dev/oauth2/oidc/callback` et les liaisons de groupes `family` et `authentik-admins`.

## Vérification après activation

Exécuter `just app-test miniflux miniflux --phase runtime` depuis un poste sur le réseau privé. Qualifier séparément :

- le retour OIDC vers `https://rss.smadja.dev/oauth2/oidc/callback` et une session Miniflux authentifiée pour un membre de `family` ;
- le refus d'une identité hors des groupes autorisés ;
- le rôle administrateur uniquement pour `authentik-admins` ;
- l'ajout d'un flux de test, son rafraîchissement et la lecture d'un article dans l'interface RSS.

Sans ce parcours navigateur réel, le login et le parcours RSS restent `NOT_TESTED`, même si le backend et le DNS répondent.
