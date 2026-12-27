# Ses documents Paperless dans « Mes applications »

L'assistant d'une personne cherche et lit **ses** documents Paperless. Il ne modifie rien. La personne ne crée et ne
colle aucune clé.

## Qui a accès

Toute personne qui a Paperless dans ses applications (groupe `family`). Aucun groupe d'accord, aucun geste de Paul.
C'est la personne qui décide, en reliant « Mes applications » à son assistant :

1. Elle s'est connectée une fois à `documents.smadja.dev` (son compte Paperless existe alors).
2. Elle relie « Mes applications » dans son assistant (déjà reliée : elle retire le serveur et l'ajoute de nouveau). La page de consentement Authentik dit que l'assistant pourra lire
   ses documents et que ce qu'il lit part chez le fournisseur du modèle (MiniMax).

Une connexion faite avant ce changement ne porte pas la portée `documents` : Documents reste absent tant que la
personne ne relie pas de nouveau et n'accepte pas la page.

## Arrêter

La personne délie « Mes applications » dans son assistant. L'assistant n'utilise plus son jeton. Pour couper aussi côté
serveur : retirer son consentement et ses jetons pour « Mes applications » dans Authentik ; les lectures s'arrêtent au
plus tard 5 minutes après (durée du jeton d'accès). Sans ce retrait, le jeton de rafraîchissement reste valable 30 jours
chez qui le détient. Perdre Paperless (sortie de `family`) coupe en 5 minutes au plus.

## Ce que la personne doit savoir

- L'assistant lit les documents que Paperless montre à son compte : les siens, ceux partagés avec elle et ceux sans
  propriétaire.
- Son profil Paperless montre ce jeton. Qui le détient peut aussi écrire sur son compte : ne pas le copier ailleurs.
  L'assistant ne le reçoit pas.
- Le texte lu part chez le fournisseur du modèle de son assistant.

## Mécanisme

| Pièce | Rôle |
|---|---|
| `Password` + `ExternalSecret` `paperless-assistant-seed` | Graine de 48 caractères, faite dans le cluster |
| store `k8s-paperless` | Copie de la graine vers `mcp-gateway`, ce seul Secret |
| `agent_share/assistant.py` (Paperless) | Jeton = 40 premiers caractères de `sha256(graine:paperless:adresse)` |
| route `/famille/demandes/mcp`, cible `documents` | Même calcul depuis l'adresse signée par Authentik |

La passerelle exige à chaque appel : application `paperless`, adresse dans le jeton (portée `documents`),
graine d'au moins 32 caractères. Il n'y a aucun compte de repli.

Le jeton Paperless peut écrire. La liste fermée de la passerelle (`query_documents`, `get_document_content`) est la
barrière. L'assistant ne reçoit pas le jeton.

L'adresse n'entre dans le jeton que si la personne ne peut pas la changer elle-même dans Authentik et si aucun autre
compte ne la porte. Sinon l'accès reste fermé.

Un jeton de l'assistant est retiré dès que le compte perd son lien Authentik, en a deux, devient administrateur ou est
désactivé. Jamais de jeton pour un administrateur Paperless. Un jeton créé par la personne dans Paperless n'est pas remplacé :
l'assistant n'a alors pas accès.

Le jeton est créé à la première connexion à Paperless, et à chaque démarrage de Paperless (les comptes existants
reçoivent le leur à ce démarrage). Il existe pour chaque compte actif non administrateur, qu'elle ait relié son assistant ou non : sans la
graine et sans son consentement, personne ne peut le présenter. Un compte promu administrateur ou désactivé perd son jeton à
l'enregistrement.

Journal Paperless, sans aucune valeur : `jetons de l'assistant : N provisionnés` ou `graine absente ou trop courte`.

## Rotation et révocation

- Une personne : voir « Arrêter ». Pour détruire son jeton Paperless, le supprimer dans l'administration de Paperless
  (il est recréé au démarrage suivant).
- Tous les jetons : supprimer le Secret `paperless-assistant-seed` du namespace `paperless`, forcer la synchronisation
  de l'ExternalSecret `paperless-assistant-seed`, redémarrer Paperless, puis forcer la synchronisation de
  `mcp-gateway-paperless-assistant`. La passerelle redémarre seule (Reloader).
- Tout fermer : retirer la cible `documents` de la route et `assistant.py` de Paperless, puis supprimer les jetons datés
  du 1er janvier 2000.

## Mise à jour de Paperless ou d'agentgateway

`tests/harness/paperless-assistant-test.sh` échoue si la version de Paperless change : relire alors le modèle `Token`,
les classes d'authentification et `SocialAccount`, puis mettre la version à jour dans le test.
