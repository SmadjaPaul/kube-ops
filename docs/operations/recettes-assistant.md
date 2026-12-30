# Recettes lues par l'assistant (Mealie)

Cinq lectures : chercher une recette, la lire, voir les menus prévus, voir les listes de courses, en lire une. Aucune
écriture. Deux voies, jusqu'à la preuve de la première :

| Voie | Adresse | Clé |
|---|---|---|
| « Mes applications » | `https://mcp.smadja.dev/famille/demandes/mcp` | Celle du compte de la personne, calculée par la passerelle |
| Connecteur Recettes | `https://mcp.smadja.dev/recettes/mcp` | Celle de la personne |

## Fiche pour la personne

Aucune clé à créer. Avec le connecteur « Mes applications », demande « Quelles recettes avons-nous ? ».
Si les recettes manquent alors que Mealie est dans tes applications : ouvre Mealie une fois avec Authentik, puis supprime
« Mes applications » de ton assistant, ajoute-le de nouveau et accepte la ligne sur les recettes.

- Mealie dort quand personne ne s'en sert : si la première réponse manque, redemande une minute après.
- L'assistant lit les recettes, communes à tous, et les menus et listes de courses de chez toi. Il ne change rien.
- Les recettes n'apparaissent pas ? Mealie doit être dans tes applications. Demande à ton assistant de prévenir Paul.

## Recettes par « Mes applications »

Recettes communes au groupe Mealie ; menus et listes de courses propres au foyer (cloisonnement natif de Mealie).
L'assistant lit avec le compte de la personne, donc avec son foyer.

- Qui lit : `mealie` dans ses applications (jeton vérifié), portée `recettes` acceptée (adresse signée
  `courriel_recettes`), compte Mealie à cette adresse, placé dans un autre foyer que « Nouveaux ». Sinon, rien. Il n'y a
  aucun repli sur un compte technique.
- Clé : `sha256(graine:mealie:adresse)`, calculée par la passerelle. Graine de 48 caractères faite dans le cluster
  (`mealie-assistant-seed`, store `k8s-mealie`). Personne ne la voit ni ne la tape.
- Jeton : Mealie n'accepte que des jetons signés par son secret. La clé ne peut donc pas être un jeton Mealie. Le
  conteneur `assistant` du pod Mealie (`assistant-foyer.py`) la traduit en un jeton de session d'une minute. Le secret
  ne sort pas du pod, rien n'est écrit dans la base, cinq lectures GET seulement.
- Chemin : Service `mealie-assistant` (ExternalName) vers le proxy KEDA, InterceptorRoute `mealie-assistant`, port 8090.
  Aucune HTTPRoute.
- Limite : 120 lectures par heure et par personne.

### Sources Mealie v3.33.0

| Fait | Preuve |
|---|---|
| Un jeton, de session ou d'API, est un JWT HS256 signé par le secret de Mealie | `core/security/tokens.py:30`, `core/dependencies/dependencies.py:107` |
| Un jeton d'API doit en plus être inscrit en base | `dependencies.py:111-112`, `:159-173`, `routes/users/api_tokens.py:36-45` |
| Listes et menus filtrés par le foyer de l'utilisateur, administrateur compris | `routes/_base/base_controllers.py:148-154`, `repos/repository_factory.py:459-481`, `repos/repository_generic.py:93-94` |
| Le foyer d'une liste ou d'un menu est celui de son créateur | `db/models/household/shopping_list.py:154`, `mealplan.py:67` |
| Un nouveau compte entre dans `DEFAULT_HOUSEHOLD` ; foyer absent, pas de compte | `db/models/users/users.py:145-171` |
| Un compte ordinaire ne change pas son foyer | `routes/users/_helpers.py` |

Recette sur un Mealie v3.33.0 local, comptes fictifs, le 27/12 : une personne du foyer A lit ses listes et menus ; la
liste du foyer B par identifiant répond 404 ; les recettes sont communes ; le foyer « Nouveaux » est refusé ; après
déplacement d'une personne, ses listes et menus partent avec elle.

### Foyers : les gestes du propriétaire

Faire les étapes 1 et 2 avant la fusion. Sans le foyer « Nouveaux », un nouveau compte ne peut pas être créé après la
fusion ; les comptes existants ne changent pas. Les noms des foyers et des personnes restent dans Mealie, jamais dans Git.

Avant de séparer les foyers, dans la liste des utilisateurs (`/admin/manage/users`) :

- Aucun pseudo Mealie ne doit contenir « @ » : à la connexion web, Mealie cherche le pseudo avant l'adresse.
- Supprimer le compte Mealie d'une personne partie.

Les personnes placées en « Nouveaux » partagent entre elles menus et listes sur le web. L'assistant ne leur lit rien.

1. Avec un compte administrateur, ouvrir `https://recettes.smadja.dev/admin/manage/households`, « Créer ». Choisir le
   groupe existant dans « Groupe du foyer », écrire `Nouveaux` dans « Nom du foyer », valider avec « Créer ».
2. Même geste pour chaque autre logement, avec un nom au choix.
3. Ouvrir `https://recettes.smadja.dev/admin/manage/users`, cliquer la personne, choisir son foyer dans le champ
   « Utilisateur du foyer », puis « Mettre à jour ».
4. Chaque personne relie « Mes applications » de nouveau et accepte.

Libellés lus dans le code de Mealie ; écran réel NOT_TESTED. Avant l'étape 3, vérifier qui a créé les listes et les
menus communs : ils suivent leur créateur, et l'ancien foyer ne les voit plus. Rien n'est supprimé ; remettre la
personne dans le foyer les ramène. Un compte nouveau reste sans assistant jusqu'à l'étape 3.

### Mise en service

- Argo CD synchronise à part external-secrets, les politiques, authentik, mealie et mcp-gateway : l'ordre entre eux n'est
  pas garanti. mcp-gateway peut rester en échec après 3 essais ; relancer alors sa synchronisation, une fois les autres
  à jour. Sans graine, seules les recettes sont fermées.
- Preuve, NOT_TESTED avant la mise en service : réveil de Mealie par `mealie-assistant`, deux personnes de deux foyers
  lisent chacune le sien, une connexion ancienne ne voit plus les outils de recettes.
- Couper : retirer la cible `recettes` de la route.
- Retour arrière : une fois les personnes séparées, ne pas faire de revert. Il redonnerait à tous le foyer du compte
  technique. Couper la cible `recettes` à la place.
- Rotation : renommer l'ExternalSecret source
  `mealie-assistant-seed` (`--r2`), comme pour la santé.
- À retirer dans une PR à part : `mcp-gateway-famille-mealie`, la clé `APP_MCP_GATEWAY_FAMILY_MEALIE_TOKEN` et le compte
  `assistant`. Garder la clé Doppler jusqu'à cette PR : l'ancien ExternalSecret la lit encore.
- Route de l'agent du propriétaire (`paul-agent`) et connecteur Recettes ci-dessous : inchangés. Chacun lit le foyer du
  compte dont la clé est utilisée.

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

## Écritures : « Ma cuisine » (30/12/2026)

La route `/cuisine/mcp` (client `mcp-cuisine`, portée `cuisine`) ne demande plus de clé collée (D-2026-12-28-03). Elle
reprend la clé calculée de « Mes applications » : la passerelle calcule `sha256(graine:mealie:adresse signée)`, le
traducteur du pod de Mealie la change en jeton d'une minute du compte, et Mealie applique ses droits et son foyer.
Le traducteur admet, en plus des cinq lectures, sept écritures par une liste fermée de méthodes et de chemins : recette
(`POST /recipes` : nom seul, puis `PATCH /recipes/{slug}` pour le texte ; pas d'import par adresse : Mealie irait chercher une adresse choisie par le modèle), menu (`POST /households/mealplans`), listes de courses
(`POST` listes, articles, recette versée à une liste ; `PUT` d'un article). Jamais de `DELETE`, de compte, de foyer ni
d'import d'adresse. Corps JSON de 64 Ko au plus. La base reste ouverte en lecture seule.
Preuves : `tests/harness/mealie-assistant-test.sh` et `tests/harness/mcp-gateway-contract-test.sh` (STATIC).
RUNTIME NOT_TESTED : essai à deux comptes (`tests/e2e/essai-deux-comptes.mjs`, cible `cuisine`).
Retour arrière : revenir sur la fusion ; les jetons collés de l'ancienne route ne servent plus et se suppriment dans Mealie.

Création d'une recette (30/12/2026) : `createRecipe` crée une recette vide à partir de son nom et rend son identifiant ; `updateRecipe` y met ensuite le texte (Mealie attend un nom seul sur `POST /recipes`, pas le corps de l'ancien outil). Pas d'import par adresse.
Partage (RUNTIME, fil Mac, 30/12) : les recettes sont communes à tout le groupe Mealie, donc l'assistant de chacun lit et change les recettes de tous ; le menu et les listes de courses sont propres au foyer, et deux comptes d'un même foyer les partagent. Séparer les foyers si ce partage n'est pas voulu. Les arguments des outils sont imbriqués (`path`, `query`, `body`) ; leurs descriptions le disent.
