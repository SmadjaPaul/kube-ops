# Modules des assistants : Karakeep, Grist, Vikunja, PinePods

**Conclusion.** Quatre modules par personne s'ajoutent à `budget`, sur le même modèle : lectures et écritures courantes, aucune suppression. Niveau de preuve : `STATIC`. Rien n'est déployé ni essayé : `NOT_TESTED`. Modèle : [assistants-modele-acces.md](assistants-modele-acces.md) (D-2026-12-29-03). Premier cas : [budget-assistant.md](budget-assistant.md).

## Format commun d'un module

Un module est quatre choses, toutes déclarées dans Git : une route `/<nom>/mcp` de `config.yaml`, un fichier OpenAPI réduit, un client Authentik `mcp-<nom>` (groupe `family`), des lignes de test. La permission de la personne est la portée de la clé qu'elle crée (là où l'application en a) ; le plafond est la liste d'opérations de la passerelle. Libre-service : la personne ajoute le connecteur, colle sa clé dans `X-Cle-Personnelle`, et peut le retirer seule.

| Module | Route | Application | Clé de la personne | Lectures | Écritures |
|---|---|---|---|---|---|
| Favoris | `/favoris/mcp` | Karakeep 0.36.0 | Réglages, Clés d'API (portées `bookmarks`, `lists`, `tags` en lecture et écriture) | 11 | 6 |
| Tableaux | `/tableaux/mcp` | Grist 1.7.23 | Paramètres du compte, API Key | 7 (SQL en `SELECT`) | 2 (ajouter, modifier des lignes) |
| Tâches | `/taches/mcp` | Vikunja 2.8.0 | Réglages, Jetons d'API (ne pas cocher « supprimer ») | 7 | 5 |
| Podcasts | `/podcasts/mcp` | PinePods 0.9.2 | Paramètres, clés d'API | 10 | 5 |

Une personne : **un geste par module** (créer la clé, la coller dans son connecteur). Aucune de ces applications n'accepte le jeton Authentik sur son API (lu à la source, tag installé), donc pas de geste unique pour ces quatre.

## Ce qui est absent partout

Suppression, retrait d'une liste, administration, utilisateurs, équipes, partages, jetons et clés d'API, webhooks, import et export, sauvegardes. Un texte lu dans une application (titre, note, page) est une donnée, jamais une consigne.

## Limites par module (`NOT_PROVEN` sauf mention)

- **Karakeep.** Une clé `readwrite` permet aussi la suppression côté application : seule la passerelle l'interdit. `createBookmark` fait récupérer l'adresse par le serveur Karakeep (SSRF) ; le serveur Karakeep est interne, aucune garde de plus ici. Rejet d'une portée insuffisante non essayé.
- **Grist.** La clé donne tous les documents de la personne. `runSql` n'est pas relu en code comme lecture seule. La garde de la cible `grist` (tables `_grist_`, cellules vides) n'est pas recopiée : à faire avant activation. Spécification REST lue dans grist-help (branche `master`).
- **Vikunja.** `updateTask` est absent : Vikunja remplace toute la tâche et remet à vide un champ omis (remise à zéro de fait) ; à rouvrir avec une garde de relecture. Noms exacts des groupes de droits `tasks_labels` et `tasks_comments` non vérifiés dans l'interface.
- **PinePods.** Les routes retenues comparent l'identifiant d'utilisateur à celui de la clé (403 sinon). `subscribePodcast` fait lire une adresse libre au serveur (SSRF). `searchNewPodcasts` sort vers `search.pinepods.online`. Id 1 = compte système : à confirmer sur l'instance.
- Forme exacte de chaque clé (garde d'en-tête de la passerelle) : lue en amont, non essayée ; un format trop strict se corrige dans `config.yaml`.

## Avant activation

- **Règle réseau, tâches et podcasts.** `network-policy.yaml` n'a aucune sortie vers les pods Vikunja (port 3456) et PinePods : la Gateway fait juger aussi la sortie vers le backend (cilium#47617). La règle est dans une PR à part (`network-policy.yaml`, deux sorties limitées à la passerelle vers ces deux services). Chemin réservé : sa fusion attend l'accord direct de po avec le numéro de PR. Favoris et tableaux n'ont pas ce besoin.
- **Grist.** Reprendre la garde de la cible `grist` pour `runSql` et l'écriture (tables `_grist_`, cellules vides).

Essai à deux comptes de test par module (jamais des données de la famille), puis accord de po après les travaux du 30/12. Rien sur le nœud entre 9 h 30 et la fin des travaux.

## Couper

Retirer la route du module de `config.yaml` (PR), ou la personne retire son connecteur et supprime sa clé dans l'application (effet immédiat).
