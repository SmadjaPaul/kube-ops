# polyfin-radio

Addon Eclipse (`contentType: music`, pistes) de Polyfin : radios du monde depuis l'annuaire ouvert [radio-browser.info](https://www.radio-browser.info/) (gratuit, sans clé, flux publiés par les radios elles-mêmes). Remplace la liste fixe de `integrations/polyfin-radio-eclipse` pour tout ce qui n'est pas Radio France.

- Source : `integrations/polyfin-radio-browser-eclipse/` (`server.mjs`, tests). `configmap.yaml` en est la copie générée : `python3 integrations/polyfin-radio-browser-eclipse/sync.py` ; les contrôles `radio-browser.checks.mjs` (joués par `integrations/polyfin-podcasts-eclipse/server.test.mjs`) doivent passer avant.
- Contenu en français et en anglais seulement (filtre de langue de l'annuaire). Rangées (chacune devient une bibliothèque Polyfin) : France (toutes les stations françaises, par popularité), anglophones, pop et rock, jazz et classique, électro et hip-hop, info et parole. Chaque rangée va jusqu'à 2000 stations par requête, servies par pages ; la recherche (nom, puis genre, 200 résultats) couvre le reste.
- Flux gardés : HTTPS, MP3 ou AAC, déclarés fonctionnels par l'annuaire. Pas de vignette : Polyfin n'a pas de sortie vers les hôtes d'images des radios. L'audio ne passe jamais par ce service.
- Accès : `https://polyfin-radio.smadja.dev/manifest.json` sur Gateway/internal seulement. Polyfin y arrive par `hostAliases` (comme les podcasts) ; aucune route publique.
- Mise en service (geste admin Polyfin, hors Git) : Contenu > Sources > Ajouter > addon Eclipse > `https://polyfin-radio.smadja.dev/manifest.json`, « Utilisé par » la famille ; activer les rangées voulues sous Contenu > Bibliothèques.
- NOT_TESTED : réponse réelle de l'annuaire (hôte bloqué depuis la session de rédaction), lecture d'un flux, limite des 20 bibliothèques (rangées activables à la main).
