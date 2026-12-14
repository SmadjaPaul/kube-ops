# Comptes synthétiques E2E Authentik (PLT-57, PLT-176)

Source de vérité unique des comptes de test : usage, groupes, applications, secrets, rotation et limites.
Les autres documents renvoient ici.

**Règle** : réutiliser un compte existant. Ne créer aucun nouveau compte persistant.

## Quel compte utiliser

| Compte | Type | Usage | Groupes (blueprint et runtime) |
|---|---|---|---|
| `test-userready` | `internal`, login interactif | E2E général. Choix par défaut. | `family` |
| `e2e-user-secondary` | `internal`, login interactif | Second compte général (partage, refus entre deux utilisateurs). | `family` |
| `e2e-user` | `internal`, login interactif | Seulement si le test exige ses groupes en plus (Argo CD, Grafana, Home Assistant). | `family`, `dev`, `Home Assistant Users`, `Grafana Users`, `Open WebUI Users` |
| `agent-e2e` | `service_account`, jeton API | Service : crée et supprime les comptes temporaires. **Pas un login interactif** (mot de passe inutilisable). | `test-users` |

- Aucun de ces comptes n'est superuser. Les trois comptes interactifs sont dans `family` ; `agent-e2e` n'y est pas.
- Blueprints : `k8s/infrastructure/auth/authentik/extra/blueprints/qa-e2e-user.yaml` et `qa-agent-e2e.yaml`.
  `state: present` : chaque application du blueprint réécrit les attributs déclarés (groupes, mot de passe, clé du jeton).
- Aucun appareil MFA sur les trois comptes interactifs ; l'étape MFA est `not_configured_action: skip`.

## Applications accessibles

Calcul depuis les liaisons de groupe lues dans Authentik le 14/12/2026. Ce n'est pas une preuve de connexion.

| Compte | Applications (slugs) |
|---|---|
| `test-userready`, `e2e-user-secondary` | `bookorbit`, `cloudflare`, `grist`, `lasuite-docs`, `lasuite-docs-e2e`, `lasuite-drive`, `lasuite-drive-e2e`, `librechat`, `matrix-mas`, `mealie`, `miniflux`, `ntfy`, `paperless`, `polyfin`, `romm`, `rustical`, `searxng`, `sparkyfitness`, `stirling-pdf`, `sure`, `vikunja` |
| `e2e-user` | les mêmes, plus `argocd` (rôle `readonly`), `grafana` (rôle `Editor`), `home-assistant` |
| `agent-e2e` | aucune |

Les rôles Argo CD et Grafana viennent des valeurs Git. Les quatre comptes n'ont pas accès, faute de groupe, à
`immich`, `karakeep`, `pinepods`, `opencode` ou `kubectl`. Classes d'accès : [authentik-access-model.md](authentik-access-model.md).

## Secrets

Chaîne : Doppler projet `cluster`, config `prd` → `ClusterSecretStore` `doppler-cluster` → ExternalSecret
`auth/authentik-blueprint-core-secrets` (`refreshInterval: 1h`) → Secret du même nom → `envFrom` Authentik → `!Env`.
Définition : `k8s/infrastructure/auth/authentik/extra/secrets.yml`.

| Compte | Clé Doppler (`cluster/prd`) | Variable du blueprint | Origine de la valeur |
|---|---|---|---|
| `test-userready` | `APP_TEST_USERREADY_PASSWORD` | `TEST_USERREADY_PASSWORD` | absente de l'IaC (saisie dans Doppler) |
| `e2e-user` | `APP_E2E_USER_PASSWORD` | `E2E_USER_PASSWORD` | OpenTofu, homelab-infra `terraform/doppler/generated-app-secrets.tf` |
| `e2e-user-secondary` | `APP_E2E_SECOND_USER_PASSWORD` | `E2E_SECOND_USER_PASSWORD` | OpenTofu, même fichier |
| `agent-e2e` | `APP_AGENT_E2E_TOKEN` | `AGENT_E2E_TOKEN` | absente de l'IaC (saisie dans Doppler) |

### Récupérer sans lire la valeur

Réservé à Paul et aux agents qui ont sa session Doppler sur un poste de confiance
([règle d'accès](../../AGENTS.md#cluster-access)). Jamais dans un job de PR : le dépôt est public.
La valeur arrive seulement dans l'environnement de la commande, sous le nom de la clé ; la sortie est masquée.

```bash
# Login interactif : COMMANDE lit APP_TEST_USERREADY_PASSWORD dans son environnement.
bash scripts/doppler-safe.sh run --only APP_TEST_USERREADY_PASSWORD -p cluster -c prd -- COMMANDE
# Jeton de service : le script lit AGENT_E2E_TOKEN.
bash scripts/agent-e2e-run.sh -- python3 -I your-e2e-script.py
```

Les scénarios `tests/e2e` lisent `E2E_USERNAME` / `E2E_PASSWORD` et `E2E_USER_B_USERNAME` / `E2E_USER_B_PASSWORD`.
`COMMANDE` doit recopier la clé Doppler dans ces variables. Le défaut de `E2E_USERNAME` dans le code est `e2e-user` :
pour un test général, poser `E2E_USERNAME=test-userready`.

`agent-e2e-run.sh` retire toutes les autres variables. Ne jamais afficher le jeton ni l'écrire dans un fichier.

### Rotation (NOT_TESTED)

1. Changer la valeur à la source. Clés OpenTofu : PR homelab-infra, apply par ARC ; `prevent_destroy` bloque un
   remplacement direct, et OpenTofu écrase une saisie manuelle dans Doppler. Autres clés : nouvelle valeur dans
   Doppler, geste de Paul.
2. Attendre l'ExternalSecret (1 h au plus). Reloader redémarre le worker Authentik.
3. Par PR, changer le contenu du blueprint concerné (label `smad.dev/reconcile`). Authentik n'applique un blueprint
   que si son hash change ; le Secret et le redémarrage ne suffisent pas. Ne pas cliquer ▶ dans l'UI.
4. Preuve : date de dernière application du blueprint, puis un login (ou un appel API pour le jeton).

Ne pas changer un mot de passe à la main dans Authentik : Doppler et Authentik divergent.

## Comptes temporaires `agent-e2e-*`

À utiliser seulement si aucun compte ci-dessus ne convient (compte neuf, premier login, refus sans `family`).

**Il n'y a aucune expiration ni aucun nettoyage automatique.** Le script qui crée un compte le supprime avant de finir.

### Droits de `agent-e2e`

| Droit | Détail |
|---|---|
| Rôle | `agent-e2e-user-manager`, sur le compte `agent-e2e` seulement (pas sur le groupe `test-users`) |
| Globaux | `authentik_core.add_user` ; `authentik_core.view_group` (lecture, pour résoudre les UUID) |
| Par objet | `view_user`, `delete_user`, `reset_user_password` sur les comptes créés par ce rôle (`agent-e2e-created-users`) |
| Non accordés | superuser, droits sur groupe, rôle, flow, application, provider ou jeton, droits sur les comptes existants |
| Jeton | `agent-e2e-api`, `intent: api`, sans expiration |

### Règles

- Préfixe `agent-e2e-`, `type=internal`, groupes `test-users` et `family` seulement. Authentik refuse seulement les
  groupes superuser à la création : ne passer aucun autre groupe.
- Mot de passe aléatoire en mémoire, posé par `POST /api/v3/core/users/{pk}/set_password/`, jamais affiché ni commité.
- Garder le `pk` rendu à la création. La liste des utilisateurs répond 403 : un `pk` perdu laisse un compte orphelin
  qu'un admin doit retirer.
- Supprimer (`DELETE /api/v3/core/users/{pk}/`) et vérifier par un `GET` détail 404. Retirer aussi le compte créé
  dans chaque application par le premier login.
- Envoyer un `User-Agent` à `auth.smadja.dev` (Cloudflare refuse celui de Python par défaut, erreur 1010).
- Données synthétiques seulement.

### Création de compte au premier login (lecture Git, 15/11/2026)

| Application | Compte créé au premier login OIDC | Preuve ou geste |
|---|---|---|
| Mealie | Oui (`OIDC_SIGNUP_ENABLED=true`, `OIDC_USER_GROUP=family`) ; NOT_TESTED | `k8s/applications/catalog/mealie/deployment.yaml` |
| Immich | `oauth.autoRegister: true`, mais Authentik réserve `immich` à `Immich Users` : BLOCKED avec `family` | `apps-immich.yaml` |
| Vikunja | Oui (provider OpenID `authentik`) ; NOT_TESTED | `k8s/applications/catalog/vikunja/deployment.yaml` |
| Polyfin | Non (`create_accounts = false`). Créer le compte (`POST /admin/api/users`, `providerOnly: true`, sans mot de passe), `PATCH providerLinkAllowed: true`, se connecter, puis `DELETE /admin/api/users/{id}`. RUNTIME le 24/11 (PRD-86) | `k8s/applications/media/polyfin/README.md`, « Authentik OIDC status » |
| Paperless | Oui, dans le groupe `famille` (PLT-176) ; NOT_TESTED | `k8s/applications/catalog/paperless/app.yaml` |
| Actual Budget | Non déployé | aucun manifest |
| Trilium | Non (aucun réglage OIDC, aucun provider) : BLOCKED | `k8s/applications/web/trilium/deployment.yaml` |

## Limites et précautions

- `family` n'est pas un privilège minimal : il ouvre des applications avec des données réelles de la famille et des
  coûts (IA, `sure` pour les finances, `paperless`). Lire et écrire seulement les données synthétiques du test.
- `e2e-user` ouvre la maison réelle (`home-assistant`) et Grafana en `Editor`. Aucune action qui change leur état.
- Ces comptes persistent : un test laisse un état propre (session fermée, objets créés supprimés).
- Aucun compte interactif n'a de MFA : le mot de passe seul donne l'accès. Ne jamais le copier hors de Doppler.

## État vérifié le 14/12/2026 (lecture seule)

| Contrôle | Résultat |
|---|---|
| Blueprints `qa-e2e-user` et `qa-agent-e2e` appliqués, hash égal à Git | PASS (RECONCILED) |
| Quatre comptes actifs, types et groupes égaux aux blueprints ; aucun compte `agent-e2e-*` restant | PASS (RUNTIME) |
| Quatre clés présentes dans `cluster/prd` (noms seulement) ; ExternalSecret `SecretSynced` | PASS (RECONCILED) |
| Connexions passées (événements Authentik lus le 14/12) : `e2e-user` 99 depuis le 30/09, la dernière le 08/11 ; `e2e-user-secondary` 4 depuis le 04/11, la dernière le 07/12 ; `test-userready` aucune | constat |
| Login de `test-userready` ; validité actuelle des valeurs Doppler des trois comptes | NOT_TESTED |
| Appel API avec le jeton `agent-e2e` ; comptes résiduels dans les applications | NOT_TESTED |
