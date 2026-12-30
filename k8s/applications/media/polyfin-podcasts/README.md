# polyfin-podcasts

Addon Eclipse (`contentType: podcast`) de Polyfin : catalogue « Mes podcasts » (liste `shows.json`), recherche Apple Podcasts, audio direct depuis l'hébergeur de chaque émission.

- Source : `integrations/polyfin-podcasts-eclipse/` (`server.mjs`, `shows.json`, tests). `configmap.yaml` en est la copie générée : `python3 integrations/polyfin-podcasts-eclipse/sync.py` ; le test `server.test.mjs` échoue si elle diverge.
- Accès : `https://podcasts.smadja.dev/manifest.json` sur Gateway/internal seulement. Polyfin y arrive par `hostAliases` (comme AIOStreams) ; aucune route publique.
- Ajouter une émission suivie : une ligne dans `shows.json` (flux RSS), puis `sync.py`. Toute autre émission se trouve par la recherche.
- Mise en service (geste admin Polyfin, hors Git) : Paramètres > Sources Eclipse > ajouter `https://podcasts.smadja.dev/manifest.json`.
- Limite : Polyfin ne garde pas la reprise d'un épisode (pas de fork).
