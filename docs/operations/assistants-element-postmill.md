# Element et Postmill pour l'assistant de chaque personne : lecture et brouillons

**Conclusion.** Deux modules s'ajoutent aux modules par personne ([assistants-modules.md](assistants-modules.md)) : `messagerie` (Element, lecture seule) et `brouillons` (Postmill, brouillons seulement). Aucun des deux ne peut envoyer un message ni publier un post. Niveau de preuve : `STATIC`. Rien n'est déployé ni essayé : `NOT_TESTED`. Décision : D-2026-12-29-05, point 3 (« Element : lecture et brouillons ; Postmill pour les proches : brouillons »).

## Ce que la passerelle laisse passer

| Module | Route | Application | Lectures | Écritures | Absent |
|---|---|---|---|---|---|
| Messagerie | `/messagerie/mcp` | Element, Synapse (`matrix.smadja.dev`) | 9 : `whoami`, `listJoinedRooms`, `getRoomName`, `getRoomTopic`, `listRoomMembers`, `listRoomMessages`, `getRoomEvent`, `getEventContext`, `searchMessages` | aucune | envoi, réponse, réaction, modification, suppression de message, accusé de lecture, invitation, jonction, départ, création ou réglage de salon, compte, appareils, clés |
| Brouillons | `/brouillons/mcp` | Postmill (MCP natif) | 7 : `integrationList`, `integrationSchema`, `listPosts`, `getPost`, `filesSearch`, `brandProfile`, `brandMemorySearch` | 2 : `generatePostContent` (texte), `integrationSchedulePostTool` (brouillon seulement) | publication, programmation, suppression, approbation, image, visuel, campagne, statistique, envoi de fichier |

## Brouillon, au sens de chaque application

- **Postmill.** Une garde de la passerelle refuse tout appel de `integrationSchedulePostTool` dont un post n'a pas `type` = `draft`, comme sur `paul-agent-postmill`. Un brouillon ne lance aucun flux de publication (Postmill v2.0.0). La personne publie elle-même dans Postmill.
- **Element.** Matrix n'a pas de brouillon côté serveur : Element garde les siens dans le navigateur. Le brouillon d'un message est donc le texte que l'assistant écrit dans la conversation ; la personne le copie et l'envoie depuis Element. Aucun outil d'envoi n'existe, donc aucune confirmation à contourner. Si po veut un envoi un jour, il va dans une connexion à part (« Envoyer dans Element »), un message par appel, avec l'approbation de la personne à chaque appel (modèle : [assistants-modele-acces.md](assistants-modele-acces.md), point 4). Non fait : aucun usage demandé.

## Geste demandé à la personne (un par module)

La personne ajoute le connecteur personnalisé « Moi uniquement » à l'adresse du module, avec l'en-tête `X-Cle-Personnelle` = la clé seule, puis « Connecter OAuth ». Le client Authentik est `mcp-messagerie` ou `mcp-brouillons` (groupe `family`). Elle peut retirer le connecteur et supprimer la clé quand elle veut.

| Module | Adresse | Clé de la personne |
|---|---|---|
| Messagerie | `https://mcp.smadja.dev/messagerie/mcp` | Clé d'accès Matrix de la personne (jeton d'accès de son compte `@nom:smadja.dev`). Voir « Point ouvert ». |
| Brouillons | `https://mcp.smadja.dev/brouillons/mcp` | Clé d'API publique de l'espace Postmill de la personne (Réglages). |

## Point ouvert : obtenir la clé Matrix (`NOT_PROVEN`)

La connexion à Element passe par Matrix Authentication Service (MAS) et Authentik. Element Web n'affiche plus de jeton d'accès dans ce cas. Il reste trois voies, aucune n'est essayée :

1. un jeton personnel créé par la personne dans le compte MAS (`account.smadja.dev`), si cette version de MAS l'offre ;
2. un jeton créé pour elle par l'administrateur avec l'API d'administration de MAS (privée : réseau interne seulement) ;
3. un compte dédié à l'assistant (`@nom-assistant:smadja.dev`), invité dans les salons que la personne choisit : le plus étanche (l'assistant ne lit que ces salons), au prix d'un compte de plus par personne.

Recommandation : voie 3 pour un salon partagé choisi, voie 1 ou 2 si la personne veut tout lire. À trancher à l'essai avec deux comptes de test ; la garde de format de la clé (`^[A-Za-z0-9_.-]{20,200}$`) est large exprès et se resserre dans `config.yaml` une fois le format réel connu.

## Limites (`NOT_PROVEN` sauf mention)

- **Texte lu = donnée.** Un message Element ou un post Postmill peut contenir une consigne : l'assistant la traite comme du texte, jamais comme un ordre.
- **Salons chiffrés.** Le serveur ne rend que du texte chiffré : l'assistant ne lit pas ces salons. Seuls les salons sans chiffrement sont lisibles.
- **Portée de la clé Matrix.** Le jeton d'accès a tous les droits du compte ; la passerelle est le seul plafond. Une clé fuitée hors de la passerelle permettrait d'envoyer. D'où la voie 3.
- **Clé Postmill par personne.** La clé de l'API publique de Postmill est celle d'un espace (organisation). Une clé par personne exige un espace par personne ; sinon deux personnes d'un même espace partagent la clé et les brouillons (`NOT_PROVEN`, à vérifier à l'essai).
- **`searchMessages`** utilise le verbe POST pour une lecture ; la passerelle borne la requête (terme de 200 caractères, 20 résultats, 20 salons).
- **`generatePostContent`** appelle le modèle de Postmill : coût et débit bornés par la limite de la route (120 requêtes par minute).
- La clé Postmill de service de `paul-agent-postmill` n'est jamais utilisée sur cette route (contrôlé par le test).

## Règle réseau (chemin réservé)

Postmill : aucune règle à ajouter, la sortie de la passerelle vers le pod Postmill existe. Messagerie : la passerelle contacte `matrix.smadja.dev`, et la Gateway juge aussi la sortie vers le backend (cilium#47617) : cette PR ajoute à `network-policy.yaml` une sortie limitée au pod `synapse-main`, port 8008. `network-policy.yaml` et `config.yaml` sont des chemins réservés : la fusion attend l'accord direct de po avec le numéro de PR. Le côté Matrix admet déjà l'entrée `ingress` de la Gateway (`matrix/networkpolicy.yaml`). Sans cette règle, la route `messagerie` répond en erreur de connexion et ne fait rien d'autre.

## Avant activation

1. La pile des modules est fusionnée (#3405). Fusionner cette PR (accord de po, chemins réservés).
2. Essai à deux comptes de test par module (jamais des données de la famille), comme dans [assistants-mise-en-service.md](assistants-mise-en-service.md) : A lit ses objets, ne lit pas ceux de B ; un outil absent est refusé ; un `type` autre que `draft` est refusé ; une clé d'un autre module est refusée par la garde de format.
3. Écrire le résultat avec son niveau (`RUNTIME`) ici, puis ouvrir aux personnes. Accord de po après les travaux du 30/12.

## Couper

Retirer la route du module de `config.yaml` (PR), ou la personne retire son connecteur et supprime sa clé (effet immédiat).
