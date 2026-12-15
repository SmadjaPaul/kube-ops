# Modèle d'accès Authentik

Source de vérité : `k8s/infrastructure/auth/authentik/extra/blueprints/`.
Les populations donnent l'accès au catalogue ; les groupes techniques ne sont conservés que lorsqu'ils portent une vraie autorisation interne, un rôle applicatif ou une frontière de données.

## Populations humaines

| Population | Groupe Authentik | Portée |
|---|---|---|
| Famille | `family` | Tout le catalogue end-user, sans privilège administratif. Les comptes famille ne sont pas membres de `local-only`. |
| Professionnels | `professional` | Outils de productivité et de création : OpenCode, Backstage, Grist, La Suite Docs/Drive, Vikunja et RustiCal. Le futur Content Factory sera ajouté à cette population. |
| Amis | `friends` | Seulement les applications approuvées à coût marginal nul : Polyfin, BookOrbit, RomM, SearXNG et Stirling-PDF. Pas d'accès implicite à `family` ou `professional`. |
| Services domestiques | `local-only` | Applications non privilégiées destinées au LAN : Home Assistant et Polyfin (usage musique local). Membres : Paul et Maureen seulement (décision de Paul, 2026-12-15), jamais par invitation. Cette population n'est pas admise par l'application Cloudflare Access. |

Les populations sont indépendantes : une personne peut appartenir à plusieurs groupes. Ne pas créer de hiérarchie entre populations pour éviter les héritages implicites. Les comptes `family` déclarés dans `groups.yaml` ne sont pas ajoutés à `local-only`. La liste des membres de `local-only` dans `groups.yaml` fait foi et contient exactement Paul et Maureen : à chaque application du blueprint, tout autre membre ajouté à la main est retiré. Un test du dépôt impose cette liste. Au 2026-12-15, le seul membre à l'exécution était Maureen et aucune invitation n'existait.

**Important — frontière réseau :** `local-only` est une autorisation Authentik, pas un contrôle réseau. L'exclusion de `local-only` de l'application Authentik utilisée par Cloudflare Access empêche l'accès via ce parcours externe ; les routes LAN, Gateway, DNS et les politiques Cloudflare doivent rester cohérentes. Ne pas exposer un service local-only par une route publique qui contournerait Cloudflare Access.

## Applications

| Application | Populations | Notes |
|---|---|---|
| Immich | `family` + `Immich Users` (transition) | `family` devient le groupe canonique ; conserver temporairement le groupe historique pour les comptes runtime. |
| Home Assistant | `local-only` + `Home Assistant Users` | Le groupe technique est conservé pour le compte agent et les identités de test. |
| Polyfin | `family`, `friends`, `local-only`, `maison-musique` | L'accès externe reste filtré par Cloudflare Access ; `maison-musique` reste une autorisation applicative distincte. |
| RomM, BookOrbit | `family`, `friends` | Coût marginal nul. |
| Mealie, Paperless, SparkyFitness, Sure | `family` | Services end-user. Les ACL internes des applications restent applicables. |
| Vikunja, RustiCal | `family`, `professional` | Outils partagés entre usages personnels et professionnels. |
| Grist | `family`, `professional` | Partage personnel et usages professionnels. |
| La Suite Docs/Drive | `family`, `professional` | L'accès reste ouvert aux deux populations pendant la phase de transition. |
| OpenCode | `professional` + `OpenCode Users` (transition) | Ajout additif : aucun accès retiré. `OpenCode Users` est retiré par un ticket séparé après un nouvel inventaire. |
| Backstage | `professional`, `authentik-admins` | Les opérations d'administration restent séparées dans Backstage/Kubernetes. |
| Argo CD, Kubernetes API, Grafana | Groupes d'administration/techniques dédiés | Ne pas les ouvrir aux populations humaines générales. |
| Cloudflare Access (application Authentik) | `authentik-admins`, `admin`, bootstrap admins, `family`, `friends`, `professional` | `any` : un seul binding suffit. `local-only` est volontairement exclu. |
| Hermes Personal/Engineering et MCP | Groupes owner dédiés | Frontières de propriété des données, à conserver ; pas d'héritage depuis les populations. |
| Invoice Ninja | `lechaplais` | Données professionnelles de Maureen ; pas une application familiale. |

Les groupes `Immich Users`, `Home Assistant Users`, `maison-musique`, `Grafana Admins`, `Grafana Users`, `Litellm Admins/Users`, `Open WebUI Users`, `Kubectl Users` et les groupes owner Hermes ne sont pas supprimés par cette simplification : ils servent encore à la compatibilité runtime, aux rôles applicatifs ou à l'isolation des données. Ils seront retirés uniquement après inventaire des memberships et des claims réellement consommés.

## OpenCode : protection réelle (PLT-894)

Le provider proxy `k8s.smadja.dev/services-opencode` n'est rattaché à aucun outpost (l'outpost embarqué ne sert que Hubble). Ses bindings (`professional`, `OpenCode Users`, `authentik-admins`) décident donc seulement de l'affichage de la tuile dans le portail Authentik ; ils ne protègent pas l'accès. La protection réelle d'OpenCode est :

- hôte `opencode.smadja.dev` résolu vers une adresse privée (10.0.20.192, DNS public) et publié sur la Gateway `internal` seulement : injoignable depuis Internet ;
- CiliumNetworkPolicy `opencode-access` (ingress limité au port 5003) ;
- connexion native d'opencode-manager (`AUTH_SECRET`, compte admin), derrière le reverse proxy KEDA.

Ne pas rattacher le provider à un outpost : ce serait un second mécanisme sur une route interne. Retirer le provider, l'application et les bindings (`apps-retired.yaml` et inventaire conservé) est possible, mais supprime la tuile et impose de modifier `authentik-populations-contract-test.sh` : décision de Paul.

## OIDC

- Un provider/client distinct par application ; client confidentiel et Authorization Code pour les clients serveur.
- Secrets injectés par `!Env` depuis ExternalSecrets/Doppler ; aucune valeur de secret dans Git.
- Redirect URIs exactes avec `matching_mode: strict`.
- Subject par défaut stable via identifiant Authentik (UID / `hashed_user_id`). Les providers existants utilisant `user_email` doivent être migrés séparément après preuve de liaison des comptes : ne pas changer leur `sub` sans test de non-duplication.
- Les claims `groups` et les mappings de rôles doivent utiliser `request.user.all_groups()` afin d'inclure les groupes hérités ; `request.user.ak_groups` est déprécié depuis Authentik 2026.2.
- Les scopes ne sont transmis que si le provider les référence et si le client les demande. Ne pas confondre le scope OIDC `groups` avec une autorisation réseau ou un rôle natif Authentik.

## MFA et authentification forte

- Le flow natif active déjà l'UI conditionnelle WebAuthn/passkey et accepte WebAuthn, TOTP et codes statiques.
- État actuel : not_configured_action: skip. Un compte sans authenticator enregistré peut donc encore se connecter sans MFA. C'est un choix de compatibilité temporaire, pas une exigence de sécurité satisfaite.
- Ne pas remplacer globalement skip par configure sans plan de migration : cela imposerait l'enrôlement à tous les utilisateurs, y compris les comptes familiaux et les comptes de test.
- Étape suivante recommandée : qualifier une règle MFA conditionnelle pour authentik-admins et professional, avec enrôlement WebAuthn guidé, TOTP comme secours, tests de parcours initial et de reconnexion, puis preuve de récupération. Ne pas considérer le MFA comme obligatoire tant que cette politique n'est pas appliquée et prouvée.
- Ne pas utiliser les codes statiques comme facteur principal permanent ; les conserver comme récupération contrôlée.

## Comptes de service et frontières de privilèges

- Type Authentik `service_account`, chemin `goauthentik.io/service-accounts`, sans mot de passe humain ni MFA interactif.
- Droits RBAC minimaux, jamais de groupe superuser. Modèle : `agent-e2e`.
- Jetons `intent: api` depuis Doppler via ExternalSecret ; jamais dans Git.
- `agent-maison` agit via Home Assistant et n'a pas de jeton Authentik ni de rôle RBAC ; il conserve ses groupes techniques nécessaires.
- Les groupes propriétaires Hermes/MCP ne sont pas des populations et ne doivent pas être fusionnés avec `family`, `professional` ou `local-only`.

## Règles de sécurité

- `authentik-admins` est le seul groupe superuser explicite. Aucun groupe de population ne peut en être enfant ou parent.
- Une application sans binding peut être accessible à tous : chaque nouvelle application doit avoir au moins un binding explicite.
- Pour une application avec `policy_engine_mode: any`, l'appartenance à un seul groupe lié suffit.
- Le flow d'invitation famille ajoute uniquement `family`. Le flow `professional-invitation-enrollment` ajoute uniquement `professional` ; il ne donne ni `local-only`, ni `friends`, ni privilège administrateur. Les invitations sont des objets runtime à usage unique et à durée limitée, créés par un opérateur autorisé. Ne jamais ajouter automatiquement `friends` et `family` ensemble.
- Les flows d'invitation opérateur qui ajoutent `authentik-admins` restent strictement réservés à Paul.

## Compte d'amorçage `akadmin`

- Constat (RUNTIME, lecture seule, 2026-12-15) : `akadmin` (groupe legacy `authentik Admins`, superuser) était actif, sans connexion depuis 2026-11-08, et portait un jeton API permanent `authentik-bootstrap-token`, utilisé une fois le 2026-12-12 par un `curl` pour ajouter un membre à `hermes-engineering-owner`. Les variables `AUTHENTIK_BOOTSTRAP_*` étaient injectées dans tous les pods.
- Décision : l'administration passe par `authentik-admins` (session de Paul). Les variables d'amorçage ne sont plus injectées ; le jeton permanent est supprimé par blueprint. Un blueprint ne met jamais un compte à jour (règle du dépôt) : `akadmin` a été désactivé par Paul dans l'interface le 2026-12-15 (RUNTIME : `is_active` faux en base ; réversible en recochant « Actif »). Le groupe `authentik Admins` est conservé : il est lié à Cloudflare Access et son retrait demande une preuve de non-usage séparée.
- Réinstallation sur base vide : les trois variables `AUTHENTIK_BOOTSTRAP_*` ne servent qu'au premier démarrage. Les ajouter temporairement au Secret, puis les retirer et désactiver le compte.
- Aucun agent ne doit utiliser de jeton superuser permanent : pour les opérations de groupe, passer par un blueprint (Git) ou la session de Paul.

## Inventaire avant remplacement (RUNTIME, lecture seule, 2026-12-15)

`OpenCode Users` et `Immich Users` ont 0 membre : le remplacement du binding OpenCode par `professional` ne retire l'accès à aucun compte existant. `Immich Users` est conservé tant qu'il reste vide de sens : retrait à décider dans un ticket séparé, avec un nouvel inventaire des membres au moment du retrait (critère : 0 membre actif hors `family`). Les comptes administrateurs gardent l'accès par le binding `authentik-admins`.

## Hors périmètre de cette PR

Aucun changement runtime, aucune rotation de secret, aucun déploiement ni modification de route réseau. L'application des blueprints et la preuve des parcours OIDC doivent suivre après revue et merge, avec tests positifs et négatifs.
