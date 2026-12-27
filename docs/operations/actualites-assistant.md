# Ses actualités Miniflux dans « Mes applications »

L'assistant d'une personne liste **ses** flux et catégories, cherche et lit **ses** articles. Il ne modifie rien. La
personne ne crée et ne colle aucune clé.

## Qui a accès

Toute personne qui a Miniflux dans ses applications (groupe `family`). Aucun groupe d'accord, aucun geste de Paul.

1. Elle s'est connectée une fois à `actualites.smadja.dev` (son compte Miniflux existe alors).
2. Elle relie « Mes applications » dans son assistant (déjà reliée : elle retire le serveur et l'ajoute de nouveau) et
   accepte la page de consentement, qui nomme la lecture et l'envoi au fournisseur du modèle.

Une connexion faite avant ce changement ne porte pas la portée `actualites` : rien ne s'ouvre sans nouveau
consentement. Pour arrêter : retirer « Mes applications ». Un compte administrateur Miniflux n'a jamais de jeton.

## Mécanisme

| Pièce | Rôle |
|---|---|
| `Password` + `ExternalSecret` `miniflux-assistant-seed` | Graine de 48 caractères, faite dans le cluster |
| store `k8s-miniflux` | Copie de la graine vers `mcp-gateway`, ce seul Secret |
| CronJob `miniflux-assistant` (toutes les 10 min) | Inscrit `sha256` du jeton `sha256(graine:miniflux:sujet)` |
| rôle PostgreSQL `miniflux_assistant` | Quelques colonnes de `users` et `api_keys`, rien d'autre |
| route `/famille/demandes/mcp`, cible `actualites` | Même calcul depuis le sujet signé, en-tête `X-Auth-Token` |

Le sujet est le même dans les deux clients Authentik (`sub_mode: hashed_user_id`) : c'est l'identifiant du compte
Miniflux, que la personne ne peut pas modifier. La passerelle exige l'application `miniflux`, la portée `actualites`,
un sujet de 64 caractères et une graine d'au moins 32. Il n'y a aucun compte de repli.

Le jeton Miniflux peut écrire et lire les réglages. La liste fermée de la passerelle (quatre `GET`) et le filtre des
champs sont la barrière. Le jeton ne sort pas du cluster.

La tâche ne touche que les jetons datés du 1er janvier 2000. Une clé créée par la personne n'est jamais remplacée ; si
elle porte le nom « Assistant (Mes applications) », l'assistant n'a pas accès. La tâche supprime d'abord les jetons
orphelins (compte délié, lien passé à un autre compte, administrateur). Un compte en échec n'arrête pas les autres.

## Pannes et rotation

- Nouveau compte : accès au plus 10 minutes après la première connexion à Miniflux.
- Tâche en échec « schema Miniflux inattendu » : une montée de version a changé les tables. Rien n'est écrit.
- Actualités absentes après le premier déploiement : vérifier l'ExternalSecret `mcp-gateway-miniflux-assistant`, puis
  redémarrer la passerelle (la graine est lue au démarrage).
- Tous les jetons : supprimer le Secret `miniflux-assistant-seed` du namespace `miniflux`, synchroniser les
  ExternalSecret `miniflux-assistant-seed` puis `mcp-gateway-miniflux-assistant`. La passerelle redémarre seule, la
  tâche remplace les jetons au passage suivant.

## Mise à jour de Miniflux

`tests/harness/miniflux-assistant-test.sh` échoue si la version change : relire `api_keys`, l'authentification de l'API
et le lien OIDC. Avec `MINIFLUX_BIN`, il joue les migrations et l'API réelles.
