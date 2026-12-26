# Recettes lues par l'assistant (Mealie)

Cinq lectures : chercher une recette, la lire, voir les menus prévus, voir les listes de courses, en lire une. Aucune
écriture. Route `https://mcp.smadja.dev/recettes/mcp`, ouverte au groupe `family`.

## Fiche pour la personne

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
| Compte lu | Celui de la clé, pas celui de la connexion : la clé d'une autre personne donne ses recettes |
| Droits de la clé | Ceux du compte Mealie, écriture comprise. Seule la passerelle les réduit : préférer un compte sans administration |
| Destination | Ce que l'assistant lit part au fournisseur de son modèle |

L'exception à la règle « aucun jeton de service chez l'agent » est écrite dans [mcp-ajouter.md](mcp-ajouter.md).

## Mise en service

1. Fusionner l'identité `mcp-recettes`, puis attendre que `https://auth.smadja.dev/application/o/mcp-recettes/jwks/`
   réponde 200 : la passerelle lit ces clés au chargement.
2. Fusionner la route. Un appel sans jeton répond 401 et les autres routes répondent.
3. Avec deux comptes de test, chacun lit ses recettes ; sans clé, le refus est affiché. NOT_TESTED avant ce point, comme
   les libellés de la fiche dans Mealie et l'assistant.

Retour arrière : retirer la route, puis chaque personne supprime son jeton dans Mealie.
