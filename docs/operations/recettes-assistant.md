# Recettes lues par l'assistant (Mealie)

Cinq lectures : chercher une recette, la lire, voir les menus prévus, voir les listes de courses, en lire une. Aucune
écriture. Deux voies, jusqu'à la preuve de la première :

| Voie | Adresse | Clé |
|---|---|---|
| « Mes applications » | `https://mcp.smadja.dev/famille/demandes/mcp` | Compte technique `assistant`, tenue par la passerelle |
| Connecteur Recettes | `https://mcp.smadja.dev/recettes/mcp` | Celle de la personne |

## Fiche pour la personne

Aucune clé à créer. Avec le connecteur « Mes applications », demande « Quelles recettes avons-nous ? ».

- Mealie dort quand personne ne s'en sert : si la première réponse manque, redemande une minute après.
- L'assistant lit les recettes, les menus et les listes de courses de la maison. Il ne change rien.
- Les recettes n'apparaissent pas ? Mealie doit être dans tes applications. Demande à ton assistant de prévenir Paul.

## Recettes par « Mes applications »

- Qui lit : une personne dont le jeton vérifié porte `mealie` dans `apps`, la liste de ses applications. Sans elle, les outils
  n'existent pas pour elle.
- Condition : un seul foyer et un seul groupe dans Mealie, celui du compte technique. Un second foyer demande de revoir cette voie avant de le créer.
- Clé : `APP_MCP_GATEWAY_FAMILY_MEALIE_TOKEN` (Doppler `cluster/prd`), compte `assistant`, sans administration, invitation,
  gestion ni organisation. Jamais la clé d'une personne.
- Limite : 120 lectures par heure et par personne. Une erreur de Mealie devient un texte fixe.
- Ordre : la clé dans Doppler, puis la fusion. Sans la clé, la synchronisation attend et l'ancien pod sert.
- Preuve, NOT_TESTED avant la mise en service : une personne avec Mealie lit une recette ; une personne sans Mealie ne voit pas les outils.
- Retour arrière : annuler le commit, supprimer la clé dans Mealie, puis dans Doppler, puis le compte `assistant`.

## Connecteur Recettes, avec ta clé

1. Ouvre Mealie, puis ton profil, « Jetons API ». Crée un jeton nommé « Assistant » et copie-le : il ne s'affiche qu'une fois.
2. Dans ton assistant : Connexions, connecteur personnalisé, « Moi uniquement ». Adresse : `https://mcp.smadja.dev/recettes/mcp`.
3. Authentification : « En-tête de clé API ». Nom : `X-Recettes-Key`. Valeur : ta clé seule, sans rien devant.
4. Choisis « Connecter OAuth », connecte-toi avec ton compte habituel et accepte.
5. Demande « Quelles recettes avons-nous ? ». Mealie peut mettre une minute à se réveiller : dans ce cas, redemande.

Ne donne ta clé à personne et ne l'écris jamais dans une conversation. Pour arrêter : supprime le jeton dans Mealie.

## Ce qui protège la clé, et ses limites

| Point | État |
|---|---|
| Lecture seule | La passerelle n'admet que cinq lectures, arguments bornés |
| Journaux | En-tête déclaré dans `config.sensitiveHeaders` ; retiré avant Mealie, qui reçoit la clé en `Authorization` |
| Clé absente ou mal collée | Refus en français, rien n'atteint Mealie |
| Ta clé | La clé est personnelle : ne la partage pas. Utilise un compte sans administration. Pour la retirer, supprime-la dans Mealie. Colle-la seulement dans le connecteur Recettes. |
| Destination | Ce que l'assistant lit part au fournisseur de son modèle |

L'exception à la règle « aucun jeton de service chez l'agent » est écrite dans [mcp-ajouter.md](mcp-ajouter.md).

## Mise en service du connecteur Recettes

1. Fusionner l'identité `mcp-recettes`, puis attendre que `https://auth.smadja.dev/application/o/mcp-recettes/jwks/`
   réponde 200 : la passerelle lit ces clés au chargement.
2. Fusionner la route. Un appel sans jeton répond 401 et les autres routes répondent.
3. Avec deux comptes de test, chacun lit ses recettes ; sans clé, le refus est affiché. NOT_TESTED avant ce point, comme
   les libellés de la fiche dans Mealie et l'assistant.

Retour arrière : retirer la route, puis chaque personne supprime son jeton dans Mealie.
