# Authentik : comparaison de trois options de placement (PLT-409)

> **Statut :** dossier de décision. **La décision appartient à Paul et n'est pas prise** (§8).
> **Autorité :** homelab-infra `docs/decisions.md` > ce document. D-2026-12-07-01 et D-2026-12-07-05 : aucune cible présumée, aucune bascule avant la décision de Paul.
> **Portée :** document seul. Aucune migration, aucun changement de configuration, aucun secret lu.
> **Relevé :** 22/12/2026. kube-ops `f413ddb3a`, homelab-infra `c8d5684`. Mesures OKE : Grafana Cloud, lecture seule.
> **Étiquettes :** **[M]** mesuré (RUNTIME, daté) ; **[S]** lu dans le code ou le journal (STATIC) ; **[D]** documentation du fournisseur ; **[H]** hypothèse, non testée.

## 1. Conclusion

1. **Aucune application OKE n'utilise Authentik aujourd'hui.** La seule application déclarée sur OKE est `whoami`, protégée par un jeton de service Cloudflare Access **[S]**. Le besoin du ticket est donc futur.
2. **OKE n'a plus la place prévue par le ticket.** Il reste 2 pods libres au budget, pas « environ 10 » **[S]**. Les options 1 et 2 en demandent 3 pour servir des connexions. Il faut d'abord libérer de la place.
3. **L'option 2 n'est pas une haute disponibilité.** Un réplica PostgreSQL est en lecture seule et sa promotion est un geste volontaire **[D]**. Sans promotion, elle ne sert aucune connexion quand le homelab tombe **[H]**. La promotion ne suffit pas : `auth.smadja.dev` pointe vers le tunnel du homelab, et le chemin normal pour le changer (OpenTofu par ARC) tourne sur le homelab **[S]**. Homelab mort, il reste le bris de glace local, escaladé à Paul (§5).
4. **L'option 3 a deux variantes.** Les applications Access « famille » actuelles n'acceptent qu'Authentik comme fournisseur d'identité **[S]**. Les copier sur OKE garderait la dépendance au homelab. Il faut une méthode de connexion indépendante (variante 3b).
5. **Un préalable manque aux options 1 et 2.** La base est restaurable **[M]**, mais la reprise applicative (connexion OIDC, champs chiffrés) est `NOT_TESTED`.
6. **Pas de verrouillage circulaire trouvé entre Authentik et l'accès d'administration à OKE.** Aucun maillon déclaré en code ne passe par Authentik **[S]**. Le fournisseur de connexion du compte NetBird n'est pas lisible dans les dépôts : `NOT_PROVEN` (§3.6).

Avis de l'agent, non décisionnel : garder Authentik sur Talos et retenir 3b pour la première application OKE qui a besoin d'une connexion humaine. Rouvrir le choix sur un des signaux du §7.

## 2. Options

| | Description |
| --- | --- |
| **1. Déplacer** | Serveur, worker et base CNPG sur OKE. Le homelab devient client d'OKE. Même issuer `auth.smadja.dev`. |
| **2. Répliquer** | Le homelab reste primaire. OKE garde une base en réplica depuis l'archive R2. Serveur et worker OKE à 0, démarrés après promotion (actif-passif), puis bascule de `auth.smadja.dev` vers le tunnel d'OKE. |
| **3a. Maintenir, Access avec Authentik** | Authentik reste sur Talos. Access protège les applications OKE avec l'IdP Authentik existant. |
| **3b. Maintenir, Access indépendant** | Authentik reste sur Talos. Access protège les applications OKE avec une méthode sans homelab : code à usage unique par e-mail, autre IdP, ou jeton de service pour les machines. |

Le ticket décrit 3b (« aucun IdP du homelab pour elles »). 3a est notée parce que c'est la configuration existante.
Écarté par le ticket : un OIDC local par application OKE (multiplie les identités).

## 3. Faits

### 3.1 Authentik aujourd'hui

| Fait | Niveau | Source |
| --- | --- | --- |
| Chart `2026.11.0`, 1 serveur, 1 worker, base CNPG à 1 instance, sur Talos | [S] | `k8s/infrastructure/auth/authentik/` |
| 34 applications, 35 providers, base de 150 Mo | [M] 07/12 | PLT-703, comptes de la base restaurée |
| Mémoire : serveur 584 Mi, worker 280 Mi, PostgreSQL 215 Mi, soit 1 079 Mi | [M] 15/11, version 2026.8.3 | homelab-infra `docs/architecture/oke-migration-plan.md` §1 |
| Mémoire en version 2026.11.0 | NOT_TESTED | série absente de Grafana Cloud |
| Requests : worker 100m / 512 Mi, PostgreSQL 200m / 512 Mi, sidecar Barman 50m / 128 Mi ; aucune pour le serveur | [S] | `values.yaml`, `database.yaml`, `database-r2.yaml` |
| L'image `server:2026.11.0` existe en `linux/arm64` | [M] 22/12 | index du registre `ghcr.io/goauthentik/server` |
| Sessions et tâches de fond dans PostgreSQL | [D] | [configuration](https://docs.goauthentik.io/install-config/configuration/) |
| Minimum annoncé pour une installation Docker Compose : 2 cœurs, 2 Go | [D] | [Docker Compose](https://docs.goauthentik.io/install-config/install/docker-compose/) |
| L'outpost embarqué sert Hubble, joint par une adresse interne du homelab | [S] | `blueprints/apps-hubble.yaml` |
| Le homelab est considéré allumé 24 h/24 ; l'extinction nocturne qui motivait la migration n'existe plus | [S] | D-2026-11-16-07, contre D-2026-11-15-11 |

### 3.2 Restauration

| Preuve | Statut | Source |
| --- | --- | --- |
| Base restaurée depuis R2, isolée, sur le homelab | **PASS** RUNTIME 07/12 : RTO 8 min 02 s, RPO observé 27 s, pire cas environ 15 min (`archive_timeout`) | Atlas `docs/registre-operations.md` OP-010, `docs/operations/isolated-restore-drills.md` |
| Même restauration depuis la montée en 2026.11.0 (15/12) | NOT_TESTED | `docs/operations/authentik-upgrade-2026-11.md` |
| Connexion OIDC, `AUTHENTIK_SECRET_KEY`, champs chiffrés après restauration | **NOT_TESTED** | OP-011 |
| Restauration de la base sur OKE | NOT_TESTED | aucun drill |

Le commentaire du 13/12 du ticket note la restauration `NOT_TESTED`. C'est exact pour la reprise applicative seulement : la base est prouvée depuis le 07/12.

### 3.3 Capacité d'OKE

`bash scripts/oke-capacity.sh` (22/12, contrôle PASS). Entrées de `capacity.yaml` relevées le 07/12, CPU des pods gérés par OKE non mesuré.

| Ressource | Allouable | Socle | Réserve | Budget des applications | Après `whoami` |
| --- | --- | --- | --- | --- | --- |
| CPU | 1 830m | 990m | 50m | 790m | 780m |
| Mémoire | 8 650 Mi | 3 285 Mi | 441 Mi | 4 924 Mi | 4 908 Mi |
| Pods | 35 | 31 | 1 | 3 | **2** |

Contrôle live **[M]**, 22/12 : 30 pods avec conteneur actif, 2,6 Gio utilisés, pic de 2,7 Gio sur 7 jours. Le budget compte en plus les places du runner et des CronJobs : c'est lui qui fait foi en CI.

| Besoin | Pods | CPU / mémoire (estimation, NOT_TESTED) | Tient aujourd'hui ? |
| --- | --- | --- | --- |
| Option 1 | 3 (serveur, worker, base) | 500m / 1,5 Gio | CPU et mémoire oui ; **pods non** (3 pour 2) |
| Option 2 au repos | 1 (base réplica) | non estimé séparément | oui |
| Option 2 après promotion | 3 | 500m / 1,5 Gio | **pods non** |
| Option 3 | 0 | 0 | oui |

Le ticket donne 500m / 1,5 Gio pour l'option 2 seulement. Le même ordre de grandeur est repris ici pour l'option 1. Les 2 pods libres sont calculés après la réserve d'un pod de mise à jour (`reserve.surge.pods: 1`) : elle n'est pas à compter une seconde fois.

Autres contraintes :

- un seul nœud, quota Always Free de 2 OCPU / 12 Go et 200 Go de volumes **[D]** ([Oracle](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm)) ; une mise à jour du nœud est une coupure **[S]** (`docs/operations/argo-app-descriptor.md`) ;
- le contrôle CI refuse l'état `persistent` sur OKE, et `replicated-offsite` ne lève pas encore le refus des volumes durables **[S]** : les options 1 et 2 demandent de changer ce garde-fou ;
- l'opérateur CNPG et le plugin Barman sont déjà dans le socle d'OKE **[S]** ; aucun volume ni base n'y tourne (relevé du 08/12, PLT-760).

### 3.4 Exposition et Cloudflare Access

| Fait | Niveau | Source |
| --- | --- | --- |
| `auth.smadja.dev` est un CNAME proxifié vers le tunnel du homelab, sans Access devant | [S] | homelab-infra `terraform/cloudflare/modules/tunnel/main.tf`, `docs/operations/public-routes-inventory.md` |
| Ce CNAME est explicite : il change par une PR homelab-infra et un apply de la racine `cloudflare`, pas par kube-ops | [S] | même module, ressource `auth_smadja_dev` |
| Le tunnel d'OKE est distinct et n'a pas de joker : chaque nom demande une règle d'ingress explicite, sinon 404. Aucune règle pour `auth.smadja.dev` | [S] | homelab-infra `terraform/cloudflare/oracle-a1.tf` |
| Tout apply Cloudflare passe par ARC ; l'apply local est un bris de glace, ARC en panne, escaladé à Paul | [S] | D-2026-11-14-04, D-2026-11-25-02 |
| Les runners de homelab-infra (`homelab-infra-ci-arc`, `homelab-iac-pilot-arc`) tournent sur le homelab ; le runner d'OKE ne sert que kube-ops | [S] | `k8s/optional/github-actions-arc-homelab-infra/`, `k8s/optional/github-actions-arc-homelab-iac-pilot/`, `k8s/clusters/oracle-a1/arc-runner/values.yaml` |
| L'état OpenTofu de la racine `cloudflare` est sur OCI Object Storage, hors homelab | [S] | homelab-infra `terraform/cloudflare/backend.tf` |
| Les applications Access « famille » ont `allowed_idps` = Authentik seul | [S] | homelab-infra `terraform/cloudflare/access-family.tf` |
| Access accepte plusieurs IdP en même temps, et un code à usage unique sans IdP | [D] | [IdP](https://developers.cloudflare.com/cloudflare-one/integrations/identity-providers/), [code à usage unique](https://developers.cloudflare.com/cloudflare-one/integrations/identity-providers/one-time-pin/) |
| Une session Access valide n'appelle pas l'IdP ; 24 h par défaut | [D] | [sessions](https://developers.cloudflare.com/cloudflare-one/access-controls/access-settings/session-management/) |
| Offre gratuite Zero Trust : 50 utilisateurs | [D] | [tarifs](https://www.cloudflare.com/plans/zero-trust-services/) |
| Une politique par adresse e-mail, valeur hors Git, est déjà codée pour Backstage sur OKE (désactivée) | [S] | homelab-infra `terraform/cloudflare/oracle-a1.tf` |
| Les règles par e-mail et le code par e-mail sont rejetés pour les services famille | [S] | homelab-infra `docs/architecture/cloudflare-access-family-services.md` §B.2 et §B.5 |

### 3.5 Réplication CNPG

Source **[D]** : [Replica clusters](https://github.com/cloudnative-pg/cloudnative-pg/blob/main/docs/src/replica_cluster.md).

- Un réplica peut suivre l'archive WAL d'un stockage objet, sans lien réseau direct entre les clusters. L'archive R2 existe déjà.
- Une bascule propre passe par la rétrogradation du primaire, puis un `promotionToken` donné au réplica. Sans jeton, c'est un failover : l'ancien primaire est à reconstruire.
- Si le homelab est déjà tombé, le jeton ne peut pas être produit **[H]** : une promotion d'urgence impose de reconstruire la base du homelab au retour.
- Authentik envoie ses écritures au primaire, même avec des réplicas de lecture **[D]**. Une connexion écrit une session en base, donc un Authentik branché sur le seul réplica ne devrait pas ouvrir de session **[H]**.

### 3.6 Accès d'administration à OKE et risque de verrouillage circulaire

Question : si Authentik tourne sur OKE et tombe, peut-on encore entrer dans OKE pour le réparer ?

**Réponse : oui d'après le code, `NOT_PROVEN` au niveau du compte NetBird.** Le chemin est : Mac de Paul, NetBird, routeur NetBird dans OKE, API privée d'OKE.

| Maillon | Dépend d'Authentik ? | Niveau | Source |
| --- | --- | --- | --- |
| Connexion à l'API OKE | Non : kubeconfig et jeton viennent de la CLI OCI, avec la clé API de Paul lue dans Doppler. API jointe par adresse IP | [S] | `scripts/oke-admin.sh` |
| Plan de contrôle NetBird | Non : NetBird Cloud, hors du homelab et d'OKE | [S] | homelab-infra `terraform/netbird/` |
| Règle d'accès à l'API (TCP 6443) | Non : groupe `Admin`, pair du Mac désigné par son identifiant, aucun objet IdP | [S] | homelab-infra `terraform/netbird/` |
| Routeur NetBird d'OKE | Non : clé d'installation à usage unique, état conservé sur le nœud | [S] | `k8s/clusters/oracle-a1/netbird-router/` |
| Client NetBird, OCI ou Doppler dans Authentik | Aucun déclaré | [S] | `k8s/infrastructure/auth/authentik/extra/blueprints/` |
| Argo CD d'OKE | Non : sans ingress ni SSO, administrateur local par redirection de port | [S] | `k8s/clusters/oracle-a1/bootstrap/values.yaml` |
| Connexion de Paul à son compte NetBird | **`NOT_PROVEN`** : fournisseur et offre du compte absents des dépôts | — | à lire par Paul dans la console NetBird |

Ce qui est connu sur le dernier maillon :

- Un IdP OIDC comme Authentik demande l'offre Team de NetBird ; l'offre gratuite passe par Google, Microsoft ou GitHub **[D]** ([NetBird](https://docs.netbird.io/manage/team/single-sign-on)). homelab-infra `docs/operations/fleet-android-grapheneos.md` retient l'offre gratuite, sans preuve lue sur le compte.
- La session du Mac expire : pair `login_expired: true` au relevé du 13/12 **[M]** (homelab-infra, run 49164118240). Une nouvelle connexion est donc nécessaire avant une intervention. Si elle passait par Authentik, la panne bloquerait l'accès.

Risques à retenir :

1. **La boucle serait créée par un changement de compte.** Authentik sur OKE, plus NetBird connecté par Authentik : Authentik en panne ferme le VPN qui sert à le réparer. Avec l'option 1, et l'option 2 après promotion, ne pas prendre Authentik comme IdP de NetBird, d'OCI ou de Doppler.
2. **Une autre boucle existe déjà, sans lien avec Authentik.** Le routeur NetBird tourne dans le cluster qu'il ouvre : si OKE ou ce pod tombe, le chemin NetBird tombe aussi **[S]**. Après un remplacement du nœud, il faut une nouvelle clé d'installation. Avec l'option 1, cette panne coupe en même temps la connexion de toutes les applications.
3. **La sortie de secours est OCI Bastion**, `homelab-bastion`, indépendant de NetBird, du cluster, du homelab et d'Authentik **[S]** (homelab-infra `terraform/netbird/README.md`). Ce README le dit testé, mais aucune preuve datée d'une session n'a été trouvée sur le cluster recréé le 21/11 : `NOT_TESTED` pour ce cluster.

## 4. Comparaison

« SSO » = nouvelle connexion par Authentik. Sauf mention, les effets sont déduits du code et de la documentation (**[H]**), aucune panne n'a été jouée. PLT-762 (test « homelab éteint ») a été abandonné le 17/12.

| Critère | 1. Déplacer | 2. Répliquer | 3a. Access + Authentik | 3b. Access indépendant |
| --- | --- | --- | --- | --- |
| Homelab éteint : applications OKE | SSO disponible | **SSO coupé** tant que ces gestes ne sont pas tous faits : promotion de la base, démarrage du serveur et du worker, règle d'ingress du tunnel OKE, bascule du CNAME. Le dernier passe par le bris de glace de Paul ; délai NOT_TESTED | Nouvelles connexions coupées ; sessions Access en cours valides | **Connexions disponibles** |
| OKE tombe : applications homelab | **SSO coupé pour toutes** | Aucun effet, sauf si OKE est promu | Aucun effet | Aucun effet |
| Surface d'exposition | IdP, base et secrets clients OIDC sur OKE, domaine à surface supérieure (PLT-763) | Mêmes données et secrets copiés sur OKE ; l'IdP existe à deux endroits | Inchangée pour l'IdP ; une application Access par service OKE | Comme 3a, plus une seconde méthode de connexion à gérer |
| CPU, mémoire, pods OKE | 500m / 1,5 Gio / 3 pods : **dépasse les pods** | 1 pod au repos, 3 après promotion : **dépasse les pods** | 0 | 0 |
| Volume OKE | Au moins 1 (50 Go minimum) | Au moins 1 (50 Go minimum) | 0 | 0 |
| Complexité et dette | Élevée une fois : outpost distant, DNS LAN, politiques réseau, garde-fou d'état | **Élevée en continu** : deux déploiements à la même version, retard du réplica à surveiller, procédure de promotion et de bascule du nom à rejouer | Faible | Faible à moyenne : liste d'accès hors Authentik |
| Accès d'administration à OKE si Authentik tombe | Pas de dépendance trouvée en code ; compte NetBird `NOT_PROVEN` (§3.6) | Idem | Idem | Idem |
| Réversibilité | Retour par CNAME ; les écritures faites sur OKE sont perdues sans synchronisation inverse | Bonne avant promotion ; après promotion d'urgence, base homelab à reconstruire et CNAME à remettre | Forte | Forte |
| Restauration prouvée | Base PASS (homelab) ; reprise applicative et OKE NOT_TESTED : **bloquant** | Idem : **bloquant** | Non requise pour ce choix | Non requise pour ce choix |
| Coupure du login pendant la bascule | 15 à 30 min estimées, non mesurées | Aucune à la mise en place ; coupure à chaque promotion | Aucune | Aucune |
| Redirect URIs | Inchangées si l'issuer reste `auth.smadja.dev` | Idem | Une seule, déjà déclarée (callback Access) | Aucune côté Authentik |
| Outposts | Hubble à servir par un outpost séparé sur le homelab | Hubble coupé si OKE est promu | Aucun effet | Aucun effet |
| Mandat de Paul (données, exposition) | **Oui**, les deux | **Oui**, les deux | Exposition de chaque application OKE | Exposition de chaque application OKE, et choix de la méthode |

## 5. Points à savoir par option

### Option 1

- Elle inverse la dépendance : une panne d'OKE coupe la connexion d'Argo CD homelab, de Grafana, de Home Assistant et des applications famille. Les accès de secours (kubeconfig Talos, administrateur local Argo CD) sont à tester avant.
- **28 fichiers clients ouvrent une sortie réseau vers Authentik** **[S]** : 17 par le nom `auth.smadja.dev`, 27 par le namespace `auth`, 16 par les deux. Ils sont à reprendre ; la liste et la méthode sont dans « Inventaire réseau » ci-dessous. Le plan du 15/11 (homelab-infra `docs/architecture/oke-migration-plan.md` §1) comptait 17 politiques et 10 fichiers `hostAliases`.
- Les pods Polyfin et BookOrbit résolvent `auth.smadja.dev` vers la Gateway interne par `hostAliases` **[S]**. Tous ces chemins sont à reprendre un par un.
- La mise en place demande aussi la règle d'ingress du tunnel OKE et la bascule du CNAME, par ARC, donc avec le homelab allumé. Une fois faite, une panne du homelab ne demande plus de changer le nom.
- Sur le LAN, les connexions passeraient par Internet et Cloudflare.
- Rappel des conditions en vigueur (D-2026-11-15-14, D-2026-12-07-05) : répétition réussie, retour arrière écrit, aucun apply parallèle, gel des changements Authentik, preuve USER, retrait du homelab réservé à Paul.

#### Inventaire réseau

Commande, depuis la racine de kube-ops (révision `f413ddb3a`) :

```bash
git grep -lE 'matchName"?: *"?auth\.smadja\.dev|io\.kubernetes\.pod\.namespace"?: *"?auth"?([ ,}]|$)' -- 'k8s/*.yaml' 'k8s/*.yml' 'k8s/*.json'
```

Elle rend **32 fichiers**. Le sens de chaque règle (entrée ou sortie) a ensuite été lu.

| Groupe | Fichiers |
| --- | --- |
| Clients, sortie vers Authentik | **28** |
| Côté Authentik, à ne pas compter comme clients | 3 |
| Garde-fou des previews | 1 |

Clients (chemins sous `k8s/`) :

- applications (11) : `applications/catalog/grist/app.yaml`, `applications/catalog/miniflux/networkpolicy.yaml`, `applications/catalog/silverbullet/networkpolicy.yaml` (retiré, PLT-1110), `applications/games/romm/networkpolicy.yaml`, `applications/media/aiostreams/networkpolicy.yaml`, `applications/media/bookorbit/networkpolicy.yaml`, `applications/media/polyfin/kustomization.yaml`, `applications/media/polyfin/networkpolicy.yaml`, `applications/platform/matrix/networkpolicy.yaml`, `applications/platform/mcp-gateway/network-policy.yaml`, `applications/platform/optio/networkpolicy.yaml` ;
- politiques centrales et sondes (7) : `infrastructure/monitoring/blackbox/networkpolicy.yaml`, `infrastructure/network/policies/clusterwide/allow-matrix-mas-oidc-egress.yaml`, et sous `infrastructure/network/policies/applications/` : `ai/karakeep/allow-karakeep-access.yaml`, `automation/home-assistant/allow-home-assistant-access.yaml`, `media/immich/allow-immich-access.yaml`, `media/media/allow-media-access.yaml`, `web/pinepods/allow-pinepods-access.yaml` ;
- Hermes (4) : `bootstrap/argocd-root/hermes-engineering-application.yaml`, `bootstrap/argocd-root/hermes-personal-tenants-applicationset.yaml`, et leurs sources `optional/hermes-engineering/values.json`, `optional/hermes-personal/applicationset.template.json` ;
- autres fichiers de `optional/` (6) : `optional/lasuite/networkpolicy.yaml`, `optional/lasuite-e2e/networkpolicy.yaml`, `optional/orilue-api/networkpolicy.yaml`, `optional/personal-ai-2026/librechat/networkpolicy.yaml`, `optional/rustical/networkpolicy.yaml`, `optional/sparkyfitness/networkpolicy.yaml`.

Côté Authentik (3) : `infrastructure/network/policies/auth/allow-authentik-access.yaml` (Authentik lui-même), `infrastructure/network/policies/database/allow-postgresql-access.yaml` (entrée vers la base ; jamais appliqué, retiré le 25/12/2026), `infrastructure/monitoring/hubble/ciliumnetworkpolicy.yaml` (entrée depuis l'outpost). Previews (1) : `previews/guardrails/network-policy.yaml`.

Limites :

- ce sont des fichiers, pas des applications : Hermes, Matrix et Polyfin en ont plusieurs. L'état actif ou dormant de chacun n'a pas été vérifié ;
- la commande ne voit que les règles qui nomment Authentik. Mealie, Sure, Vikunja, Paperless, Invoice Ninja, Argo CD, Grafana et RHDH citent l'émetteur `auth.smadja.dev` sans règle nominative : ce sont aussi des clients à tester ;
- plusieurs politiques ouvrent en plus l'adresse de la Gateway interne (`10.0.20.192/32`), à revoir si le nom ne passe plus par elle.

### Option 2

- Elle protège surtout les données et le délai de reprise. Or l'archive R2 donne déjà une base restaurée en environ 8 min sur le homelab **[M]**.
- **Promouvoir la base ne rétablit pas la connexion.** Homelab éteint, le nom pointe encore vers un tunnel sans origine. Il faut aussi :
  1. une règle d'ingress `auth.smadja.dev` vers le service Authentik d'OKE sur le tunnel `oracle-a1`. Elle peut être posée d'avance par ARC : sans CNAME vers ce tunnel, elle ne reçoit pas de trafic **[H]** ;
  2. le CNAME `auth.smadja.dev` vers le tunnel d'OKE. Il ne peut pas être changé d'avance sans couper le homelab.
- **Chemin d'application quand le homelab est mort.** ARC pour homelab-infra est mort avec lui. Il reste `scripts/live-tofu.sh` ou `just apply` depuis le poste de Paul, en bris de glace escaladé à Paul (D-2026-11-14-04). L'état OpenTofu et Doppler sont hors du homelab, donc ce chemin paraît praticable **[H]** ; il n'a jamais été joué dans ce scénario (NOT_TESTED). PLT-766 (chemin de secours sans homelab) est ouvert et ne couvre pas la racine `cloudflare`.
- L'option 2 n'est donc pas une reprise autonome : elle dépend de la présence de Paul, et le retour du homelab demande de remettre le CNAME.
- Promouvoir OKE pendant une coupure courte coûte plus cher que d'attendre : l'ancien primaire est à reconstruire.
- Risque propre : deux Authentik actifs sur deux bases divergentes, si le homelab revient sans être rétrogradé.

### Option 3

- Access protège une route web. Il ne donne pas d'identité à l'application par OIDC. Une application qui exige des comptes, des groupes ou un client natif (calendrier, mobile, TV) n'est pas couverte par 3b seule.
- 3b crée une seconde liste d'accès : retirer une personne d'Authentik ne la retire pas d'Access.
- Pour des proches, 3b contredit la conception actuelle (Authentik seul IdP, pas de code par e-mail). Elle convient aux applications d'administration et aux machines. L'étendre à la famille demande un accord explicite de Paul.
- Un jeton de service suffit pour les agents et les sondes, comme pour `whoami`.

## 6. Preuves manquantes

| À prouver | Utile pour | Comment | Qui |
| --- | --- | --- | --- |
| Reprise applicative (OP-011) : connexion OIDC, champs chiffrés, en 2026.11.0 | 1 et 2, et la reprise du homelab dans tous les cas | Extension du drill isolé, sans exposition | agent mandaté ; la clé `AUTHENTIK_SECRET_KEY` impose un accord |
| Mémoire et CPU en 2026.11.0 | 1 et 2 | Prometheus du homelab, lecture seule | agent |
| Requests réelles des pods gérés par OKE | 1 et 2 | relevé, puis `capacity.yaml` | agent |
| Au moins 1 pod libéré (3 demandés, 2 libres, pod de mise à jour déjà réservé) | 1 et 2 | choix de ce qui sort d'OKE | Paul |
| Séparation des identités R2 et des secrets d'OKE | 1 et 2 | PLT-763 | agent local |
| Bascule de `auth.smadja.dev` vers OKE avec ARC indisponible : règle d'ingress, CNAME, connexion réelle, retour, délai mesuré | 2 | procédure écrite, puis répétition sur un nom de test par le bris de glace | Paul (bris de glace, exposition) ; agent pour la procédure |
| Fournisseur de connexion et offre du compte NetBird | 1 et 2 (verrouillage circulaire, §3.6) | lecture de la console NetBird, sans changement | Paul |
| Session OCI Bastion jusqu'à l'API du cluster actuel, NetBird coupé | 1 et 2 | une session, lecture seule, date et durée notées | Paul ou agent mandaté |
| Tenue de 3b sans homelab | 3b | première application réelle, connexion avec Authentik indisponible | agent, puis Paul (USER) |

## 7. Signaux pour rouvrir le choix

- Une application OKE a besoin d'OIDC, de groupes ou d'un client natif : 3b ne suffit plus.
- Le homelab cesse d'être allumé en permanence, ou une panne d'Authentik gêne un usage réel.
- La capacité d'OKE change (pods, second nœud gratuit).

Sans un de ces signaux, les options 1 et 2 ajoutent du risque et du code sans utilisateur sur OKE.

## 8. Décision de Paul

**Non prise.** Ce document ne vaut pas accord. La décision s'inscrit dans homelab-infra `docs/decisions.md`, par une PR que Paul merge.

- [ ] Option 1 : déplacer sur OKE
- [ ] Option 2 : répliquer (actif-passif)
- [ ] Option 3a : maintenir, Access avec Authentik
- [ ] Option 3b : maintenir, Access avec une méthode indépendante (à préciser : code par e-mail, autre IdP)
- [ ] Report, avec une date ou un signal du §7

Les options 1 et 2 demandent en plus un `MANDAT` (données et exposition) et les preuves du §6 avant toute bascule.
