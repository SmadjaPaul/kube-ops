# Ses actualités Miniflux dans « Mes applications »

L'assistant d'une personne liste **ses** flux et catégories, cherche et lit **ses** articles. Cette connexion ne modifie
rien (marquer les articles est une connexion à part : [modifier-assistant.md](modifier-assistant.md)). La personne ne crée
et ne colle aucune clé.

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
| rôle PostgreSQL `miniflux_assistant` | Peut inscrire ou supprimer une clé d'API pour **tout** compte (voir plus bas) |
| route `/famille/demandes/mcp`, cible `actualites` | Même calcul depuis le sujet signé, en-tête `X-Auth-Token` |

Le sujet est le même dans les deux clients Authentik (`sub_mode: hashed_user_id`) : c'est l'identifiant du compte
Miniflux, que la personne ne peut pas modifier. La passerelle exige l'application `miniflux`, la portée `actualites`,
un sujet de 64 caractères et une graine d'au moins 32. Il n'y a aucun compte de repli.

Le jeton Miniflux peut écrire et lire les réglages. La liste fermée de la passerelle (quatre `GET`) et le filtre des
champs sont la barrière. Le jeton ne sort pas du cluster.

**Pouvoir du rôle `miniflux_assistant`.** Il peut inscrire ou supprimer une clé d'API pour tout compte Miniflux,
administrateur compris : qui détient son mot de passe peut donc prendre n'importe quel compte par l'API, ou couper les
lecteurs d'une personne. La tâche limite ce qu'elle fait, pas ce que le rôle permet. Il ne lit ni les articles ni les
mots de passe ; il lit l'identifiant de connexion, le drapeau administrateur et les empreintes des clés.

La tâche ne touche que les jetons datés du 1er janvier 2000. Une clé créée par la personne n'est jamais remplacée ; si
elle porte le nom « Assistant (Mes applications) », l'assistant n'a pas accès. La tâche supprime d'abord les jetons
orphelins (compte délié, lien passé à un autre compte, administrateur). Un compte en échec n'arrête pas les autres.

## Pannes et rotation

- Nouveau compte : accès au plus 10 minutes après la première connexion à Miniflux.
- Tâche en échec « schema Miniflux inattendu » : une montée de version a changé les tables. Rien n'est écrit.
- Actualités absentes après le premier déploiement : vérifier l'ExternalSecret `mcp-gateway-miniflux-seed`. Quand il
  aboutit, Reloader redémarre la passerelle sans geste (`assistant-seed-slots.yaml`).
- Après la fusion : vérifier que `app-mcp-gateway` est `Synced` au commit fusionné. Sinon (la copie de la graine
  attend le store ou la source, posés par d'autres applications), relancer sa synchronisation.

## Changer la graine (tous les jetons)

Supprimer le Secret ne sert à rien : avec `refreshPolicy: CreatedOnce` et `creationPolicy: Orphan`, ESO ne le recrée pas
(`secrets-generated-runbook.md`, « Loss of a generated Secret »). La rotation se fait par renommage, dans Git :

1. Noter le repère, en lecture sur la base `miniflux` (superutilisateur) :
   `SELECT max(id) FROM api_keys WHERE description = 'Assistant (Mes applications)' AND created_at = '2000-01-01 00:00:00+00';`
2. Dans `k8s/applications/catalog/miniflux/assistant.yaml`, renommer l'ExternalSecret **source**
   `miniflux-assistant-seed` en `miniflux-assistant-seed--r2` (puis `--r3`…), en gardant
   `target.name: miniflux-assistant-seed`. Le `Password` peut garder son nom. PR, fusion, synchronisation : ESO génère
   une nouvelle valeur et met à jour le Secret en place.
3. Rien d'autre à changer, parce que le nom du Secret ne change pas : Role `eso-k8s-miniflux-reader`, garde Kyverno
   `eso-k8s-store-guard` et `repo-contract.yaml`, store `k8s-miniflux`, copie `mcp-gateway-miniflux-seed`, CronJob
   `miniflux-assistant`.
4. La copie vers `mcp-gateway` suit en une heure au plus (la passerelle redémarre seule, Reloader). Pour ne pas
   attendre, forcer la synchronisation de cet ExternalSecret. Le CronJob lit la nouvelle graine au passage suivant.
   Entre les deux, Actualités est fermée, jamais ouverte avec une mauvaise clé.
5. Vérifier, sans lire de valeur : le dernier Job `miniflux-assistant` est réussi et postérieur à la mise à jour du
   Secret ; la requête suivante rend `0` (aucune ancienne clé), avec le repère de l'étape 1 :
   `SELECT count(*) FROM api_keys WHERE description = 'Assistant (Mes applications)' AND created_at = '2000-01-01 00:00:00+00' AND id <= <repère>;`
   Puis un essai réel : une personne reliée lit ses actualités.

## Révoquer en urgence

L'API de Miniflux est joignable à `actualites.smadja.dev` : fermer la passerelle ne révoque pas une clé sortie du
cluster. Il faut la retirer de la base. Gestes de Paul ou d'un agent admin mandaté :

1. Fusionner `suspend: true` sur le CronJob `miniflux-assistant` (un changement à la main serait annulé par Argo CD) et
   vérifier qu'aucun Job ne tourne.
2. En superutilisateur sur la base `miniflux` :
   `DELETE FROM api_keys WHERE description = 'Assistant (Mes applications)' AND created_at = '2000-01-01 00:00:00+00';`
   L'effet est immédiat. Les clés créées par les personnes restent.
   Une clé sortie du cluster permet aussi d'en créer d'autres sur le même compte, sous un autre nom : lister toutes les
   clés récentes, `SELECT id, user_id, description, created_at, last_used_at FROM api_keys ORDER BY created_at DESC;`,
   vérifier avec la personne celles qu'elle ne reconnaît pas et les supprimer (`DELETE FROM api_keys WHERE id = <id>;`).
3. Si la graine ou le mot de passe du rôle a fui, la changer (ci-dessus ; pour le rôle, « Database role passwords » du
   runbook) avant de retirer `suspend`. Sinon la tâche réinscrit les mêmes clés.

Une seule personne : elle délie « Mes applications » ; consentement et jetons retirés dans Authentik, les lectures par
la passerelle s'arrêtent en 5 minutes au plus.

## Mise à jour de Miniflux

`tests/harness/miniflux-assistant-test.sh` échoue si la version change : relire `api_keys`, l'authentification de l'API
et le lien OIDC. Avec `MINIFLUX_BIN`, il joue les migrations et l'API réelles.
