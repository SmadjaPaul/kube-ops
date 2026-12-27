# « Ma santé » : sa santé (SparkyFitness) lue par son assistant

L'assistant d'une personne lit **ses** repas, son activité, son poids et ses mesures. Il ne modifie rien. La personne
ne crée et ne colle aucune valeur.

## Qui a l'accès

1. L'application SparkyFitness est dans ses applications Authentik (groupe `family`).
2. Elle s'est connectée une fois à `fitness.smadja.dev` avec Authentik.
3. Elle ajoute « Ma santé » dans son assistant et accepte la page de consentement, qui nomme les données de santé et
   leur envoi au fournisseur du modèle (MiniMax).

Dans Rakazo : https://ai.smadja.dev/app?mcp, « Ajouter un serveur », nom « Ma santé », « Moi uniquement » si
« Disponible pour » s'affiche, URL https://mcp.smadja.dev/sante/mcp, « Ajouter un serveur », « Connecter OAuth »,
accepter.

C'est une connexion à part de « Mes applications » : la refuser ou la retirer ne change rien d'autre. Il n'y a pas de
groupe d'accord. Retirer l'application SparkyFitness ferme l'accès au plus tard à l'expiration du jeton (10 min).

Adresse : même hôte `mcp.smadja.dev` (HTTPRoute interne, tous chemins). Aucun changement DNS ni OpenTofu.

## Pas d'accès, volontairement

- Administrateur SparkyFitness (le propriétaire utilise sa propre route).
- Compte banni, compte relié à zéro ou à plusieurs identifiants Authentik, identifiant porté par deux comptes.
- Personne à qui un autre compte a ouvert ses données (partage familial). La base de SparkyFitness laisserait alors ce
  compte lire ces données : la ligne est retirée au passage suivant (5 min). Dans l'intervalle, les outils de la liste
  ne lisent que le compte du titulaire et n'acceptent ni identifiant ni nom.

## Mécanisme

| Pièce | Rôle |
|---|---|
| `Password` + `ExternalSecret` `sparkyfitness-assistant-seed` | Graine de 48 caractères, faite dans le cluster |
| store `k8s-wellness` | Copie de la graine vers `mcp-gateway`, ce seul Secret |
| CronJob `sparkyfitness-assistant-keys` | Inscrit `base64url(sha256(valeur))`, permission native `read`, ligne `assistant-lecture-<compte>` |
| Correspondance Authentik `MCP gateway: health reading` | Portée `sante`, revendication `sante: true` |
| Application Authentik « Ma santé » (`mcp-sante`) | Audience et consentement propres, liée à `family` |
| route `/sante/mcp` | `valeur = sha256(graine:sparkyfitness:sujet)`, sujet signé par Authentik |

Le sujet est celui que SparkyFitness enregistre à la connexion. Preuve dans les sources : les fournisseurs `mcp-sante` et
`sparkyfitness` sont en `sub_mode: hashed_user_id` ; Authentik 2026.11.0 rend alors `User.uid`,
`sha256("<id>-<install_id>")`, indépendant du fournisseur (`providers/oauth2/id_token.py`, `core/models.py`) ; le plugin
SSO de better-auth 1.7.27 enregistre `account_id` = `sub`. La personne ne peut pas le changer.

La passerelle charge les clés de `mcp-sante` au démarrage : au premier déploiement, l'application Authentik doit exister
(sinon le nouveau pod attend, l'ancien sert).

Outils : `sparky_get_food_diary`, `sparky_get_nutrition_summary`, `sparky_get_exercise_diary`,
`sparky_get_daily_exercise_totals`, `sparky_manage_checkin` (`get_biometrics_history` seulement).

Toute requête authentifiée met à jour la date de dernière connexion et crée, s'ils manquent, le profil et les objectifs
vides du compte (comportement de l'application).

La tâche se connecte avec le propriétaire des tables (`sparkyfitness-db-app`) : c'est un accès large, borné par le SQL
du ConfigMap et la NetworkPolicy.

La tâche retire et valide d'abord tout ce qui ne correspond plus au lien Authentik, puis inscrit compte par compte : un
échec n'arrête pas les autres, et la tâche finit en erreur.

## Couper et faire tourner

- Une personne : elle retire « Ma santé », ou retirer l'application. Une ligne désactivée par elle le reste.
- Tous : rotation de la graine, ci-dessous.
- Tout fermer : retirer la route `sante` et le CronJob, puis `DELETE FROM api_key WHERE id LIKE 'assistant-lecture-%'`.

Rotation de la graine. Supprimer le Secret ne sert à rien : avec `refreshPolicy: CreatedOnce` et
`creationPolicy: Orphan`, ESO ne le recrée pas (`secrets-generated-runbook.md`, « Loss of a generated Secret »). La
rotation se fait par renommage, dans Git :

1. Dans `k8s/optional/sparkyfitness/assistant-seed.yaml`, renommer l'ExternalSecret **source**
   `sparkyfitness-assistant-seed` en `sparkyfitness-assistant-seed--r2` (puis `--r3`…), en gardant
   `target.name: sparkyfitness-assistant-seed`. Le `Password` peut garder son nom. PR, fusion, synchronisation : ESO
   génère une nouvelle valeur et met à jour le Secret en place.
2. La copie vers `mcp-gateway` suit (1 h au plus) et la passerelle redémarre (Reloader).
3. La tâche remplace les empreintes au passage suivant (5 min). Entre les deux, la santé répond « indisponible ».

Au premier déploiement, si la passerelle a démarré avant la copie de la graine, la redémarrer (la route santé reste
fermée jusque-là, les autres non).

## Mise à jour de SparkyFitness

`tests/harness/sparkyfitness-assistant-test.sh` échoue si la version change. Relire alors : le plugin `apiKey`
(`auth.ts`, format haché), `middleware/authMiddleware.ts`, `ai/mcp/toolAccess.ts`, les cinq outils (filtre
`user_id`) et la RLS. La tâche s'arrête sans rien écrire si les colonnes changent.
