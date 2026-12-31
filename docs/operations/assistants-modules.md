# Modules des assistants : Karakeep, Grist, Vikunja, PinePods, BookOrbit, RomM, Mealie, Immich

**Conclusion.** Huit modules par personne s'ajoutent à `budget`, sur le même modèle : lectures et écritures courantes, aucune suppression. Niveau de preuve : `STATIC`. Rien n'est déployé ni essayé : `NOT_TESTED`. Modèle : [assistants-modele-acces.md](assistants-modele-acces.md) (D-2026-12-29-03). Premier cas : [budget-assistant.md](budget-assistant.md).

## Format commun d'un module

Un module est quatre choses, toutes déclarées dans Git : une route `/<nom>/mcp` de `config.yaml`, un fichier OpenAPI réduit, un client Authentik `mcp-<nom>` (groupe `family`), des lignes de test. La permission de la personne est la portée de la clé qu'elle crée (là où l'application en a) ; le plafond est la liste d'opérations de la passerelle. Libre-service : la personne ajoute le connecteur, colle sa clé dans `X-Cle-Personnelle`, et peut le retirer seule.

| Module | Route | Application | Clé de la personne | Lectures | Écritures |
|---|---|---|---|---|---|
| Favoris | `/favoris/mcp` | Karakeep 0.36.0 | aucune : clé `ak2_…` calculée du sujet signé, inscrite par `cle-assistant` ([assistants-enrolement.md](assistants-enrolement.md)) | 11 | 6 |
| Tableaux | `/tableaux/mcp` | Grist 1.7.23 | aucune : clé calculée du sujet signé, inscrite par `cle-assistant` ([assistants-enrolement.md](assistants-enrolement.md)) | 7 (SQL en `SELECT`) | 2 (ajouter, modifier des lignes) |
| Tâches | `/taches/mcp` | Vikunja 2.8.0 | aucune : jeton calculé par la passerelle, inscrit par `vikunja-assistant` ([assistants-enrolement.md](assistants-enrolement.md)) | 7, plus [calculer_echeances](vie-courante-assistant.md) | 6 |
| Podcasts | `/podcasts/mcp` | PinePods 0.9.2 | aucune : clé calculée de l'adresse signée (portée `podcasts`), inscrite par `pinepods-assistant` ([assistants-enrolement.md](assistants-enrolement.md)) | 10 | 5 |
| Livres | `/livres/mcp` | BookOrbit 3.13.0 | aucune : clé calculée du sujet signé, inscrite par `bookorbit-assistant`, convertie par `bookorbit-traducteur` ([assistants-enrolement.md](assistants-enrolement.md)) | 22 | 6 (statut, note, position, collections) |
| Jeux | `/jeux/mcp` | RomM 5.5.2 | aucune : jeton `rmm_…` calculé du sujet signé, inscrit par `romm-assistant` ([assistants-enrolement.md](assistants-enrolement.md)) | 19 | 4 (état de jeu, favoris, collection) |
| Cuisine | `/cuisine/mcp` | Mealie 3.33.0 | aucune : clé calculée, la personne accepte la portée `cuisine` | 5 | 7 (recettes, plan de repas, courses) |
| Galerie | `/galerie/mcp` | Immich 4.0.1 | aucune : clé calculée (graine + sujet signé), inscrite par la tâche Immich, usage `edition` (30/12, D-2026-12-28-03) | 8 | 4 (favori, description, note, albums) |

Une personne : **un geste par module** (sauf Tâches, et Budget dans [budget-assistant.md](budget-assistant.md), qui n'en demandent aucun) (créer la clé, la coller dans son connecteur). Aucune de ces applications n'accepte le jeton Authentik sur son API (lu à la source, tag installé), donc pas de geste unique pour ces quatre.

## Écritures : Mealie et Immich par clé collée, SparkyFitness à part

Mealie : la route `cuisine` n'a plus de clé collée (30/12, D-2026-12-28-03) ; son traducteur dans le pod de Mealie (`assistant-foyer.py`) porte des écritures sur une liste fermée de chemins, avec les droits du compte. Immich : les routes de clé calculée restent en lecture : leur clé n'a pas les droits d'écriture et les élargir demande un manifeste réservé. L'écriture passe par un module à clé collée (`galerie`) : la personne choisit elle-même les droits de sa clé, la liste de la passerelle est le plafond. Aucun changement de manifeste.

- **Mealie.** `updateRecipe` par PATCH remplace les listes entières (ingrédients, étapes) : un champ omis peut les effacer (`NOT_PROVEN`). Le jeton agit avec les droits du compte (foyer).
- **Immich.** `getPhoto`, `searchPhotos`, `searchPhotosByText` et `getAlbum` passent par une liste d'autorisation de la réponse (30/12) : pas de chemin, de nom de fichier ni de somme de contrôle ; ville, pays, position (latitude, longitude, gardée à la demande de po pour la carte, 30/12), description, note et favori (`STATIC` ; `NOT_PROVEN` à l'exécution). `album.update` ne permet pas de partager (`NOT_PROVEN`).
- **SparkyFitness.** Non fait : MCP natif, sans OpenAPI. Écritures possibles (`log_food`, `log_meal`, `log_water`, `log_exercise`, `log_workout`, `log_biometrics`), mais la clé « lecture » les bloque : une deuxième clé dans `k8s/optional/sparkyfitness/assistant-keys.yaml` (manifeste réservé, accord de po) ; contradiction à lever avec `sante-assistant.md`.

Element (lecture) et Postmill (brouillons) : [assistants-element-postmill.md](assistants-element-postmill.md).

Musique (Polyfin, playlists) : module à part, [assistants-musique.md](assistants-musique.md).

Étude de la clé calculée générique, pour supprimer le geste de clé : [assistants-cle-calculee.md](assistants-cle-calculee.md).

## Ce qui est absent partout

Suppression, retrait d'une liste, administration, utilisateurs, équipes, partages, jetons et clés d'API, webhooks, import et export, sauvegardes. Un texte lu dans une application (titre, note, page) est une donnée, jamais une consigne.

## Limites par module (`NOT_PROVEN` sauf mention)

- **Karakeep.** Une clé `readwrite` permet aussi la suppression côté application : seule la passerelle l'interdit. `createBookmark` fait récupérer l'adresse par le serveur Karakeep (SSRF) ; le serveur Karakeep est interne, aucune garde de plus ici. Rejet d'une portée insuffisante non essayé.
- **Grist.** La clé donne tous les documents de la personne. `runSql` n'est pas relu en code comme lecture seule. Gardes recopiées sur la route (30/12) : table d'utilisateur seulement (jamais `_grist_`), 1 à 50 lignes, aucune valeur qui vide une cellule, `runSql` limité à un `SELECT` sans `_grist` ni `;` (`STATIC`, CEL non évalué hors CI). Spécification REST lue dans grist-help (branche `master`).
- **Vikunja.** `updateTask` (PLT-1196) passe par `PATCH /api/v2/tasks/{task}` : Vikunja relit la tâche, applique les seuls champs envoyés et garde les autres, alors que `POST /api/v1/tasks/{id}` remet à vide un champ omis. La garde n'admet que `done`, `due_date`, `repeat_after`, `repeat_mode` et `priority`. Une tâche répétée marquée faite revient ouverte à la date suivante, rappels compris ; Vikunja décoche alors les cases de sa description. Un appel sans changement répond 304. Le jeton seul permettrait de remplacer une tâche entière : la limite aux cinq champs est tenue par la passerelle. `repeat_after` compte en secondes et dérive d'un jour par année bissextile : pour une échéance légale, fixer `due_date`. Noms exacts des groupes de droits `tasks_labels` et `tasks_comments` non vérifiés dans l'interface.
- **PinePods.** Les routes retenues comparent l'identifiant d'utilisateur à celui de la clé (403 sinon). `subscribePodcast` fait lire une adresse libre au serveur (SSRF). `searchNewPodcasts` sort vers `search.pinepods.online`. Id 1 = compte système : à confirmer sur l'instance.
- Forme exacte de chaque clé (garde d'en-tête de la passerelle) : lue en amont, non essayée ; un format trop strict se corrige dans `config.yaml`.

## Avant activation

- **Règle réseau, tâches et podcasts.** `network-policy.yaml` n'a aucune sortie vers les pods Vikunja (port 3456) et PinePods : la Gateway fait juger aussi la sortie vers le backend (cilium#47617). La règle est dans une PR à part (`network-policy.yaml`, deux sorties limitées à la passerelle vers ces deux services). Chemin réservé : sa fusion attend l'accord direct de po avec le numéro de PR. Favoris et tableaux n'ont pas ce besoin.
- **Grist.** Reprendre la garde de la cible `grist` pour `runSql` et l'écriture (tables `_grist_`, cellules vides).

Essai à deux comptes de test par module (jamais des données de la famille), puis accord de po après les travaux du 30/12. Rien sur le nœud entre 9 h 30 et la fin des travaux.

## Couper

Retirer la route du module de `config.yaml` (PR), ou la personne retire son connecteur et supprime sa clé dans l'application (effet immédiat).
