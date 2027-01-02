# Authentik 2026.8.7 vers 2026.11.0 : audit, plan et runbook (PLT-884)

Niveau de preuve : **STATIC** pour l'audit et le plan (dépôt `main`, documentation officielle, 2026-12-15) ; **RUNTIME** pour les relevés marqués et la section « Résultat de la montée ». Une ligne marquée `NOT_TESTED` ou `BLOCKED` n'est pas un succès.

## Conclusion

**État au 2026-12-15 : montée effectuée, qualification runtime partielle.** Le chart est passé de 2026.8.7 à 2026.11.0 par la PR #2719, via GitOps. Le détail et les preuves sont dans « Résultat de la montée » plus bas ; ce qui n'est pas testé y est listé `NOT_TESTED` et ne vaut pas succès.

- Chemin de montée : **directe**, 2026.8.7 (dernière 2026.8.x, 2026-11-25) vers 2026.11.0 (2026-12-03). Les versions 2026.9 et 2026.10 n'existent pas.
- Aucun downgrade n'est supporté après migration du schéma. Seul retour arrière : restaurer la base PostgreSQL d'avant migration (la sauvegarde de référence est celle du 2026-12-13).
- **Dérogation acceptée par Paul** : la montée a eu lieu sans clore les prérequis P5 (backup à la demande), P7 (reprise applicative OP-011) et P11 (matrice de référence avant montée). Ce risque est accepté (aucun utilisateur réel), non levé : P7 et P11 restent `NOT_TESTED`.
- Avant la montée, le relevé runtime n'avait révélé aucun blocage technique connu : Base URL correcte, un seul tenant, PostgreSQL 17.7 UTF8, 728 événements, rôle Read-only sans membre. Ce relevé ne couvrait pas oracle-a1 (`NOT_TESTED`).
- Les sections « Checklist », « Prérequis » et « Procédure » décrivent le plan établi avant la montée. Elles sont conservées comme runbook pour une prochaine montée ; leurs statuts `NOT_TESTED` sont ceux d'avant l'opération.


## Résultat de la montée (2026-12-15)

Niveau : **RUNTIME**, homelab, relevé en lecture seule après la montée. Chaque `PASS` ci-dessous vaut uniquement pour le contrôle nommé dans sa ligne, pas pour la qualification complète. Chart `2026.11.0` mergé par la PR #2719 (`3063161`), sync Argo CD par GitOps, aucune commande de mutation manuelle.

| Contrôle | Résultat |
|---|---|
| Images serveur et worker | PASS : `ghcr.io/goauthentik/server:2026.11.0`, 1/1 Ready |
| Application Argo CD `infra-auth` | PASS : Synced, Healthy |
| Migrations de schéma | PASS : dernière `authentik_tenants 0010_delete_domain_delete_tenant`, aucun `migration inconsistency` dans les journaux |
| Santé et flow de connexion | PASS : `/-/health/ready/` 200, flow d'authentification 200 |
| OIDC (découverte, JWKS) | PASS pour argocd, backstage, aiostreams ; issuer correct |
| Blueprints | PASS : 79 sur 80 en succès. Les blueprints `apps-cloudflare` et `apps-polyfin` échouent une première fois (ils sont appliqués avant `groups.yaml`, `!Find` renvoie `None`) puis réussissent à la reprise automatique en moins d'une minute |
| Groupes de population | PASS : `professional` et `local-only` créés ; `local-only` contient maureen ; aucun parent, aucun droit superuser |
| Reste en erreur | `System - OAuth2 Provider - Scopes` : déjà en erreur avant la montée (le mapping `openid` du blueprint `oauth-scopes.yaml` reprend volontairement le nom du mapping système, d'où le conflit d'unicité). Sans effet sur `sub`. Non corrigé : le corriger changerait le comportement du scope `openid` |
| Connexion avec compte synthétique, stabilité de `sub`, délai de révocation, MFA | NOT_TESTED (aucun compte synthétique créé en production) |
| Outposts | NOT_TESTED hors outpost embarqué (aucun outpost externe déclaré) |
| oracle-a1 | NOT_TESTED (NetBird requis) |
| Restauration applicative OP-011 | NOT_TESTED |

## Sources officielles

| Sujet | URL |
|---|---|
| Notes 2026.11 (breaking changes, API) | https://docs.goauthentik.io/releases/2026.11/ |
| Notes 2026.8 | https://docs.goauthentik.io/releases/2026.8/ |
| Procédure de montée | https://docs.goauthentik.io/install-config/upgrade/ |
| Sauvegarde et restauration | https://docs.goauthentik.io/sys-mgmt/ops/backup-restore/ |
| Kubernetes | https://docs.goauthentik.io/install-config/install/kubernetes/ |
| Configuration (Base URL, PostgreSQL) | https://docs.goauthentik.io/install-config/configuration/ |
| Blueprints | https://docs.goauthentik.io/customize/blueprints/ |
| OAuth2 / token exchange | https://docs.goauthentik.io/add-secure-apps/providers/oauth2/token_exchange/ |
| Mise à jour des outposts | https://docs.goauthentik.io/add-secure-apps/outposts/upgrading/ |
| Diff du chart Helm | https://github.com/goauthentik/helm/compare/authentik-2026.8.7...authentik-2026.11.0 |

Limite : la page 2026.8 a été lue sur 100 000 de ses 242 040 caractères, et les citations sont à reconfirmer sur la page avant décision. Les pages de notes n'ont pas de date ; les dates viennent des tags GitHub.

## Checklist de compatibilité

| # | Point (source) | Constat chez nous | Statut |
|---|---|---|---|
| 1 | Base URL obligatoire ; authentik ne démarre pas si vide | `authentik.web.base_url: "https://auth.smadja.dev"` (`values.yaml`), garde `scripts/check-v1-active-contract.sh`. Pod : `AUTHENTIK_WEB__BASE_URL=https://auth.smadja.dev` ; paramètre système (`authentik_tenants_tenant.base_url`, tenant `Default`) identique | STATIC PASS, RUNTIME PASS |
| 2 | Multi-tenancy supprimée ; la montée s'arrête s'il reste des schémas tenants | `AUTHENTIK_TENANTS__*` absent des manifests et du pod. Schémas de la base : `public` et `template` seulement ; un seul tenant (`Default`), table `authentik_tenants_domain` vide | STATIC PASS, RUNTIME PASS |
| 3 | Property mappings : dict ou `None` | 11 mappings OAuth2 et 1 politique d'expression ; aucun ne retourne autre chose qu'un dict ; un seul `return {}` (`apps-mcp-gateway.yaml`) | STATIC PASS |
| 4 | Entra ID : clés snake_case | Aucune source Entra, aucun `raw_groups` en Git | STATIC PASS (sans objet) |
| 5 | Rôle Read-only ouvre l'interface Admin | Aucun rôle Read-only ni membre déclaré en Git ; seul rôle déclaré : `agent-e2e-user-manager` (`qa-agent-e2e.yaml`). Runtime : le rôle `authentik Read-only` est lié au groupe `authentik Read-only`, qui compte 0 membre ; la montée n'ouvre donc l'interface Admin à personne | STATIC PASS, RUNTIME PASS |
| 6 | RAC : endpoints remplacés par devices | Aucun provider RAC ni référence à `/rac/endpoints/` en Git | STATIC PASS (sans objet) |
| 7 | `/core/applications/` ne filtre plus par policies ; paramètre `attributes` retiré des listes users et groups (filtre perdu en silence) | Seul usage API trouvé : `/api/v3/core/users/` (`tests/e2e/specs/authentik.spec.ts`, `agent-e2e-accounts.md`) et `flows/executor`. À relire : le paramètre `attributes` | STATIC à confirmer au rendu |
| 8 | `user.set_password()` lève une erreur | Aucun usage dans les expressions déclarées (à regrouper avec le point 3) | STATIC PASS |
| 9 | PostgreSQL 14 à 18, UTF8 | CNPG `ghcr.io/cloudnative-pg/postgresql:17.7`, 1 instance (`database.yaml`). Runtime : `PostgreSQL 17.7`, `server_encoding` = `UTF8` (collation `C`) | STATIC PASS, RUNTIME PASS |
| 10 | `AUTHENTIK_POSTGRESQL__CONN_OPTIONS` déprécié | Non utilisé dans les manifests lus | STATIC PASS |
| 11 | Index d'événements reconstruits, écritures bloquées (12 s pour 1 M de lignes, 66 s pour 10 M) | `public.authentik_events_event` : 728 lignes (1608 kB), du 2026-09-29 au 2026-12-15 ; base `app` de 153 Mo. Reconstruction d'index attendue en moins d'une seconde (déduit de 12 s pour 1 M de lignes) | RUNTIME : taille mesurée ; durée de reconstruction déduite, NOT_PROVEN |
| 12 | Outposts : version identique au serveur | Un seul outpost, l'intégré (`apps-hubble.yaml`). `container_image_base` suit `%(version)s` (`values.yaml`) : aucun tag figé. Le provider proxy `opencode` n'est dans aucune liste d'outpost. Runtime : une seule ligne dans `authentik_outposts_outpost` (« authentik Embedded Outpost », proxy), aucun pod outpost, aucune CRD ; l'outpost tourne dans le pod serveur donc en 2026.8.7 (déduit, API non interrogée) | STATIC PASS ; RUNTIME NOT_PROVEN (version déduite, API non interrogée) |
| 13 | Chart 2026.11.0 : images et chemins GeoIP par défaut seulement | Rendu comparé (P10) : seuls les images et labels changent. Nos values surchargent les chemins GeoLite2 (repli documenté avec avertissement) | STATIC PASS |
| 14 | `trusted_proxy_cidrs` (hérité de 2026.8) | RFC1918 et loopback génériques (`values.yaml`) ; valeur du pod identique au dépôt ; CIDR réel du pair Gateway non mesuré (plage privée large) | RUNTIME PASS (valeur), mesure NOT_TESTED |
| 15 | SAML : audience stricte, logout signé | Providers SAML : Fleet (`apps-fleet.yaml`). Revue à faire au rendu | NOT_TESTED |

Risques existants, indépendants de la montée (audit statique) :

- **R1** : quatre mappings partagent `scope_name: email` (`oauth-scopes.yaml`, Grist, RomM, SilverBullet, retiré depuis, PLT-1110) et environ 30 providers les résolvent par `!Find` sur ce scope. Résultat potentiellement non déterministe. NOT_PROVEN.
- **R2** : le flux d'invitation opérateur crée des superusers (`authentik-admins`). Voulu ; à ne jamais associer à une invitation de population.
- **R9** (runtime) : deux groupes superuser existent : `authentik-admins` (membre `paul`) et un groupe hérité `authentik Admins` (membre `akadmin`, compte d'amorçage). Le groupe canonique est `authentik-admins`. Le compte `akadmin` reste superuser et les variables `AUTHENTIK_BOOTSTRAP_*` sont encore injectées dans le pod (noms vus, valeurs non lues). À traiter séparément, pas dans cette migration : critère « aucun compte admin bootstrap exposé » de PLT-59 non satisfait. Aucun compte de service (`agent-e2e`, `agent-maison`, compte d'outpost) n'est superuser.
- **R3** : MFA non imposée (`not_configured_action: skip`, `authentication.yaml`). Voir « MFA ».
- **R4** : Grafana et Pinepods lisent le claim `groups`, mais leurs providers n'attachent pas ce mapping. NOT_TESTED.
- **R5** : `scripts/check-v1-active-contract.sh` épingle la version : à mettre à jour avec le bump.
- **R8** : `website/docs/infrastructure/auth/authentik-setup.md` est périmé (cible 2026.8.3).

## Prérequis avant toute autorisation

Chaque ligne doit passer à `PASS` avec preuve et date avant que Paul autorise le merge de la PR de bump.

| # | Prérequis | Statut au 2026-12-15 |
|---|---|---|
| P1 | Lecture cluster rétablie (`mise trust` dans kube-ops par Paul) | PASS RUNTIME (2026-12-15) : `kubectl-ro.sh get nodes` rend `homeops-01` Ready. oracle-a1 : NOT_TESTED (NetBird requis) |
| P2 | Version serveur, worker et outpost réellement déployées relevées | PASS RUNTIME (2026-12-15) : 2026.8.7 (serveur, worker, chart) ; outpost intégré seul, version du serveur (déduit) |
| P3 | Paramètre système Base URL non vide ; absence de schéma tenant (`SELECT schema_name FROM information_schema.schemata;`, seul `public`) | PASS RUNTIME (2026-12-15) : Base URL `https://auth.smadja.dev` ; schémas `public` et `template` ; un tenant |
| P4 | `SHOW server_encoding;` = UTF8 ; `SELECT version();` entre 14 et 18 | PASS RUNTIME (2026-12-15) : UTF8 ; PostgreSQL 17.7 |
| P5 | Dernier backup CNPG `Completed`, WAL archivé, `firstRecoverabilityPoint` relevé (états `.status`) | PASS RUNTIME (2026-12-15), avec écart : cluster `authentik-postgresql-restored` Ready, `ContinuousArchiving` vrai ; ObjectStore `authentik-r2-store` : `firstRecoverabilityPoint` 2026-11-29T02:05:58Z, dernier backup 2026-12-13T02:01:30Z (hebdomadaire, dimanche 02:00). Écart : un `Backup` ancien en échec (`authentik-pre-reset-1790714511`, 76 jours, sans effet). Il manque un backup **juste avant la fenêtre** : à créer à la demande |
| P6 | Restauration de la base : OP-010 (2026-12-07, RTO 8 min 02 s, RPO 27 s, 230 tables). Preuve valide ; ne pas la rejouer sans changement d'invariants CNPG (registre Atlas) | PASS RUNTIME (historique) |
| P7 | Reprise applicative OP-011 (connexion OIDC et champs chiffrés avec `AUTHENTIK_SECRET_KEY` sur la base restaurée) | NOT_TESTED, jamais obtenue |
| P8 | Volumétrie des événements : `SELECT count(*) FROM authentik_events_event;` | PASS RUNTIME (2026-12-15) : 728 lignes, 1608 kB ; base `app` 153 Mo ; rétention des événements 365 jours |
| P9 | Membres du rôle Read-only inventoriés ; retirer les non voulus avant la montée | PASS RUNTIME (2026-12-15) : groupe `authentik Read-only` sans membre |
| P10 | Rendu `helm template` 2026.11.0 comparé au rendu 2026.8.7 (aucun changement hors images et GeoIP) | PASS STATIC (2026-12-15) : mêmes 818 lignes ; seuls changent les tags d'image `server`, les labels de version et `checksum/secret`. Nos values gardent les chemins GeoLite2 : repli documenté, NOT_TESTED |
| P11 | Matrice de qualification de référence (section suivante) exécutée AVANT la montée sur 2026.8.7 | NOT_TESTED |

## Impact attendu

- Reconstruction des index d'événements : écritures de la table bloquées pendant la migration. Estimation de la documentation : 12 s pour 1 million de lignes, 66 s pour 10 millions. Notre table compte 728 lignes (P8) : la reconstruction devrait durer moins d'une seconde. La durée reste une déduction ; la mesure du nombre de lignes est un fait.
- Pendant la migration, les connexions OIDC peuvent ralentir ou échouer brièvement. Les applications dépendantes gardent leurs sessions déjà ouvertes (NOT_TESTED).
- PostgreSQL : une seule instance (aucune réplique de repli) ; ressources du cluster : requests 200m CPU et 512 Mi, limits 1000m CPU et 1 Gi (`database.yaml`). Usage mesuré le 2026-12-15 : PostgreSQL 50m CPU et 275 Mi ; serveur 20m et 722 Mi ; worker 63m et 281 Mi. Les pods serveur et worker n'ont ni requests ni limits (`resources: {}`). Données 178 Mo sur 40 Gi, WAL 1,5 Go sur 30 Gi : l'espace disque ne limite pas la migration.
- Fenêtre : hors heures d'usage familial. Durée cible : 15 minutes de service dégradé au maximum.

## Critères d'abandon

Abandonner et restaurer si l'un de ces points se produit pendant la fenêtre :

1. Le pod serveur ne passe pas `Ready` après 15 minutes.
2. Les logs serveur contiennent `migration inconsistency`.
3. Le paramètre Base URL est vide ou `/-/health/ready/` échoue.
4. Une connexion de référence (compte synthétique) échoue après la migration.
5. La base est saturée (disque ou mémoire) pendant la reconstruction des index.

## Sauvegarde et restauration

Source : documentation officielle (sauvegarde de PostgreSQL = partie la plus importante ; la page ne fournit aucun guide CNPG).

Avant la montée :

1. Vérifier l'état du dernier backup et de l'archivage (P5), en lecture seule.
2. Demander à Paul un backup à la demande (objet `Backup` CNPG) juste avant la fenêtre. La création d'un `Backup` est un changement de cluster : elle passe par GitOps (`backup-r2-initial.yaml` sert de modèle) ou par un mandat explicite de Paul.
3. Relever le `firstRecoverabilityPoint` et l'heure exacte du point de retour.

État après la montée (RUNTIME, lecture seule, 2026-12-15) : l'archivage WAL est actif (`ContinuousArchiving=True`, dernier backup réussi). Le dernier backup complet date du 2026-12-13 (avant la montée) ; le suivant est planifié le 2026-12-20 (`authentik-postgresql-weekly`). Aucun backup complet ne suit donc la migration 0010 (appliquée le 2026-12-15 vers 16:50Z). Le WAL couvre l'intervalle (rétention 14 jours). Risque accepté (Paul, 2026-12-15) : pas de backup à la demande ; le drill de restauration applicative OP-011 reste NOT_TESTED.

Restauration (retour arrière). Une montée contient une migration de schéma (0010) qui ne se défait pas : le retour arrière est une restauration de base, jamais un simple retour de version.

1. Arrêter authentik (serveur et worker) : mise à l'échelle à 0 par GitOps.
2. Restaurer le `Cluster` CNPG dans un nouveau cluster (modèle : `k8s/optional/authentik-restore-drill/`), par récupération ponctuelle (PITR) vers un instant **avant 2026-12-15T16:49Z**, à partir du backup complet du 2026-12-13 et du WAL archivé. Un backup complet seul ne restaure que son propre instant.
3. Vérifier les tables et l'intégrité (modèle du drill OP-010 : `pg_dump`, `pg_amcheck`).
4. Redémarrer authentik **en 2026.8.7** sur la base restaurée ; contrôler la connexion et un client OIDC.
5. Écrire le résultat dans le registre `Atlas/docs/registre-operations.md` avant de déclarer l'action finie.

Ne jamais démarrer une image 2026.8.7 sur une base déjà migrée vers 2026.11.0.

Ce qui ne remplace pas la restauration :

- `git revert` du bump ou retour en arrière d'Argo CD : `selfHeal` rétablit l'état de Git, et l'ancienne image refuserait la base migrée. À faire seulement après la restauration de la base.
- Reprise d'un seul objet (utilisateur, groupe, événement) : ces données n'existent que dans la base (utilisateurs créés hors Git, appartenances, événements, secrets clients OIDC générés). Les blueprints ne les recréent pas.

Restauration isolée : une restauration destructive (écrasement du cluster actif) est interdite sans mandat explicite de Paul.

## Procédure de migration (runbook ; exécutée le 2026-12-15 avec la dérogation décrite en conclusion)

Effets : redémarrage d'authentik, migration du schéma, indisponibilité courte de l'authentification.

1. Fenêtre annoncée ; P1 à P11 en `PASS` (le 2026-12-15, exécuté avec dérogation pour P5, P7 et P11 : voir conclusion).
2. Rendu de référence 2026.8.7 : `kustomize build --enable-helm k8s/infrastructure/auth/authentik > /tmp/authentik-8.7.yaml` (nécessite `helm`).
3. Backup à la demande (section précédente).
4. Merge de la PR de bump (`version: 2026.11.0` dans `kustomization.yaml`, pin de `check-v1-active-contract.sh`). Argo CD synchronise ; aucun `helm upgrade` ni `kubectl apply` manuel.
5. Surveiller : pod serveur et worker `Ready`, version (Dashboards > Overview), absence de `migration inconsistency`, outpost intégré à la même version (Applications > Outposts).
6. Si lent après la migration : `ANALYZE;` sur la base (peut tourner en service).
7. Exécuter la matrice de qualification (section suivante) ; comparer au résultat de référence P11.
8. Mettre à jour PLT-884, PLT-59 et le registre d'opérations.

## Matrice de qualification

États de la colonne « Statut » : relevés **avant** la montée (plan). Les résultats après la montée sont dans « Résultat de la montée ». Les lignes `NOT_TESTED` ci-dessous le sont toujours, sauf mention contraire dans cette section de résultat.

Identités synthétiques uniquement. Aucun compte familial réel. Aucun jeton, cookie ni secret dans les logs. Chaque test garde : commande ou procédure, résultat, date, environnement, logs expurgés, statut.

| Domaine | Vérification attendue | Niveau visé | Statut au 2026-12-15 |
|---|---|---|---|
| Login | Connexion et déconnexion d'un compte synthétique | RUNTIME | NOT_TESTED |
| OIDC | Authorization Code, redirect URIs strictes (Cloudflare Access, Home Assistant, Polyfin) | STATIC puis RUNTIME | STATIC PASS (`authentik-populations-contract-test.sh`, PR #2717) ; RUNTIME NOT_TESTED |
| Subject | `sub` identique après reconnexion (`hashed_user_id`) ; Paperless et Mealie gardent le subject e-mail | RUNTIME | NOT_TESTED |
| Claims | Claims OpenID et `groups` conformes pour chaque provider actif | RUNTIME | NOT_TESTED |
| Populations | Séparation `family` / `professional` / `friends` / `local-only` ; `local-only` refusé par Cloudflare Access | STATIC puis RUNTIME | STATIC PASS (#2717) ; RUNTIME NOT_TESTED |
| Invitations | Invitation professionnelle accorde `professional` seul ; famille accorde `family` + `local-only` | STATIC puis RUNTIME | STATIC PASS (#2717) ; RUNTIME NOT_TESTED |
| Applications | Accès conforme aux bindings, aucune application active sans binding | STATIC puis RUNTIME | STATIC PASS ; RUNTIME NOT_TESTED |
| Administration | `authentik-admins` seul groupe superuser ; aucun héritage depuis une population ; aucun compte de service admin | STATIC puis RUNTIME | STATIC PASS ; RUNTIME NOT_TESTED |
| MFA | État réel par population (`not_configured_action: skip`) | RUNTIME | NOT_TESTED |
| Révocation | Désactivation d'un compte : délai de perte d'accès mesuré, sessions et tokens révoqués | RUNTIME | NOT_TESTED |
| Outposts | Outpost intégré : version égale au serveur, `Health` vert | RUNTIME | NOT_TESTED |
| Blueprints | Import, validation (`POST /managed/blueprints/validate/` après la montée), réapplication | RUNTIME | NOT_TESTED |
| Migration | Version, `migration inconsistency` absent, santé PostgreSQL, ANALYZE | RUNTIME | NOT_TESTED |

## MFA

L'état connu est `not_configured_action: skip` : un compte sans appareil enrôlé se connecte sans MFA. Cette PR ne change rien.

Proposition (non appliquée, à qualifier de bout en bout avant toute application) :

1. Inventorier les appareils enrôlés par population (lecture seule).
2. Imposer WebAuthn ou TOTP au groupe `authentik-admins` d'abord (comptes opérateurs), avec un compte de secours testé.
3. Étendre à `professional` après enrôlement.
4. Garder `family` et `local-only` sans MFA tant que le parcours d'enrôlement n'est pas qualifié avec les utilisateurs.
5. Utiliser le dry-run de bindings de 2026.11 pour observer l'effet avant l'application (les policies d'expression s'exécutent vraiment : pas de policy à effet de bord).

## Arrivée et départ

- Création d'un compte : `docs/operations/authentik-human-accounts.md` (compte déclaré en Git, lien de définition du mot de passe, aucun mot de passe en Git).
- Invitation : un opérateur crée une invitation **liée au flux voulu** (`professional-invitation-enrollment` pour un professionnel, flux famille pour la famille), à durée courte et usage unique. Les flux partagent `operator-invitation-stage` : une invitation sans flux désigné fonctionnerait sur n'importe lequel.
- Départ : désactiver le compte, révoquer ses sessions et tokens, retirer les groupes, relever le délai de perte d'accès (critère de PLT-59). Ne jamais supprimer un groupe ou une appartenance sans preuve que plus aucun consommateur ne l'utilise.
- Le parcours réel de Maureen (PLT-176) n'est pas qualifié ici : aucun compte réel n'est créé par cette préparation.

## Nouveautés de 2026.11 : décision

| Fonction | Intérêt chez nous | Décision |
|---|---|---|
| Validation de blueprint par API (`POST /managed/blueprints/validate/`) | Contrôler les blueprints avant apply, en CI ou à la main | Utiliser après la montée ; jeton API admin requis ; lire aussi `imported` |
| `!KeyOf`, `!Context` à points | Portabilité des blueprints | Déjà en usage pour `!KeyOf` ; pas de refonte |
| Réapplication automatique | Les `!File` modifiés déclenchent la réapplication (découverte horaire) | Surveiller après rotation de secret ; la détection de dérive n'est pas documentée : NON CONFIRMÉ |
| Dry-run de bindings de policies | Observer une règle avant de l'appliquer | Utiliser pour le MFA conditionnel ; effets de bord des policies d'expression réels |
| Entitlements d'application | Rôles `creator`, `operator`, `publisher` de la Content Factory | Ne pas créer : aucune application consommatrice n'existe encore |
| Token exchange et OBO (RFC 8693, OBO depuis 2026.8) | Délégation d'identité aux agents (Hermes) | Évaluer au moment d'un cas réel : une identité distincte par agent, lecture seule par défaut, scopes minimaux, `act` pour la traçabilité, révocation par le compte d'agent. Authentik n'est pas la seule barrière : les applications et outils MCP appliquent aussi leurs droits |
| `refresh_token_revoke_family_on_reuse` | Durcir la réutilisation de refresh tokens | À évaluer avec la qualification de révocation |

## Actions nécessitant Paul

1. Lecture oracle-a1 (NetBird requis) pour confirmer qu'aucune instance Authentik n'y tourne (NOT_TESTED).
2. Un backup CNPG à la demande avant la fenêtre (P5) et la reprise applicative OP-011 (P7).
3. Autoriser (ou non) le merge de la PR de bump après P1 à P11.
4. Décider de l'enrôlement MFA par population.
5. Relire #2717, puis la partie 2 de la scission de #2716.
