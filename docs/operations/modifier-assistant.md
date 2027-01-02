# « Modifier mes applications » : les écritures de l'assistant d'un proche

L'assistant d'une personne change le classement de **ses** documents Paperless et l'état de **ses** articles Miniflux.
C'est une connexion à part de « Mes applications ». Elle est **éteinte** tant que la personne ne l'ajoute pas. La personne
ne crée et ne colle aucune clé.

## Qui a accès

Le groupe `family`. Aucun nouveau groupe, aucun geste de Paul.

1. Elle s'est connectée une fois à `documents.smadja.dev` et à `actualites.smadja.dev`.
2. Elle ouvre https://ai.smadja.dev/app?mcp, « Ajouter un serveur », nom « Modifier mes applications », « Moi
   uniquement » si « Disponible pour » s'affiche, URL https://mcp.smadja.dev/modifier/mcp, « Ajouter un serveur »,
   « Connecter OAuth », lit la page et accepte.

Pour arrêter : retirer « Modifier mes applications ». « Mes applications » ne change pas. Pour couper aussi côté serveur :
retirer son consentement et ses jetons pour cette application dans Authentik (effet en 5 minutes au plus).

## Ce que l'assistant peut faire

| Application | Outils | Limite |
|---|---|---|
| Documents | lire : `get_document` (titre, date, classement, « modifiable »), `list_tags`, `list_correspondents`, `list_document_types` | jamais le texte, le propriétaire ni les droits |
| Documents | `update_document` | `title`, `created`, `correspondent`, `document_type`, `tags` (1 à 20), aucune valeur vide ou nulle |
| Documents | `create_document_note`, `create_tag`, `create_correspondent`, `create_document_type` | un texte ou un nom seul |
| Actualités | `updateEntries` | lu, non lu, favori ; 20 articles au plus |

30 écritures et 120 lectures par personne et par heure.

Volontairement absent : suppression, corbeille, partage, propriétaire, envoi par courriel, dépôt de fichier, texte OCR,
champs personnalisés, chemin de stockage, règles de classement automatique, modification en masse, renommage d'une
étiquette, d'un correspondant ou d'un type (il change pour toutes les personnes qui le voient), outil web.

## Quels documents changent

Paperless applique les droits du compte de la personne. Elle peut modifier :

- ses documents ;
- les documents qu'on lui a partagés **en modification** (le propriétaire voit le changement) ;
- les documents **sans propriétaire** : tout compte `family` peut les modifier. Un document créé sans propriétaire revient
  au propriétaire de l'instance (`agent-share.yaml`) ; il n'en existe que si quelqu'un retire le propriétaire.

Un document partagé en lecture seule, ou celui d'un autre, est refusé par Paperless. La réponse est un texte fixe.

`tags` remplace la liste des étiquettes : une étiquette omise est retirée du document. Une note ne se supprime pas par
cette connexion. Aucun outil n'annule un changement. Un proche ne peut pas voir l'ancienne valeur ni annuler seul :
l'historique Paperless demande `auditlog.view_logentry`, que le groupe n'a pas (`agent-share.yaml`). Il demande à Paul.

## Avant de déployer

Lister les workflows Paperless à déclencheur de modification (« Document mis à jour ») et vérifier leurs actions : une
écriture de l'assistant les lance. Une action de partage, de droits, de courriel ou de webhook dépasserait cette connexion.

## Limites

Un texte caché dans un document ou un article peut pousser l'assistant à écrire. Un contenu lu (par « Mes applications »
par exemple) peut être recopié dans un titre, une note ou un nom d'étiquette d'un document partagé, donc visible par
d'autres. Un titre, une note ou un nom sans aucun caractère visible est refusé ; des caractères invisibles mêlés à un
texte visible passent.

## Demande d'accord dans l'assistant

La passerelle annonce `readOnlyHint: false` sur chaque écriture. Vérifié dans le code de Rakazo v0.43.0
(`action-approval.ts`, `run-tool-gate.ts`), pas en exécution :

| Mode (Paramètres, Approbations) | Effet sur une écriture |
|---|---|
| « Demander » | une carte à chaque appel |
| « Auto » (mode par défaut) | un modèle d'approbation décide ; il peut laisser passer sans carte. S'il échoue : carte |
| « Ne jamais demander » | exécuté sans carte |

À partir de v0.50.0, une lecture **avec arguments** compte aussi comme une action : carte en « Demander », modèle d'approbation
en « Auto ». Détail : [montée vers v0.50.0](rakazo-plt-985.md#ce-qui-change-pour-lusage).

La personne peut choisir « Toujours autoriser » sur une carte. **L'annotation n'impose donc pas l'accord en mode Auto.**
Rien, côté passerelle, ne peut l'imposer. La page de consentement le dit, pour les documents et pour les articles.

## Mécanisme

| Pièce | Rôle |
|---|---|
| Application Authentik `mcp-modifier` | Audience et consentement propres, liée à `family` |
| Portée `documents` | adresse signée, clé du compte Paperless |
| Portée `modifier_documents` | revendication `modifier_documents: true`, exigée par les outils de Documents |
| Portée `modifier_actualites` | revendication `modifier_actualites: true`, exigée par `updateEntries` |
| route `/modifier/mcp` | mêmes graines et mêmes calculs que « Mes applications » ; aucune clé du propriétaire |

Les jetons Paperless et Miniflux sont ceux de [documents-assistant.md](documents-assistant.md) et
[actualites-assistant.md](actualites-assistant.md) : mêmes rotations, mêmes révocations. Aucun changement de réseau, de
DNS ni de secret. La passerelle charge les clés de `mcp-modifier` au démarrage : l'application Authentik doit exister
avant (sinon le nouveau pod attend, l'ancien sert).

## Retour arrière

Revert de la PR : la route disparaît. Les blueprints ne suppriment pas les objets : retirer ensuite l'application et le
fournisseur `mcp-modifier` et les deux portées par `state: absent`. Les changements déjà faits dans les documents et les
articles restent.

## Preuve

`tests/harness/mcp-gateway-contract-test.sh` (`play_modifier`, vraie passerelle avec `AGENTGATEWAY_BIN`, amonts factices).
Paperless, Miniflux, Authentik et Rakazo réels : NOT_TESTED.
