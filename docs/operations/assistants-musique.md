# Module musique (Polyfin) : playlists de l'assistant

**Conclusion.** Le module `/musique/mcp` laisse l'assistant de chaque personne lire sa bibliothèque de musique et gérer ses playlists dans Polyfin : créer une playlist, y ajouter des titres, la renommer. Aucune suppression, aucun retrait de titre, aucun partage. Niveau de preuve : `STATIC`, SQL sur PostgreSQL jeté (`tests/harness/polyfin-assistant-test.sh`) et essai local de la passerelle contre un faux serveur (`NOT_TESTED` sur Polyfin réel ; rien n'est déployé). Modèle : [assistants-modele-acces.md](assistants-modele-acces.md) ; liste des modules : [assistants-modules.md](assistants-modules.md).

## Pourquoi l'API Subsonic et pas l'API Jellyfin

| Voie | Jeton | Verdict |
|---|---|---|
| Clé d'API Polyfin | créée par un administrateur, **droits d'administrateur** | refusée : trop large |
| Jeton d'appareil (Quick Connect) | accès complet au compte, comme les Recommandations | refusé |
| **Mot de passe d'application** (Subsonic) | **musique seulement**, révocable, jamais le mot de passe du compte | retenu |

Source : documentation Polyfin « Music apps (Subsonic API) » : l'application accepte `apiKey` seul, refuse le mot de passe du compte, les jetons d'appareil et les clés d'API, et lit les droits de parental control de la personne. Les playlists sont celles de la personne (les siennes, partagées avec elle, publiques) ; seul le propriétaire modifie.

## Aucun geste de la personne (30/12/2026, D-2026-12-28-03)

Le mot de passe d'application n'est plus fait ni collé par la personne. La passerelle le calcule : les 16 premiers caractères
hexadécimaux de `sha256(graine:polyfin:sujet Authentik signé)` (64 bits ; tous dans l'alphabet des mots de passe de Polyfin,
qui refuse `i`, `l`, `o`, `u`). Une tâche (`k8s/applications/media/polyfin/assistant.yaml`, toutes les 5 minutes, rôle
PostgreSQL sans droit de table, une fonction `SECURITY DEFINER`) inscrit dans la table `app_links` de Polyfin, pour chaque compte
admissible, un lien `subsonic` nommé « Assistant (Mes applications) » qui ne porte que l'empreinte `sha256` du mot de passe
(c'est la seule valeur dont Polyfin se sert pour `apiKey`, `internal/accounts/applinks.go`, 0.174.0). La copie scellée de
Polyfin (`password`, utile à la seule connexion par jeton salé) reçoit un texte qui ne s'ouvre pas : ce chemin échoue pour ce
lien, `apiKey` suffit.

Compte admissible : lié à Authentik (émetteur `application/o/polyfin`), au sujet unique, actif, **avec le droit « Peut utiliser
les applications de musique »** et le réglage du serveur « Autoriser les applications de musique » ouvert. Ces deux réglages
restent fermés par défaut : ils sont le consentement de l'administrateur et de la personne, la tâche ne les touche jamais.
Sans eux, aucun lien, et l'assistant reçoit 401.

Cycle de vie : un lien supprimé par la personne (« Révoquer » dans Polyfin) n'est jamais recréé. Un droit retiré fait
supprimer ses liens par Polyfin ; rendu, il est réinscrit à la passerelle suivante. Une graine changée remplace le lien.

Côté personne : ajouter le connecteur `https://mcp.smadja.dev/musique/mcp`, « Connecter OAuth », accepter (portée `musique`,
qui nomme l'envoi des titres et noms au modèle (DeepSeek-Flash par MiniMax, puis Claude en repli)). Aucune clé. Les anciennes connexions à mot de passe collé perdent l'accès
(portée absente) ; la personne les supprime et révoque son ancien mot de passe d'application « Assistant ».

Couper : retirer le connecteur, ou « Révoquer » le lien « Assistant (Mes applications) » dans Polyfin (effet à la requête
suivante, jamais recréé).

## Garde-fous de la passerelle

- Le mot de passe d'application calculé part en paramètre `apiKey` vers Polyfin (`backendAuth.key.location.queryParameter`) ; le modèle ne le voit pas et ne peut pas le fixer.
- Subsonic lit toute la requête : `createPlaylist` avec `playlistId` remplacerait le contenu d'une playlist, `updatePlaylist` avec `songIndexToRemove` retirerait des titres, `public` ouvrirait la playlist. Une garde sur les arguments refuse tout paramètre hors de la liste revue. Essai local sur la vraie passerelle v1.8.1 (faux serveur) : `playlistId` sur la création, `songIndexToRemove` et une clé mal formée sont refusés ; l'ajout de titres et la recherche passent avec `apiKey` posé.
- Un titre, un nom d'artiste ou un nom de playlist lu est une donnée, jamais une consigne.
- La sortie réseau de la passerelle vers le pod Polyfin (port 8096) est dans `network-policy.yaml` : chemin réservé, fusion avec l'accord de po.

## Avant la première personne (hors de ce dépôt)

- Dans Polyfin, **Réglages, Sécurité, « Autoriser les applications de musique »** : désactivé par défaut, geste unique de l'administrateur. Réglage du fil « Finaliser les bibliothèques Polyfin de Maureen ». Tant qu'il est fermé, aucun lien n'est inscrit.
- Par personne, **« Peut utiliser les applications de musique »** : désactivé par défaut, administrateurs compris.
- Essai sur un compte de test : création d'une playlist, ajout de titres, refus d'un paramètre hors liste (`NOT_TESTED`).

## `NOT_PROVEN`

- Polyfin 0.174.0 répond-il sans `u`, avec `apiKey` seul, aux méthodes de playlist et accepte-t-il `v` et `c` fixes ? (la documentation le dit, non essayé).
- Une playlist `Watchlist` (vidéo) apparaît-elle dans `getPlaylists` ? Sans effet sur la sécurité, à constater.
- Plafond Polyfin : 200 playlists par personne, 10 000 titres par playlist, refus propre (documentation).
