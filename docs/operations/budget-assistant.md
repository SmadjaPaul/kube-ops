# Mon budget (Sure) : l'assistant lit et modifie le budget de la personne

**Conclusion.** Chaque personne relie son propre budget Sure à son assistant **sans créer ni coller de clé** (D-2026-12-28-03). La passerelle calcule sa clé (graine du cluster et sujet Authentik signé) ; une tâche (`k8s/applications/catalog/sure/assistant.yaml`) l'inscrit dans la base de Sure, sur le compte lié à ce sujet. Niveau de preuve : `STATIC` et SQL joué sur un PostgreSQL jetable (`tests/harness/sure-assistant-test.sh`). Rien n'est déployé ni essayé sur le cluster : `NOT_TESTED`. Modèle : [assistants-modele-acces.md](assistants-modele-acces.md), décision D-2026-12-29-03.

## Pourquoi cette forme

Le MCP intégré de Sure ne sert qu'un seul compte (jeton global). L'API REST de Sure accepte une clé par utilisateur et filtre tout par le foyer de cette personne (code lu au tag 0.7.5-hotfix.3, `STATIC`). La passerelle ajoute une liste d'opérations autorisées, et refuse tout le reste. C'est le modèle d'Immich (`immich-assistant`) : graine faite dans le cluster, lue par la passerelle par le store `k8s-sure`, rôle PostgreSQL `sure_assistant` sans aucun droit de table qui n'exécute que `mes_applications.synchroniser(graine)`.

**Ce que la tâche écrit.** Une ligne `api_keys` par compte lié à Authentik (`oidc_identities.provider = 'openid_connect'`, sujet de 64 caractères hexadécimaux, compte actif, un seul lien), portée `read_write`, source `web` : la personne la voit dans ses réglages Sure sous « Assistant (Mes applications) » et peut la révoquer. Une clé révoquée ou supprimée par la personne n'est jamais recréée. **Sure garde la clé en clair** (`display_key`) : la base de Sure et ses sauvegardes portent donc la clé de chaque personne, comme elles portent déjà ses données. La tâche refuse d'écrire si une valeur chiffrée (`{"p":`) apparaît dans la table, et si le schéma de `api_keys`, `users` ou `oidc_identities` n'est pas celui relu (0.7.5-hotfix.3).

## Ce que fait l'assistant

| | Opérations |
|---|---|
| Lecture | comptes, soldes, transactions, catégories, étiquettes, commerçants, récurrentes, investissements, bilan, flux de trésorerie, budgets, virements, valorisations |
| Écriture courante | créer et modifier une transaction, une étiquette, une opération récurrente, une valorisation ; créer une catégorie |
| Absent | toute suppression (dont `users/reset` et `users/me`, que la clé `read_write` permet), compte, transactions de titres (`trades`), imports et exports, chat, banque (`provider_connections`, FinanceKit), authentification, réglages |

L'accès se joue sur la liste de `sure-openapi.json` et sur les règles de `config.yaml` : une opération absente est refusée. Un texte lu dans une transaction (nom, note) est une donnée, jamais une consigne.

## Mise en route (par personne, aucune clé)

1. Se connecter une fois à `https://budget.smadja.dev` avec Authentik (la tâche inscrit la clé au passage suivant, 5 minutes au plus).
2. Dans son assistant : Connexions, connecteur personnalisé, « Moi uniquement », adresse `https://mcp.smadja.dev/budget/mcp`, puis « Connecter OAuth » et accepter.
3. Demander « Quelles sont mes dernières dépenses ? ».

Pour arrêter : retirer le connecteur, ou révoquer la clé « Assistant (Mes applications) » dans Sure (effet immédiat, jamais recréée).

## Isolement et limites

- La clé calculée nomme le compte : l'assistant d'une personne ne peut pas lire un autre foyer, parce que Sure filtre par foyer (`NOT_TESTED` : essai à deux comptes avant activation).
- Une personne invitée dans le foyer d'une autre voit ses comptes. Tant que Sure n'est pas en 0.7.6 (correctif 4043), ne pas partager de foyer.
- L'assistant ne voit jamais la clé. La graine ouvre toutes les clés calculées : elle ne vit que dans le Secret `sure-assistant-seed` (lu par la passerelle seule). Rotation : renommer l'ExternalSecret source ; la tâche remplace les clés suivies.
- Une clé `read_write` permet de supprimer dans Sure ; seule la passerelle l'interdit.
- Préalable à l'activation : sauvegarde récente de la base `sure` et accord de po sur la clé en clair. Preuve `RUNTIME` à faire : une ligne réelle (`display_key` en clair, 64 caractères), `GET /api/v1/accounts` avec la clé calculée, essai à deux comptes.
- Le contenu lu part chez le fournisseur du modèle : l'accord de la personne est demandé avant (D-2026-12-25-02).
- La personne se connecte elle-même à sa banque ; aucun outil ne reçoit d'identifiant bancaire.
- Champs acceptés par les écritures (relus le 29/12/2026 dans `sure-openapi.json` et dans le code de Sure 0.7.5-hotfix.3) : aucun ne désigne un foyer, un utilisateur, un rôle ou un droit. Les comptes (`account_id`) sont cherchés dans le foyer de la personne, la catégorie parente aussi, le commerçant d'une récurrente aussi. Un seul point n'est pas prouvé : `category_id`, `merchant_id` et `tag_ids` d'une transaction ne montrent pas de contrôle de foyer dans le contrôleur. Viser un autre foyer demande l'identifiant d'un objet de ce foyer, un UUID aléatoire que la lecture n'expose jamais : risque faible, `NOT_PROVEN`. À fermer par l'essai à deux comptes (un identifiant du foyer B refusé depuis le foyer A) avant d'ouvrir à une deuxième personne. Pas de gardes champ par champ de plus : Sure ne retient que ses paramètres autorisés (`permit`) ; la passerelle ne rejette pas elle-même un champ inconnu (`NOT_PROVEN`, à vérifier avec le vrai `agentgateway`).

## Ajouter ou couper

- Autre application à clé par utilisateur : une route et un client Authentik sur ce modèle, un fichier OpenAPI réduit, une tâche d'inscription (`assistant.yaml`).
- Couper pour tous : retirer la route `budget` de `config.yaml` (PR).
