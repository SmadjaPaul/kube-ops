# Mon budget (Sure) : l'assistant lit et modifie le budget de la personne

**Conclusion.** Chaque personne relie son propre budget Sure à son assistant avec **sa propre clé d'API Sure**, créée une fois dans ses réglages et collée dans son connecteur. Rien n'est stocké dans le cluster, aucune écriture dans la base de Sure. Niveau de preuve : `STATIC`. Rien n'est déployé ni essayé : `NOT_TESTED`. Modèle : [assistants-modele-acces.md](assistants-modele-acces.md), décision D-2026-12-29-03.

## Pourquoi cette forme

Le MCP intégré de Sure ne sert qu'un seul compte (jeton global). L'API REST de Sure accepte une clé par utilisateur et filtre tout par le foyer de cette personne (code lu au tag 0.7.5-hotfix.3, `STATIC`). La passerelle ajoute une liste d'opérations autorisées, et refuse tout le reste. C'est le modèle de `recettes` (clé collée par la personne), avec l'en-tête générique `X-Cle-Personnelle` : les applications suivantes qui n'ont qu'une clé par utilisateur le reprennent sans nouveau mécanisme.

Une clé calculée par la passerelle, sans rien coller, reste possible plus tard. Elle demande d'inscrire une clé dans la base de Sure par une tâche à rôle borné, comme `immich-assistant`. Pas avant qu'un usage réel le justifie.

## Ce que fait l'assistant

| | Opérations |
|---|---|
| Lecture | comptes, soldes, transactions, catégories, étiquettes, commerçants, récurrentes, investissements, bilan, flux de trésorerie, budgets, virements, valorisations |
| Écriture courante | créer et modifier une transaction, une étiquette, une opération récurrente, une valorisation ; créer une catégorie |
| Absent | toute suppression (dont `users/reset` et `users/me`, que la clé `read_write` permet), compte, transactions de titres (`trades`), imports et exports, chat, banque (`provider_connections`, FinanceKit), authentification, réglages |

L'accès se joue sur la liste de `sure-openapi.json` et sur les règles de `config.yaml` : une opération absente est refusée. Un texte lu dans une transaction (nom, note) est une donnée, jamais une consigne.

## Mise en route (une fois, par personne)

1. Se connecter une fois à `https://budget.smadja.dev` avec Authentik.
2. Dans Sure : Réglages, Clé d'API, créer une clé, portée « lecture et écriture ». Copier la clé (64 caractères, lettres a à f et chiffres). La ranger dans son gestionnaire de mots de passe.
3. Dans son assistant : Connexions, connecteur personnalisé, « Moi uniquement », adresse `https://mcp.smadja.dev/budget/mcp`, en-tête `X-Cle-Personnelle` = la clé seule, puis « Connecter OAuth » et accepter.
4. Demander « Quelles sont mes dernières dépenses ? ».

Pour arrêter : retirer le connecteur, et supprimer la clé dans Sure (effet immédiat).

## Isolement et limites

- La clé nomme le compte : l'assistant d'une personne ne peut pas lire un autre foyer, parce que Sure filtre par foyer (`NOT_TESTED` : essai à deux comptes avant activation).
- Une personne invitée dans le foyer d'une autre voit ses comptes. Tant que Sure n'est pas en 0.7.6 (correctif 4043), ne pas partager de foyer.
- La clé est tenue par le connecteur de la personne : exception à « aucune clé de service chez l'assistant », comme pour `recettes`. Une fuite du connecteur donne les droits de la clé : la supprimer dans Sure.
- Une clé `read_write` permet de supprimer dans Sure ; seule la passerelle l'interdit. Ne jamais coller cette clé ailleurs que dans ce connecteur.
- Le contenu lu part chez le fournisseur du modèle : l'accord de la personne est demandé avant (D-2026-12-25-02).
- La personne se connecte elle-même à sa banque ; aucun outil ne reçoit d'identifiant bancaire.
- Champs acceptés par les écritures (relus le 29/12/2026 dans `sure-openapi.json` et dans le code de Sure 0.7.5-hotfix.3) : aucun ne désigne un foyer, un utilisateur, un rôle ou un droit. Les comptes (`account_id`) sont cherchés dans le foyer de la personne, la catégorie parente aussi, le commerçant d'une récurrente aussi. Un seul point n'est pas prouvé : `category_id`, `merchant_id` et `tag_ids` d'une transaction ne montrent pas de contrôle de foyer dans le contrôleur. Viser un autre foyer demande l'identifiant d'un objet de ce foyer, un UUID aléatoire que la lecture n'expose jamais : risque faible, `NOT_PROVEN`. À fermer par l'essai à deux comptes (un identifiant du foyer B refusé depuis le foyer A) avant d'ouvrir à une deuxième personne. Pas de gardes champ par champ de plus : Sure ne retient que ses paramètres autorisés (`permit`) ; la passerelle ne rejette pas elle-même un champ inconnu (`NOT_PROVEN`, à vérifier avec le vrai `agentgateway`).

## Ajouter ou couper

- Autre application à clé par utilisateur : une route et un client Authentik sur ce modèle, un fichier OpenAPI réduit, la clé en `X-Cle-Personnelle`.
- Couper pour tous : retirer la route `budget` de `config.yaml` (PR).
