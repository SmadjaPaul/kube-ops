# Contacts de l'assistant (RustiCal, CardDAV)

**Conclusion.** La route `contacts` de l'agent de Paul ouvre trois outils en lecture (`list_addressbooks`, `search_contacts`, `get_contact`). Niveau de preuve : `STATIC` (contrat de la passerelle, test de l'adaptateur sur un serveur fictif). Rien n'est déployé ni essayé : `NOT_TESTED`. L'adaptateur reste à 0 réplique tant que personne ne l'active.

## Ce qui est livré (PLT-1155)

- Adaptateur `mcp-gateway/contacts-mcp/contacts_mcp.py` : lecture seule, aucun verbe d'écriture, réponse réduite (nom, organisation, e-mails, téléphones, anniversaire).
- Route : cible `contacts` sur `/paul-agent/mcp` seulement. Jeton porteur né dans le cluster (`contacts-mcp-bearer`).
- Compte : celui de `calendar-mcp` (`calendar-mcp-account`, clés Doppler `APP_MCP_GATEWAY_PAUL_RUSTICAL_USER` et `_APP_TOKEN`). Le carnet de Paul est vide tant que rien n'est importé.

## Pour activer (relecture de Paul)

1. Vérifier que `calendar-mcp` marche (même compte).
2. Passer `replicas: 0` à `1` dans `contacts-mcp.yaml` (PR).
3. Essai : `search_contacts` sur un contact fictif créé dans RustiCal. Chemin `/carddav` et découverte `PROPFIND` : `NOT_PROVEN` contre RustiCal 0.20.3.

## Accès par personne, sans clé à coller (D-2026-12-28-03)

**Écrit, inerte tant que Paul ne l'active pas.** Modèle de la clé calculée ([assistants-cle-calculee.md](assistants-cle-calculee.md), comme TREK). Lu sur le pilote par le fil Mac (`RUNTIME`/`STATIC`) : `principals.id` = sujet Authentik (64 caractères hexadécimaux, égal à `jwt.sub`) ; `app_tokens(id, principal, token, displayname, created_at, last_used)` ; le jeton est coupé au premier `_` en identifiant, puis **seule la partie après le `_`** est vérifiée contre le hachage PHC (`validate_app_token`, v0.20.3 : l'essai du 30/12 a échoué parce que le jeton complet était haché).

- **Jeton** : `<id>_<secret>`, `id = "ia" + sha256(graine:contacts-id:sujet)[:16]`, `secret = sha256(graine:contacts:sujet)`.
- **Tâche d'inscription** : conteneur `inscription` du pod RustiCal pilote (`rustical-pilot/inscription-jetons.py`, modèle TREK). Elle écrit seulement le hachage PBKDF2-SHA512 (1000 tours, sel dérivé de la graine) dans `app_tokens`, pour les sujets listés dans `SUJETS` qui ont déjà un compte. Elle ne lit aucune donnée d'agenda ni de contact. Graine absente, sujets vides ou schéma inattendu : rien n'est écrit, les lignes de l'assistant sont retirées, les jetons de la personne restent.
- **Adaptateur** : `contacts-mcp` accepte un compte par requête (en-têtes `X-Carddav-User` et `X-Carddav-Token`), sinon le compte du pod.
- **Test** : `tests/harness/rustical-inscription-test.sh` (base fictive, sujets inventés, `STATIC`).

### Pour activer (relecture de Paul, dans cet ordre)

1. Preuve de restauration de RustiCal (FAMILY_GO). Sans elle, rien pour un proche. Pour Paul seul, elle n'est pas un préalable.
2. Graine : un `Password` et un `ExternalSecret` `rustical-assistant-seed` (`CreatedOnce`, `Orphan`) dans `rustical-pilot`, sur le modèle de `catalog/trek/assistant-seed.yaml`. Le store `k8s-rustical`, son Role (`get` sur ce Secret seul) et la règle `eso-k8s-store-guard` sont des chemins réservés : accord de Paul.
3. Passerelle : variable facultative `RUSTICAL_ASSISTANT_SEED` (Secret `mcp-gateway-rustical-seed`, `optional: true`), puis sur la cible `contacts` : `requestHeaderModifier.set` de `x-carddav-user` = `jwt.sub` et `x-carddav-token` = `ident + "_" + sha256(graine:contacts:sub)` (même calcul que le script). La passerelle doit **écraser** ces deux en-têtes pour que le client n'en choisisse pas.
4. Renseigner `SUJETS` (le sujet Authentik de la personne, d'abord celui de Paul) dans `inscription.yaml`.
5. Route `/contacts/mcp` du groupe `family` : seulement après l'essai à deux comptes de test.

### Non prouvé (`NOT_PROVEN`)

- La vérification réelle d'un jeton par RustiCal avec ce format PHC (`pbkdf2-sha512`, `i=1000,l=32`, secret seul) : à essayer sur le pilote avec un compte de test, avant tout autre geste.
- Si RustiCal cherche la ligne par `id` seul ou par `id` et `principal` : l'identifiant est unique par personne, donc les deux cas passent.
- Qu'une personne qui supprime sa ligne ne la voie pas recréée : la tâche la recrée au passage suivant. Pour retirer l'accès, retirer le sujet de `SUJETS`.

## Activation générique, pour chaque personne (PLT-1155, à relire)

Pas de pilote (po, 30/12). Cette PR active : la graine `rustical-assistant-seed` (namespace `rustical-pilot`), le store `k8s-rustical` et son Role (`get` sur ce Secret seul), la garde Kyverno, la copie `mcp-gateway-rustical-seed`, la variable facultative `RUSTICAL_ASSISTANT_SEED` de la passerelle, et `SUJETS` = `*` : la tâche inscrit un jeton pour chaque personne qui a un compte RustiCal (créé à sa première connexion). Une personne sans compte n'a pas de jeton. Le jeton est calculé, jamais collé ni affiché, et ne donne que l'accès aux données de sa propriétaire.

**Pas encore branché** : les en-têtes de la passerelle (`x-carddav-user`, `x-carddav-token`) et la route par personne (modèle : route `photos`, claim `jwt.apps`). Ils viennent dans une PR suivante, après la preuve réelle ci-dessous.

Preuve réelle, sans la passerelle : le fil Mac lit la graine du Secret sans l'afficher, calcule `id_secret` (voir plus haut), puis interroge CardDAV sur `calendar.smadja.dev/carddav` avec un sujet existant comme nom et le jeton complet `id_secret` comme mot de passe. Attendu : `207` pour cette personne ; `401` avec le jeton d'une autre sur ce compte. Sinon : le format PHC ou la recherche de ligne est faux, et rien d'autre n'est activé.

Garde-fou : aucune donnée de proche n'est lue par l'assistant tant que la sauvegarde et une restauration de RustiCal ne sont pas prouvées (`rustical-copie-sqlite`, restauration réelle). Avant cette preuve, la route par personne reste fermée.

Retour arrière : passer `SUJETS` à vide (la tâche supprime alors tous les jetons), puis revert de la PR.
