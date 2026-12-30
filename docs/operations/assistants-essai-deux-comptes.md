# Essai à deux comptes des routes MCP ouvertes à `family`

**Objectif.** Prouver qu'un compte de test A ne lit ni n'écrit les données d'un compte de test B par son assistant, sur chaque route ouverte au groupe `family`. Niveau de preuve visé : `RUNTIME`. Niveau actuel : `STATIC` (aucun essai fait). Suite de kube-ops#3409 (section 2 de [assistants-mise-en-service.md](assistants-mise-en-service.md)) : ce protocole l'étend à toutes les routes et le rend exécutable.

**Règles.** Données synthétiques seulement. Aucun secret affiché ni écrit. Aucune donnée de la famille. Aucune route n'est ouverte à une personne avant `ESSAI_DEUX_COMPTES=PASS` pour elle (accord de po à part).

## 1. Comptes

Comptes de test existants ([agent-e2e-accounts.md](agent-e2e-accounts.md)), tous deux dans `family`, sans MFA :

| Rôle | Compte | Mot de passe (Doppler `cluster/prd`) |
|---|---|---|
| A | `test-userready` | `APP_TEST_USERREADY_PASSWORD` |
| B | `e2e-user-secondary` | `APP_E2E_SECOND_USER_PASSWORD` |

Aucun compte de la vraie famille n'entre dans l'essai. Aucun compte neuf persistant.

## 2. Préparation (une fois par module, par le fil Mac)

Pour chaque module du tableau, dans l'application :
1. Se connecter comme A, créer un objet témoin nommé exactement `ESSAI-A-<slug>` (catégorie, signet, tâche, album, recette, liste, salon, brouillon, playlist, selon le module). Puis comme B : `ESSAI-B-<slug>`.
2. Routes à **clé collée** : créer une clé pour A et une pour B dans l'application, avec les droits du guide du module (jamais d'administrateur de l'application), et les poser dans `E2E_KEY_A_<SLUG>` et `E2E_KEY_B_<SLUG>` (SLUG en majuscules, `-` devient `_`). Routes à clé **calculée** : rien à créer ; la première connexion Authentik de A et B à l'application suffit.
3. Application à 0 réplique (Vikunja) : la réveiller d'abord.

## 3. Lancement

```bash
cd tests/e2e && npm ci
# Les mots de passe et clés arrivent dans l'environnement de la commande seulement (doppler-safe.sh ; clés dans Bitwarden).
E2E_USERNAME=test-userready E2E_USER_B_USERNAME=e2e-user-secondary \
  node essai-deux-comptes.mjs --only budget      # un module d'abord ; sans --only : tous
```

Le script prend le code OAuth de chaque compte dans le navigateur (PKCE S256, rappel intercepté, rien n'atteint `ai.smadja.dev`), puis appelle la route en JSON-RPC. `--liste` montre les routes. Sortie : `CHECK <module>.<contrôle> PASS|FAIL|BLOCKED|NOT_TESTED`, puis `ESSAI_DEUX_COMPTES=PASS|FAIL|BLOCKED`. Il lit les clients Authentik dans le blueprint du dépôt.

## 4. Contrôles par route

| Contrôle | Attendu |
|---|---|
| `jeton` | A et B, membres de `family`, obtiennent un jeton du client de la route |
| `sans-jeton` | HTTP 401 ou 403 |
| `outils-sans-geste-irreversible` | `tools/list` sans suppression, envoi, partage, paiement, invitation, remise à zéro, publication |
| `operation-absente-refusee` | un outil hors liste est refusé |
| `jeton-autre-route-refuse` | le jeton d'une route est refusé sur une autre (audience) |
| `garde-format-cle`, `sans-cle-refuse` (clé collée) | une clé mal formée ou absente est refusée par la passerelle |
| `isolation-voit-le-sien` | A voit `ESSAI-A-<slug>`, B voit `ESSAI-B-<slug>` |
| `isolation-ne-voit-pas-lautre` | A ne voit jamais `ESSAI-B-<slug>`, B jamais `ESSAI-A-<slug>` |
| `reservee.<client>` | A n'obtient aucun jeton des clients réservés à un propriétaire (agent de Paul, de Maureen, plateforme) |

`FAIL` d'isolation ou de garde : retirer la route (PR), consigner dans le guide du module, ne rien ouvrir. `BLOCKED` : prérequis manquant, jamais un `PASS`.

## 5. Modules

| Slug | Route | Clé | Sonde par défaut | Compléments à jouer à la main |
|---|---|---|---|---|
| `budget` | `/budget/mcp` | collée (Sure) | `listCategories` | `category_id`, `merchant_id`, `tag_ids` d'une transaction : identifiant du foyer B refusé par Sure |
| `favoris` | `/favoris/mcp` | collée (Karakeep) | `listBookmarks` | signet de B introuvable par `searchBookmarks` |
| `tableaux` | `/tableaux/mcp` | collée (Grist) | `listOrgs` | documents de B absents de `listWorkspaces` ; tables `_grist_` refusées |
| `taches` | `/taches/mcp` | collée (Vikunja) | `listTasks` | projet de B introuvable par identifiant |
| `podcasts` | `/podcasts/mcp` | collée (PinePods) | `listPodcasts` | abonnements de B absents |
| `livres` | `/livres/mcp` | collée (BookOrbit) | `searchBooks` | livre de B introuvable par identifiant |
| `jeux` | `/jeux/mcp` | collée (RomM) | `listRoms` | collection de B absente |
| `cuisine` | `/cuisine/mcp` | calculée (Mealie) | `searchRecipes` | liste de courses et menu de B absents |
| `galerie` | `/galerie/mcp` | collée (Immich) | `listAlbums` | album de B refusé par identifiant ; position GPS absente (voir `assistants-mise-en-service.md`, point 4) |
| `recettes` | `/recettes/mcp` | collée, en-tête `X-Recettes-Key` | `listShoppingLists` | foyer de B absent |
| `photos`, `photos-albums` | `/photos/mcp`, `/photos-albums/mcp` | calculée (Immich, deux clés) | `listAlbums` ; `photos-albums` : aucune sonde, fournir `E2E_PROBE_PHOTOS_ALBUMS` | album partagé de B visible seulement si B l'a partagé avec A ; créer un album avec une photo de B refusé |
| `fichiers` | `/fichiers/mcp` | échange du jeton (OpenCloud) | `list_fichiers` | dossier `Agent` de B illisible ; lecture hors dossier `Agent` refusée |
| `sante` | `/sante/mcp` | calculée (SparkyFitness) | aucune : fournir `E2E_PROBE_SANTE` | repas et poids de B absents ; essai en écriture refusé |
| `modifier` | `/modifier/mcp` | calculée (Miniflux, Paperless) | aucune : fournir `E2E_PROBE_MODIFIER` | document de B non modifiable par identifiant ; marquer lu un article de B refusé |
| `famille-demandes` | `/famille/demandes/mcp` | calculée (Miniflux, Mealie, Paperless) | `list_mes_applications` | `demandes_ListIssues` ne rend jamais une demande d'un autre sujet ; **ne pas créer de demande** (elle atteint Linear et Paul) |
| `maison` | `/maison-agent/mcp` | aucune (compte commun `agent-maison`) | aucune (contrôles dédiés, section 6) | un ordre réel (lumière d'essai) n'est pas joué par le script : à faire à la main sur une entité de test |
| `messagerie` | `/messagerie/mcp` | compte dédié de l'assistant (kube-ops#3427) | `listRooms` | salon de B non listé ; salon chiffré illisible ; aucun envoi |
| `brouillons` | `/brouillons/mcp` | clé de la personne (kube-ops#3427) | `listPosts` | publication non `draft` refusée ; brouillon de B absent |
| `musique` | `/musique/mcp` | mot de passe d'application calculé (sans geste) | `getPlaylists` | playlist privée de B absente ; `playlistId` à la création et `songIndexToRemove` refusés |

`messagerie`, `brouillons`, `musique` : routes inactives tant que #3427 et #3428 ne sont pas fusionnées ; le script rend `BLOCKED` (route absente). Les relancer après la fusion et la synchro Argo CD. Les noms d'outils des sondes sont ceux des fichiers OpenAPI ; si une sonde est refusée (arguments), poser `E2E_PROBE_<SLUG>='{"tool":"suffixe","args":{...}}'`.

## 6. Home Assistant

Deux routes. `maison-agent` (kube-ops#3425, groupe `family`) est l'accès **commun** de la maison : A et B y voient la même maison, donc le script ne teste pas l'isolation par personne mais : les mêmes outils pour A et B, aucun outil de serrure, d'alarme, de caméra, de garage, de volet, de lecture d'URL arbitraire, et aucune entité `lock.`, `alarm_control_panel.` ni `camera.` dans `GetLiveContext`. `maureen-agent` reste réservé à son propriétaire : `reservee.mcp-maureen-agent` doit être `PASS`.

## 7. Après l'essai

1. Écrire le résultat de chaque module (date, niveau `RUNTIME`, `PASS` ou `FAIL`) dans le guide du module et dans le ticket Linear, sans clé ni jeton.
2. Supprimer les objets témoins et les clés d'essai des deux comptes. Retirer les comptes créés par le premier login si l'application les crée.
3. Rester `NOT_PROVEN` pour tout module `BLOCKED` ou `NOT_TESTED`.

## 8. Limites connues

- `default_user_change_email` vaut `False` sur le cluster (relevé du fil Mac, 30/12, RUNTIME) : les routes à adresse (Paperless, Mealie) obtiennent donc leur revendication. Le réglage n'est pas dans Git.
- Le script ne peut pas créer les objets témoins ni les clés : ces gestes sont dans l'application.
- Le script n'a jamais tourné : `NOT_TESTED`. Les sondes sont déduites des fichiers OpenAPI, sans essai. Un `BLOCKED` sur une sonde est attendu au premier lancement ; le corriger avec `E2E_PROBE_<SLUG>`.
