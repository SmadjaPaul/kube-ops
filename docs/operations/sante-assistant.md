# « Ma santé » : sa santé (SparkyFitness) lue par son assistant

L'assistant d'une personne lit **ses** repas, son activité, son poids et ses mesures. La route n'offre aucune écriture.
La personne ne crée et ne colle aucune valeur.

Une clé dormante existe pour **chaque** compte ordinaire de `family` relié à SparkyFitness, même sans « Ma santé ». Sa
valeur n'est écrite nulle part et aucun assistant ne l'utilise tant que la personne n'a pas accepté le consentement.

## Qui a l'accès

1. L'application SparkyFitness est dans ses applications Authentik (groupe `family`).
2. Elle s'est connectée une fois à `fitness.smadja.dev` avec Authentik.
3. Elle ajoute « Ma santé » dans son assistant et accepte la page de consentement, qui nomme les données de santé et
   leur envoi au fournisseur du modèle (MiniMax).

Dans Rakazo : https://ai.smadja.dev/app?mcp, « Ajouter un serveur », nom « Ma santé », « Moi uniquement » si
« Disponible pour » s'affiche, URL https://mcp.smadja.dev/sante/mcp, « Ajouter un serveur », « Connecter OAuth »,
accepter.

C'est une connexion à part de « Mes applications » : la refuser ou la retirer ne change rien d'autre. Il n'y a pas de
groupe d'accord. Retirer l'application SparkyFitness ferme l'accès au plus tard à l'expiration du jeton (5 min).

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
| CronJob `sparkyfitness-assistant-keys` | Inscrit `base64url(sha256(valeur))`, ligne `assistant-lecture-<compte>`, mention amont `read` (voir « Limites de la clé ») |
| Correspondance Authentik `MCP gateway: health reading` | Portée `sante`, revendication `sante: true` |
| Application Authentik « Ma santé » (`mcp-sante`) | Audience et consentement propres, réservée à Paul (`hermes-engineering-owner`), pas aux proches (PRD-256) |
| route `/sante/mcp` | `valeur = "sfassistant_" + sha256(graine:sparkyfitness:sujet)`, sujet signé par Authentik |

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

## Limites de la clé

La mention `read` de SparkyFitness 1.13.2 **n'est pas** une lecture seule : `utils/apiKeyScope.ts` laisse passer tout
`GET`, et `GET /api/auth/list-sessions` rend les jetons de session, qui valent le compte entier (écriture, clé
complète). Une clé « read » créée par une personne a la même faiblesse. La lecture seule de « Ma santé » vient donc de
nos barrières :

- la passerelle n'offre que cinq outils de lecture et ne remet la clé à personne ;
- Cilium L7 : la passerelle n'atteint que `/mcp` sur le serveur (`networkpolicy.yaml`) ;
- le proxy `sparkyfitness-frontend`, seul accès public, refuse toute clé `sfassistant_` (`frontend-guard.yaml`).

Le même garde refuse, pour les clés créées par les personnes :

| Chemin | Ce qu'il rend | Refus |
|---|---|---|
| `/api/auth/list-sessions` | jetons de session | toujours (aucune interface ne l'appelle) |
| `/api/external-providers/<id>` et `/user/<id>` | clés des fournisseurs, déchiffrées | en lecture avec une clé API (tout sauf la liste et `types`) |
| `/api/admin/*` | administration, sauvegarde de toute la base | avec une clé API |

Restent lisibles avec une clé « read » personnelle : les données de santé, les identifiants `app_id` des fournisseurs
(`/api/external-providers`), la liste des clés (sans valeur). Cette liste vient d'un balayage des `GET` de 1.13.2, pas
d'une preuve d'exhaustivité : le refaire à chaque changement de version.

## Couper et faire tourner

- Une personne : elle retire « Ma santé » de son assistant. L'assistant n'utilise plus son jeton, mais Authentik garde
  le consentement (4 semaines : une nouvelle liaison passe sans la page) et le jeton de renouvellement (30 jours,
  valable chez qui le détient). Pour les révoquer, dans l'administration d'Authentik, « Directory », « Users », la
  personne : supprimer le consentement « Ma santé » et les jetons de renouvellement OAuth de `mcp-sante` (libellés
  NOT_TESTED). Les jetons d'accès émis expirent en 5 minutes. Retirer l'application SparkyFitness ferme aussi l'accès
  en 5 minutes.

**Coupure d'urgence de tous les accès** (identité admin, effet en quelques secondes ; la tâche ne réactive jamais une
ligne désactivée) :

```bash
just kubectl -n wellness exec "$(just kubectl -n wellness get pod -o name \
  -l cnpg.io/cluster=sparkyfitness-db,cnpg.io/instanceRole=primary)" -c postgres -- \
  psql -d sparkyfitness -c "UPDATE api_key SET enabled = false WHERE starts_with(id, 'assistant-lecture-')"
```

(`just kubectl` depuis homelab-infra.) La tâche inscrit encore un compte relié après la coupure : retirer ensuite par
PR la route `sante` et le CronJob.

**Après une fuite** (graine, valeur de clé ou jeton de session) :

1. Coupure d'urgence ci-dessus.
2. Rotation de la graine, ci-dessous.
3. Pour les comptes concernés, supprimer sessions et clés API (les personnes se reconnectent et recréent leurs clés) :
   `DELETE FROM session WHERE user_id = '<uuid>';` et `DELETE FROM api_key WHERE reference_id = '<uuid>';`. Vérifier
   aussi les clés créées récemment : `SELECT reference_id, name, created_at FROM api_key ORDER BY created_at DESC;`
4. Rouvrir : `DELETE FROM api_key WHERE starts_with(id, 'assistant-lecture-')` ; la tâche recrée les lignes.

Rotation de la graine. Supprimer le Secret ne sert à rien : avec `refreshPolicy: CreatedOnce` et
`creationPolicy: Orphan`, ESO ne le recrée pas (`secrets-generated-runbook.md`, « Loss of a generated Secret »). La
rotation se fait par renommage, dans Git :

1. Dans `k8s/optional/sparkyfitness/assistant-seed.yaml`, renommer l'ExternalSecret **source**
   `sparkyfitness-assistant-seed` en `sparkyfitness-assistant-seed--r2` (puis `--r3`…), en gardant
   `target.name: sparkyfitness-assistant-seed`. Le `Password` peut garder son nom. PR, fusion, synchronisation : ESO
   génère une nouvelle valeur et met à jour le Secret en place.
2. La copie vers `mcp-gateway` suit (1 h au plus) et la passerelle redémarre (Reloader).
3. La tâche remplace les empreintes au passage suivant (5 min). Entre les deux, la santé répond « indisponible ».

Au premier déploiement, la passerelle peut démarrer avant la graine (la source n'existe pas encore) : seule la santé
est fermée. Son Secret est créé d'abord sans la graine (`assistant-seed-slots.yaml`) ; quand External Secrets y fusionne la
graine, Reloader voit la mise à jour et redémarre la passerelle, sans geste. La reprise d'External Secrets après des
échecs peut prendre plusieurs minutes. Même mécanisme pour les graines de Documents et d'Actualités.

**Migration de Documents et d'Actualités.** Les Secrets `mcp-gateway-paperless-assistant` et
`mcp-gateway-miniflux-assistant` existent en production. Ils ne changent pas : leurs ExternalSecrets restent tels quels.
La passerelle lit désormais `mcp-gateway-<app>-seed`, créé puis rempli avant son Deployment (vagues -3, -2, -1) avec la
même graine : un seul redémarrage, celui du changement de manifeste, et les accès restent les mêmes. Une graine vide ou
absente ferme la route (32 caractères exigés). Retrait des deux anciennes copies : PR à part. Si la nouvelle copie
échoue à ce passage, Documents ou Actualités reste fermé jusqu'à sa réussite, qui redémarre la passerelle.
Ordre réel dans le cluster : NOT_TESTED.

## Si la tâche échoue

Aucun nouveau compte n'est ouvert et une ligne devenue invalide peut rester. L'alerte `KubeJobFailed` (warning,
enquête automatique, pas critique) se déclenche après 15 min : le CronJob garde cinq Jobs échoués pour cela.

## Mise à jour de SparkyFitness

`tests/harness/sparkyfitness-assistant-test.sh` échoue si la version change. Relire alors : le plugin `apiKey`
(`auth.ts`, format haché), `middleware/authMiddleware.ts`, `ai/mcp/toolAccess.ts`, les cinq outils (filtre
`user_id`) et la RLS. La tâche s'arrête sans rien écrire si les colonnes changent.
