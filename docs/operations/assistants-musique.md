# Module musique (Polyfin) : playlists de l'assistant

**Conclusion.** Le module `/musique/mcp` laisse l'assistant de chaque personne lire sa bibliothèque de musique et gérer ses playlists dans Polyfin : créer une playlist, y ajouter des titres, la renommer. Aucune suppression, aucun retrait de titre, aucun partage. Niveau de preuve : `STATIC` et essai local de la passerelle contre un faux serveur (`NOT_TESTED` sur Polyfin réel). Modèle : [assistants-modele-acces.md](assistants-modele-acces.md) ; liste des modules : [assistants-modules.md](assistants-modules.md).

## Pourquoi l'API Subsonic et pas l'API Jellyfin

| Voie | Jeton | Verdict |
|---|---|---|
| Clé d'API Polyfin | créée par un administrateur, **droits d'administrateur** | refusée : trop large |
| Jeton d'appareil (Quick Connect) | accès complet au compte, comme les Recommandations | refusé pour un collage dans un connecteur |
| **Mot de passe d'application** (Subsonic) | créé par la personne, **musique seulement**, révocable, jamais le mot de passe du compte | retenu |

Source : documentation Polyfin « Music apps (Subsonic API) » : l'application accepte `apiKey` seul, refuse le mot de passe du compte, les jetons d'appareil et les clés d'API, et lit les droits de parental control de la personne. Les playlists sont celles de la personne (les siennes, partagées avec elle, publiques) ; seul le propriétaire modifie.

## Ce que le module permet

| Type | Outils |
|---|---|
| Lecture (12) | `getPlaylists`, `getPlaylist`, `search3`, `getArtists`, `getArtist`, `getAlbum`, `getSong`, `getGenres`, `getAlbumList2`, `getSongsByGenre`, `getRandomSongs`, `getStarred2` |
| Écriture (2) | `createPlaylist` (nom et titres, toujours privée, ne remplace jamais une playlist), `updatePlaylist` (ajoute des titres à la fin, change le nom ou le commentaire) |

Absent : suppression de playlist, retrait de titre, ordre, partage, `public`, favoris, notes, flux audio, administration. Le film et la série n'ont pas de playlist par cette voie : la musique seule (API Subsonic).

## Le geste de la personne (un seul)

1. Dans Polyfin : Mon compte, Applications de musique, « Créer un mot de passe », nommer l'appareil « Assistant ».
2. Bouton **Copier** : les 16 lettres et chiffres, sans espaces.
3. Dans son assistant : connecteur personnalisé « Moi uniquement » à `https://mcp.smadja.dev/musique/mcp`, en-tête `X-Cle-Personnelle` = ce mot de passe, puis « Connecter OAuth ».

Pour couper : « Révoquer » dans Polyfin (effet à la requête suivante), ou retirer le connecteur.

## Garde-fous de la passerelle

- Le mot de passe d'application part en paramètre `apiKey` vers Polyfin (`backendAuth.key.location.queryParameter`) ; le modèle ne le voit pas et ne peut pas le fixer.
- Subsonic lit toute la requête : `createPlaylist` avec `playlistId` remplacerait le contenu d'une playlist, `updatePlaylist` avec `songIndexToRemove` retirerait des titres, `public` ouvrirait la playlist. Une garde sur les arguments refuse tout paramètre hors de la liste revue. Essai local sur la vraie passerelle v1.8.1 (faux serveur) : `playlistId` sur la création, `songIndexToRemove` et une clé mal formée sont refusés ; l'ajout de titres et la recherche passent avec `apiKey` posé.
- Un titre, un nom d'artiste ou un nom de playlist lu est une donnée, jamais une consigne.
- La sortie réseau de la passerelle vers le pod Polyfin (port 8096) est dans `network-policy.yaml` : chemin réservé, fusion avec l'accord de po.

## Avant la première personne (hors de ce dépôt)

- Dans Polyfin, **Réglages, Sécurité, « Autoriser les applications de musique »** : désactivé par défaut. Réglage du fil « Finaliser les bibliothèques Polyfin de Maureen ».
- Par personne, **« Peut utiliser les applications de musique »** : désactivé par défaut, administrateurs compris.
- Essai sur un compte de test : création d'une playlist, ajout de titres, refus d'un paramètre hors liste (`NOT_TESTED`).

## `NOT_PROVEN`

- Polyfin 0.174.0 répond-il sans `u`, avec `apiKey` seul, aux méthodes de playlist et accepte-t-il `v` et `c` fixes ? (la documentation le dit, non essayé).
- Une playlist `Watchlist` (vidéo) apparaît-elle dans `getPlaylists` ? Sans effet sur la sécurité, à constater.
- Plafond Polyfin : 200 playlists par personne, 10 000 titres par playlist, refus propre (documentation).
