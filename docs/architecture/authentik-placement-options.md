# Authentik : comparaison de trois options de placement (PLT-409)

> **Statut :** dossier de décision. **La décision appartient à Paul et n'est pas prise** (§8).
> **Autorité :** homelab-infra `docs/decisions.md` > ce document. D-2026-12-07-01 et D-2026-12-07-05 : aucune cible présumée, aucune bascule avant la décision de Paul.
> **Portée :** document seul. Aucune migration, aucun changement de configuration, aucun secret lu.
> **Relevé :** 22/12/2026. kube-ops `b9085a4d4`, homelab-infra `d269f32e`. Mesures OKE : Grafana Cloud, lecture seule.
> **Étiquettes :** **[M]** mesuré (RUNTIME, daté) ; **[S]** lu dans le code ou le journal (STATIC) ; **[D]** documentation du fournisseur ; **[H]** hypothèse, non testée.

## 1. Conclusion

1. **Aucune application OKE n'utilise Authentik aujourd'hui.** La seule application déclarée sur OKE est `whoami`, protégée par un jeton de service Cloudflare Access **[S]**. Le besoin du ticket est donc futur.
2. **OKE n'a plus la place prévue par le ticket.** Il reste 2 pods libres au budget, pas « environ 10 » **[S]**. Les options 1 et 2 en demandent 3 pour servir des connexions. Il faut d'abord libérer de la place.
3. **L'option 2 n'est pas une haute disponibilité.** Un réplica PostgreSQL est en lecture seule et sa promotion est un geste volontaire **[D]**. Sans promotion, elle ne sert aucune connexion quand le homelab tombe **[H]**.
4. **L'option 3 a deux variantes.** Les applications Access « famille » actuelles n'acceptent qu'Authentik comme fournisseur d'identité **[S]**. Les copier sur OKE garderait la dépendance au homelab. Il faut une méthode de connexion indépendante (variante 3b).
5. **Un préalable manque aux options 1 et 2.** La base est restaurable **[M]**, mais la reprise applicative (connexion OIDC, champs chiffrés) est `NOT_TESTED`.

Avis de l'agent, non décisionnel : garder Authentik sur Talos et retenir 3b pour la première application OKE qui a besoin d'une connexion humaine. Rouvrir le choix sur un des signaux du §7.

## 2. Options

| | Description |
| --- | --- |
| **1. Déplacer** | Serveur, worker et base CNPG sur OKE. Le homelab devient client d'OKE. Même issuer `auth.smadja.dev`. |
| **2. Répliquer** | Le homelab reste primaire. OKE garde une base en réplica depuis l'archive R2. Serveur et worker OKE à 0, démarrés après promotion (actif-passif). |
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

| Besoin | Pods | CPU / mémoire (estimation du ticket, NOT_TESTED) | Tient aujourd'hui ? |
| --- | --- | --- | --- |
| Option 1 | 3 (serveur, worker, base) | 500m / 1,5 Gio | CPU et mémoire oui ; **pods non** (3 pour 2) |
| Option 2 au repos | 1 (base réplica) | non estimé séparément | oui |
| Option 2 après promotion | 3 | 500m / 1,5 Gio | **pods non** |
| Option 3 | 0 | 0 | oui |

Autres contraintes :

- un seul nœud, quota Always Free de 2 OCPU / 12 Go et 200 Go de volumes **[D]** ([Oracle](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm)) ; une mise à jour du nœud est une coupure **[S]** (`docs/operations/argo-app-descriptor.md`) ;
- le contrôle CI refuse l'état `persistent` sur OKE, et `replicated-offsite` ne lève pas encore le refus des volumes durables **[S]** : les options 1 et 2 demandent de changer ce garde-fou ;
- l'opérateur CNPG et le plugin Barman sont déjà dans le socle d'OKE **[S]** ; aucun volume ni base n'y tourne (relevé du 08/12, PLT-760).

### 3.4 Exposition et Cloudflare Access

| Fait | Niveau | Source |
| --- | --- | --- |
| `auth.smadja.dev` est un CNAME proxifié vers le tunnel du homelab, sans Access devant | [S] | homelab-infra `terraform/cloudflare/modules/tunnel/main.tf`, `docs/operations/public-routes-inventory.md` |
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

## 4. Comparaison

« SSO » = nouvelle connexion par Authentik. Sauf mention, les effets sont déduits du code et de la documentation (**[H]**), aucune panne n'a été jouée. PLT-762 (test « homelab éteint ») a été abandonné le 17/12.

| Critère | 1. Déplacer | 2. Répliquer | 3a. Access + Authentik | 3b. Access indépendant |
| --- | --- | --- | --- | --- |
| Homelab éteint : applications OKE | SSO disponible | SSO coupé jusqu'à la promotion manuelle, puis disponible | Nouvelles connexions coupées ; sessions Access en cours valides | **Connexions disponibles** |
| OKE tombe : applications homelab | **SSO coupé pour toutes** | Aucun effet, sauf si OKE est promu | Aucun effet | Aucun effet |
| Surface d'exposition | IdP, base et secrets clients OIDC sur OKE, domaine à surface supérieure (PLT-763) | Mêmes données et secrets copiés sur OKE ; l'IdP existe à deux endroits | Inchangée pour l'IdP ; une application Access par service OKE | Comme 3a, plus une seconde méthode de connexion à gérer |
| CPU, mémoire, pods OKE | 500m / 1,5 Gio / 3 pods : **dépasse les pods** | 1 pod au repos, 3 après promotion : **dépasse les pods** | 0 | 0 |
| Volume OKE | Au moins 1 (50 Go minimum) | Au moins 1 (50 Go minimum) | 0 | 0 |
| Complexité et dette | Élevée une fois : outpost distant, DNS LAN, politiques réseau, garde-fou d'état | **Élevée en continu** : deux déploiements à la même version, retard du réplica à surveiller, procédure de promotion à rejouer | Faible | Faible à moyenne : liste d'accès hors Authentik |
| Réversibilité | Retour par CNAME ; les écritures faites sur OKE sont perdues sans synchronisation inverse | Bonne avant promotion ; après promotion d'urgence, base homelab à reconstruire | Forte | Forte |
| Restauration prouvée | Base PASS (homelab) ; reprise applicative et OKE NOT_TESTED : **bloquant** | Idem : **bloquant** | Non requise pour ce choix | Non requise pour ce choix |
| Coupure du login pendant la bascule | 15 à 30 min estimées, non mesurées | Aucune à la mise en place ; coupure à chaque promotion | Aucune | Aucune |
| Redirect URIs | Inchangées si l'issuer reste `auth.smadja.dev` | Idem | Une seule, déjà déclarée (callback Access) | Aucune côté Authentik |
| Outposts | Hubble à servir par un outpost séparé sur le homelab | Hubble coupé si OKE est promu | Aucun effet | Aucun effet |
| Mandat de Paul (données, exposition) | **Oui**, les deux | **Oui**, les deux | Exposition de chaque application OKE | Exposition de chaque application OKE, et choix de la méthode |

## 5. Points à savoir par option

### Option 1

- Elle inverse la dépendance : une panne d'OKE coupe la connexion d'Argo CD homelab, de Grafana, de Home Assistant et des applications famille. Les accès de secours (kubeconfig Talos, administrateur local Argo CD) sont à tester avant.
- 14 fichiers de politique réseau citent `auth.smadja.dev`, et les pods Polyfin et BookOrbit le résolvent vers la Gateway interne **[S]**. Ces chemins sont à reprendre un par un.
- Sur le LAN, les connexions passeraient par Internet et Cloudflare.
- Rappel des conditions en vigueur (D-2026-11-15-14, D-2026-12-07-05) : répétition réussie, retour arrière écrit, aucun apply parallèle, gel des changements Authentik, preuve USER, retrait du homelab réservé à Paul.

### Option 2

- Elle protège surtout les données et le délai de reprise. Or l'archive R2 donne déjà une base restaurée en environ 8 min sur le homelab **[M]**.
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
| Au moins 1 pod libéré, 2 avec un pod de mise à jour du serveur | 1 et 2 | choix de ce qui sort d'OKE | Paul |
| Séparation des identités R2 et des secrets d'OKE | 1 et 2 | PLT-763 | agent local |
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
