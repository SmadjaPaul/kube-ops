# Modèle d'accès Authentik

Source de vérité : `k8s/infrastructure/auth/authentik/extra/blueprints/`.
Les populations donnent l'accès au catalogue ; les groupes techniques ne sont conservés que lorsqu'ils portent une vraie autorisation interne, un rôle applicatif ou une frontière de données.

## Populations humaines

| Population | Groupe Authentik | Portée |
|---|---|---|
| Famille | `family` | Tout le catalogue end-user, sans privilège administratif. Les comptes famille ne sont pas membres de `local-only`. |
| Professionnels | `professional` | Outils de productivité et de création : OpenCode, Grist, OpenCloud, Vikunja et RustiCal. Le coffre aussi. |
| Amis | `friends` | Seulement les applications approuvées à coût marginal nul : Polyfin, BookOrbit, RomM, SearXNG, Stirling-PDF, le coffre et l'éditeur de CV. Pas d'accès implicite à `family` ou `professional`. |
| Services domestiques | `local-only` | Applications non privilégiées destinées au LAN : Home Assistant et Polyfin (intention documentaire : usage musique local ; ce n'est pas une ACL, `local-only` n'agit que sur la connexion OIDC à Polyfin, voir la ligne Polyfin ci-dessous). Membres : Paul et Maureen seulement (décision de Paul, 2026-12-15), jamais par invitation. Cette population n'est pas admise par l'application Cloudflare Access. |

Les populations sont indépendantes : une personne peut appartenir à plusieurs groupes. Ne pas créer de hiérarchie entre populations pour éviter les héritages implicites. Les comptes `family` déclarés dans `groups.yaml` ne sont pas ajoutés à `local-only`. La liste des membres de `local-only` dans `groups.yaml` fait foi et contient exactement Paul et Maureen : à chaque application du blueprint, tout autre membre ajouté à la main est retiré. Un test du dépôt impose cette liste. Au 2026-12-15, le seul membre à l'exécution était Maureen et aucune invitation n'existait.

**Important — frontière réseau :** `local-only` est une autorisation Authentik, pas un contrôle réseau. L'exclusion de `local-only` de l'application Authentik utilisée par Cloudflare Access empêche l'accès via ce parcours externe ; les routes LAN, Gateway, DNS et les politiques Cloudflare doivent rester cohérentes. Ne pas exposer un service local-only par une route publique qui contournerait Cloudflare Access.

## Applications

| Application | Populations | Notes |
|---|---|---|
| Immich | `family` + `Immich Users` (transition) | `family` devient le groupe canonique ; conserver temporairement le groupe historique pour les comptes runtime. |
| Home Assistant | `local-only` + `Home Assistant Users` | Le groupe technique est conservé pour le compte agent et les identités de test. |
| Polyfin | `family`, `friends`, `local-only`, `maison-musique` | `tv.smadja.dev` n'a aucun Cloudflare Access (`docs/operations/polyfin-acces-hybride.md`, `k8s/applications/media/polyfin/tv-http-route.yaml`) : Polyfin authentifie lui-même (comptes locaux, Quick Connect, OIDC). Les groupes n'agissent que sur la connexion OIDC ; un client Jellyfin ou Moonfin s'authentifie avec un compte local Polyfin, sans évaluation de ces groupes. `maison-musique` reste une autorisation applicative distincte. |
| RomM, BookOrbit | `family`, `friends` | Coût marginal nul. |
| Mealie, Paperless, SparkyFitness, Sure | `family` | Services end-user. Les ACL internes des applications restent applicables. |
| Favoris (Karakeep) | `family`, `authentik-admins`, `Karakeep Users` (transition) | Ouvert à `family` le 28/12/2026 : chaque compte a ses propres favoris. Aucun accès d'assistant pour les proches. |
| Voyages (TREK) | `family`, `authentik-admins` | Le premier compte créé est administrateur. Aucun accès d'assistant pour les proches. |
| Connexions des assistants (`mcp-*`) | `family` pour les connexions des proches ; un groupe propriétaire par agent | Une application et un client par connexion, avec consentement explicite. Tableau : [assistants-acces.md](assistants-acces.md). |
| Vikunja, RustiCal | `family`, `professional` | Outils partagés entre usages personnels et professionnels. Les groupes `foyer-<id>` n'ouvrent aucune application : ils deviennent des équipes Vikunja ([foyers.md](foyers.md)). |
| Grist | `family`, `professional` | Partage personnel et usages professionnels. |
| Fichiers (OpenCloud) | `family`, `professional`, `authentik-admins` | Populations dans la politique `opencloud-populations` ; `opencloud-pkce` exige PKCE S256 (`policy_engine_mode: all`). Pas `friends` : 150 Go par compte. |
| OpenCode | `professional` + `OpenCode Users` (transition) | Ajout additif : aucun accès retiré. `OpenCode Users` est retiré par un ticket séparé après un nouvel inventaire. |
| Backstage (portail RHDH) | `authentik-admins` | Documentation technique (D-2026-12-04-01). Les informations génériques sur les applications passent par l'outil `accueil` de mcp-gateway. Une PR qui remet une liaison retire aussi `state: absent`. |
| Postmill | `postmill`, `authentik-admins` | Content factory, groupe dédié (PLT-1087). Chaque personne admise a son propre espace ; ce lien de groupe est la vraie barrière, car l'OIDC crée le compte à la première connexion. Depuis Internet, Cloudflare Access passe avant (D-2026-12-23-02) et n'admet pas le groupe `postmill` : voir « Accès à Postmill ». |
| Éditeur de CV (Reactive Resume, `cv.smadja.dev`) | `family`, `friends`, `resume`, `authentik-admins` | Groupe Authentik d'application « Personnel ». Route interne seulement (LAN et NetBird), aucune route Internet. Ouvert à `family` et `friends` le 02/01/2027 (service gratuit) ; `resume` garde `paul` et `maureen`. Le compte est créé à la première connexion OIDC, chaque compte ne voit que ses CV ; e-mail, mot de passe local et invité fermés. |
| Argo CD, Kubernetes API | Groupes d'administration/techniques dédiés | Ne pas les ouvrir aux populations humaines générales. |
| Grafana | `authentik-admins`, `Grafana Admins` | Administrateurs seulement, avec le rôle `Admin` de Grafana. Une PR qui remet une liaison retire aussi `state: absent`. Prometheus et Alertmanager n'ont pas d'adresse à eux : ils se lisent dans Grafana, ou par `scripts/kubectl-ro.sh get --raw`. |
| Cloudflare Access (application Authentik) | `authentik-admins`, `admin`, bootstrap admins, `family`, `friends`, `professional` | `any` : un seul binding suffit. `local-only` est volontairement exclu. |
| Mes fichiers (dossier `Agent`, lecture seule) | `family` | Pas de groupe d'accord : la personne relie « Mes fichiers » et accepte la page de consentement. Chacun ne lit que son dossier ([agent-fichiers.md](agent-fichiers.md)). |
| Hermes Personal/Engineering et MCP | Groupes owner dédiés | Frontières de propriété des données, à conserver ; pas d'héritage depuis les populations. |
| Invoice Ninja | `lechaplais` | Données professionnelles de Maureen ; pas une application familiale. |
| Veille (changedetection.io) | `authentik-admins` | Un seul mot de passe commun et aucune séparation entre comptes : l'accès passe par l'outpost embarqué d'Authentik, route interne seulement. |
| Recommandations musicales (recos) | `family`, `authentik-admins` | Route interne, et route Internet derrière Cloudflare Access. Un compte Polyfin par personne, lié par Quick Connect. |
| Chasse aux fantômes | `family`, `authentik-admins` | Route interne seulement (LAN et NetBird). Un espace par personne ; `authentik-admins` administre sans lire les espaces dans l'interface. |
| Voyages (TREK) | `family`, `authentik-admins` | Route interne, et route Internet derrière Cloudflare Access. Un compte par personne ; chacun voit ses voyages et ceux partagés avec lui. Le premier compte créé est administrateur, quel que soit son groupe : l'administrateur se connecte avant tout membre de `family`. Une personne sans adresse e-mail dans Authentik ne peut pas se connecter. Ni `friends` ni `professional` n'ont de compte ; un lien public créé par le propriétaire d'un voyage leur reste lisible derrière Access. |
| Rakazo | `family`, `authentik-admins` | Route interne, et route Internet sans Cloudflare Access (D-2026-12-25-03). La première connexion OIDC crée le compte et sa propre organisation ; la liaison de groupe est la barrière d'entrée. Ni `friends` ni `professional`. Preuve et retour arrière : `docs/operations/rakazo-plt-985.md`. |
| Coffre (Vaultwarden) | `family`, `friends`, `professional`, `authentik-admins` | Toute personne des groupes `family`, `friends`, `professional` et administrateurs, avec ou sans agent (Paul, 26/12/2026, PRD-231). Aucun membre à ajouter à la main ; un compte de service ou d'agent n'entre dans aucun de ces groupes. La première connexion OIDC crée le compte : ces liaisons sont la barrière. `local-only` n'est pas lié : ses deux membres entrent par un autre groupe. Le groupe `coffre` est supprimé par `apps-vaultwarden.yaml`. |
| Alias e-mail (SimpleLogin) | `alias-email`, `authentik-admins` | Le plan d'envoi Migadu Micro (20 envois par jour, budget de 14) ne sert que 3 ou 4 personnes : Paul a refusé le forfait Mini (02/01/2027, PRD-236). Les membres de `alias-email` s'ajoutent à la main dans Authentik, 4 au plus ; un compte de service ou d'agent n'y entre pas. La première connexion OIDC crée le compte (inscription directe fermée). Seule l'interface web est publique par le tunnel ; l'`email_handler` ne l'est jamais. |

Les groupes `Immich Users`, `Home Assistant Users`, `maison-musique`, `Grafana Admins`, `Grafana Users`, `Litellm Admins/Users`, `Open WebUI Users`, `Kubectl Users` et les groupes owner Hermes ne sont pas supprimés par cette simplification : ils servent encore à la compatibilité runtime, aux rôles applicatifs ou à l'isolation des données. Ils seront retirés uniquement après inventaire des memberships et des claims réellement consommés.

## Accès à Postmill (PLT-1087)

Décision de Paul (24/12/2026) : Postmill a son groupe, `postmill`, et n'est plus ouvert à `professional`, car ce groupe ouvre aussi d'autres applications. `authentik-admins` garde son accès. Le blueprint `apps-postmill.yaml` crée le groupe sans membre et ne gère pas la liste des membres.

| D'où | Membre de `postmill` seul | Membre de `postmill` et d'un groupe admis par Cloudflare Access |
|---|---|---|
| Internet | Refusé : l'application Authentik de Cloudflare Access (`apps-cloudflare.yaml`) n'admet pas `postmill`. | Admis |
| Réseau privé (route `internal`) | Admis par la liaison de groupe | Admis |

Niveau de preuve : STATIC. Ne pas ajouter `postmill` à l'application Cloudflare Access sans décision de Paul : ce lien ouvrirait aussi les autres services protégés par la même politique.

Ajouter une personne (Paul, ou un administrateur) :

1. Vérifier que le compte Authentik existe (sinon, le créer par le parcours habituel).
2. Directory > Groups > `postmill` > Users > « Add existing user ».
3. La personne ouvre `https://postmill.smadja.dev` et se connecte avec Authentik. Depuis Internet, elle doit aussi être dans un groupe admis par Cloudflare Access.

Retirer une personne : la retirer du groupe `postmill`, puis suivre « Révocation » ci-dessous.

Après le merge : attendre au moins 12 minutes (voir « Convergence des blueprints »), puis vérifier que l'application `postmill` a exactement deux liaisons, `postmill` et `authentik-admins`. Les personnes de `professional` qui doivent garder Postmill sont à ajouter au groupe.

Retour arrière : un simple revert ne suffit pas. Une PR remet la liaison `professional` en entrée normale (`order: 10`) dans `apps-postmill.yaml` et ajuste `authentik-populations-contract-test.sh` et ce document. Pour retirer aussi le groupe dédié, mettre d'abord sa liaison puis le groupe en `state: absent` (cela efface la liste de ses membres).

## OpenCode : protection réelle (PLT-894)

Le provider proxy `k8s.smadja.dev/services-opencode` n'est rattaché à aucun outpost (l'outpost embarqué ne sert que Hubble et Veille). Ses bindings (`professional`, `OpenCode Users`, `authentik-admins`) décident donc seulement de l'affichage de la tuile dans le portail Authentik ; ils ne protègent pas l'accès. La protection réelle d'OpenCode est :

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

## Contrat d'identité (PLT-886, PLT-888 ; état au 2026-12-15)

Principe : on ne change aucun identifiant existant sans nécessité. Les connexions actuelles fonctionnent ; ce contrat décrit l'état et ses limites, il ne lance aucune migration.

- `sub` : notre mapping `openid` renvoie `request.user.uid` (hash stable) pour tous les providers, quel que soit `sub_mode`. Quatre providers déclarent `sub_mode: user_email` (Paperless, Mealie, ntfy, LibreChat) : cette valeur n'a probablement aucun effet. Niveau STATIC ; la valeur reçue par chaque application est NOT_TESTED. Conséquence : ne pas modifier `AUTHENTIK_SECRET_KEY` (le `uid` en dépend) et ne pas supposer que `sub` est l'adresse e-mail.
- `email` n'est pas une clé primaire d'identité. Un utilisateur ne peut pas changer son adresse e-mail dans Authentik (RUNTIME). Un compte sans adresse e-mail existe (1 sur 11 actifs).
- Liaison des comptes par application : Paperless lie par `sub` (pas de liaison par e-mail) ; Mealie lie par e-mail (`OIDC_USER_CLAIM` par défaut) et ne lit pas `sub` ; Karakeep a `ALLOW_DANGEROUS_EMAIL_ACCOUNT_LINKING=true`. Risque résiduel accepté : un compte dont l'adresse e-mail change côté Authentik créerait un second compte Mealie. Garde-fou : ne pas modifier les adresses e-mail des comptes existants sans plan.
- À traiter plus tard, à faible priorité, seulement si un besoin apparaît : aligner `sub_mode`, ou lier Mealie par `preferred_username`. Ne pas le faire sans plan de migration réversible.
- Le blueprint système « OAuth2 Provider - Scopes » est en erreur (79 blueprints sur 80 réussis) parce que nos mappings `openid`, `profile` et `email` portent les noms des mappings système, avec `managed` vide. Effet nul sur les connexions. Ne pas le corriger à la volée : cela toucherait aux claims de tous les providers.

## Révocation (PLT-889)

Mécanismes qui existent (configuration, STATIC et RUNTIME en base ; délais réels NOT_TESTED) :

- Désactiver l'utilisateur dans Authentik : ses sessions Authentik cessent d'être valides, et les nouveaux jetons sont refusés.
- Jetons OIDC : jeton d'accès de 5 minutes (12 providers), 1 heure (24) ou 4 à 8 heures (2 providers proxy). Jeton de rafraîchissement de 30 jours. Un client déjà connecté garde donc sa session locale jusqu'à l'expiration de son propre jeton.
- Retrait d'un groupe : la décision d'accès est évaluée à la prochaine connexion ou au prochain rafraîchissement.
- Pas de campagne de mesure planifiée. Si un départ doit être immédiat : désactiver le compte, puis supprimer ses sessions et ses jetons dans l'interface d'administration ; accepter la fenêtre résiduelle ci-dessus.

## Convergence des blueprints (PLT-891)

Un blueprint n'est appliqué que si son hash diffère de `last_applied_hash`, à la découverte au démarrage, par le cron à la minute :04 et par l'observateur de fichiers. Après la synchro Argo CD, la réapplication a pris de 1 à 11 minutes (mesures du 2026-12-15, dont une PR où sept applications sur neuf ont reçu leur icône au cron suivant). « Argo CD Healthy » ne prouve donc pas l'état d'Authentik. Vérification simple, en lecture seule : interroger la table `authentik_blueprints_blueprintinstance` (statut `successful`, heure `last_applied`) puis l'objet attendu, après au moins 12 minutes. Ne pas cliquer sur le bouton ▶ ; pour forcer une réapplication, modifier le label `smad.dev/reconcile`.

## Récupération administrative (PLT-893)

Aucun compte d'amorçage permanent. Si plus aucun administrateur ne peut se connecter : exécuter `ak create_recovery_key 15 <utilisateur>` dans le pod serveur, par `cd homelab-infra && just kubectl exec …` (mandat d'administrateur de Paul). La clé de 15 minutes ouvre une session sans passer par le flux de connexion ; elle ne change pas la politique MFA (facultative). Procédure documentée, non exécutée (NOT_TESTED). Le groupe legacy `authentik Admins` n'a plus de membre actif ; il est conservé tant qu'un binding le référence (Cloudflare Access).

## Ajouter une application

- OIDC (`app-oidc`, chemin existant) : copier le motif de `apps-miniflux.yaml` ; secret client généré par External Secrets (`scripts/scaffold-app-secrets.sh --oidc`) ; vérifier avec `scripts/app-test.sh oidc`. Un provider par application, redirect URI exacte, bindings de groupes explicites, une icône (`meta_icon`).
- Proxy d'authentification (`app-authproxy`) : seule voie en production = Hubble, par l'outpost embarqué. Aucune authentification par domaine entier ; `SecurityPolicy.extAuth` n'est pas utilisé (le GatewayClass est `cilium`).
- Retirer une application : entrées `state: absent` dans `apps-retired.yaml` et ligne conservée dans `authentik-objects.inventory.tsv`.

## Compte d'amorçage `akadmin`

- Constat (RUNTIME, lecture seule, 2026-12-15) : `akadmin` (groupe legacy `authentik Admins`, superuser) était actif, sans connexion depuis 2026-11-08, et portait un jeton API permanent `authentik-bootstrap-token`, utilisé une fois le 2026-12-12 par un `curl` pour ajouter un membre à `hermes-engineering-owner`. Les variables `AUTHENTIK_BOOTSTRAP_*` étaient injectées dans tous les pods.
- Décision : l'administration passe par `authentik-admins` (session de Paul). Les variables d'amorçage ne sont plus injectées ; le jeton permanent est supprimé par blueprint. Un blueprint ne met jamais un compte à jour (règle du dépôt) : `akadmin` a été désactivé par Paul dans l'interface le 2026-12-15 (RUNTIME : `is_active` faux en base ; réversible en recochant « Actif »). Le groupe `authentik Admins` est conservé : il est lié à Cloudflare Access et son retrait demande une preuve de non-usage séparée.
- Réinstallation sur base vide : les trois variables `AUTHENTIK_BOOTSTRAP_*` ne servent qu'au premier démarrage. Les ajouter temporairement au Secret, puis les retirer et désactiver le compte.
- Aucun agent ne doit utiliser de jeton superuser permanent : pour les opérations de groupe, passer par un blueprint (Git) ou la session de Paul.

## Inventaire avant remplacement (RUNTIME, lecture seule, 2026-12-15)

`OpenCode Users` et `Immich Users` ont 0 membre : le remplacement du binding OpenCode par `professional` ne retire l'accès à aucun compte existant. `Immich Users` est conservé tant qu'il reste vide de sens : retrait à décider dans un ticket séparé, avec un nouvel inventaire des membres au moment du retrait (critère : 0 membre actif hors `family`). Les comptes administrateurs gardent l'accès par le binding `authentik-admins`.

## Hors périmètre de la PR d'origine de ce document

Cette limite vaut pour la première version du document, pas pour les changements suivants. Aucun changement runtime, aucune rotation de secret, aucun déploiement ni modification de route réseau. L'application des blueprints et la preuve des parcours OIDC doivent suivre après revue et merge, avec tests positifs et négatifs.
