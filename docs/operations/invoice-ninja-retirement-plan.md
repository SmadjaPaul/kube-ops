# Invoice Ninja — inventaire d'usage et plan de retrait réversible (PLT-737)

Invoice Ninja n'est plus un prérequis du formulaire Studio ni de la cible freelance : c'est un **candidat au retrait**, pas une décision de suppression. Ce lot est un inventaire en lecture seule et un plan réversible : aucune suppression, aucun `scale-down`, aucun secret lu, aucune modification de l'état desired. Preuve : `STATIC` (Git). Statuts : `PASS`, `FAIL`, `BLOCKED`, `NOT_TESTED`, `NOT_PROVEN`.

Le contrat `tests/harness/invoice-ninja-retirement-plan-test.sh` garde ce plan aligné sur le dépôt : dépendants à phase unique (§2), empreinte (§9), export final post-gel (§6), gates de révocation (§5), aucune donnée personnelle.

## 1. Inventaire GitOps

Application Argo `app-invoice-ninja` (ApplicationSet `apps`, projet `apps`, namespace `invoice-ninja`), chemin `k8s/applications/business/invoice-ninja`.

| Objet | Fichier | Point d'attention |
|---|---|---|
| Namespace `invoice-ninja` | `namespace.yaml` | `Prune=false,Delete=false` : le retrait Git ne supprime ni le namespace ni les PVC |
| Deployment `invoice-ninja` (php-fpm + nginx) et CiliumNetworkPolicy | `deployment.yaml`, `networkpolicy.yaml` | images épinglées par digest, `Recreate`, ingress fermée par défaut, label `app.kubernetes.io/name=invoice-ninja` (podAffinity du drill) |
| StatefulSet `invoice-ninja-mysql` | `mysql.yaml` | MySQL épinglé ; PVC `data-invoice-ninja-mysql-0` (10 Gi, `longhorn-bulk`, `Retain`) créé par `volumeClaimTemplate` et redéclaré dans `storage.yaml` pour ses labels de sauvegarde : un seul volume |
| Deployment `invoice-ninja-redis` | `redis.yaml` | cache, session, file d'attente : données dérivées, non autoritaires |
| Service `invoice-ninja` + HTTPRoute `facture.smadja.dev` | `service-route.yaml` | Gateways `external` et `internal` ; le DNS public en dérive. Au 08/12, le DNS public répond une adresse privée (LAN) et `gestion.lechaplais.com` n'a pas d'enregistrement |
| ConfigMaps `invoice-ninja-env` / `invoice-ninja-nginx` et ExternalSecrets runtime et MySQL | `config.yaml`, `externalsecret.yaml` | `MAIL_MAILER=log` (SMTP différé) ; compte applicatif initial déclaré ici ; clés Doppler du domaine runtime `cluster/prd`, aucune valeur dans Git |
| CronJob `invoice-ninja-mysql-logical-backup` (04:15 UTC) | `backup-logical.yaml` | `mysqldump --single-transaction --set-gtid-purged=OFF` vers `logical-backups/mysql-latest.sql` sur le PVC `storage` |
| ConfigMap + CronJob `invoice-ninja-mysql-restore-drill` (dimanche 04:40 UTC) | `restore-drill.yaml` | drill PLT-692 : restaure le dump dans une instance MySQL vide, compare les comptes, rouvre la datadir |
| Schedule Velero `velero-daily-invoice-ninja` (04:35 UTC) et ResourceModifier `restore-pvc-isolation` | `k8s/infrastructure/controllers/velero/schedules/daily-invoice-ninja.yaml`, `k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml` | R2, `defaultVolumesToFsBackup: true`, `ttl: 336h` ; le modifieur isole la restauration du PVC source, il est partagé |
| Blueprint Authentik (provider, application, policy bindings) | `k8s/infrastructure/auth/authentik/extra/blueprints/apps-invoice-ninja.yaml` | `policy_engine_mode: any` : un binding résiduel continuerait d'accorder l'accès |
| MCP `invoice-ninja-mcp` (dormant) | `mcp.yaml`, `mcp-config.yaml`, `mcp-externalsecret.yaml`, `mcp-networkpolicy.yaml` | hors `kustomization.yaml` : jamais rendu, jamais déployé |

## 2. Dépendants hors arbre de l'application

Chaque fichier hors arbre qui mentionne `invoice-ninja` ou son hôte `facture.smadja.dev` — dans `k8s/`, `scripts/`, `policy/`, `images/`, `website/docs/` — est un dépendant du retrait, listé avec la phase unique qui le traite. Un fichier partagé n'est modifié que par sa ligne `invoice-ninja` ; « réservé » = chemin protégé, merge réservé à Paul.

| Chemin | Rôle au retrait | Phase |
|---|---|---|
| `k8s/applications/business/kustomization.yaml` | retire l'application du domaine `business` | P5 |
| `k8s/bootstrap/argocd-root/applications-project.yaml` | retire la destination de namespace du projet Argo `applications` | P5 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/blueprints/apps-invoice-ninja.yaml` | provider OIDC, application et policy bindings | P6 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/blueprints/apps-retired.yaml` | déclare l'application et le provider en `state: absent` | P6 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/authentik-objects.inventory.tsv` | les deux lignes restent (contrat de retrait) | P6 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/kustomization.yml` | retire le blueprint applicatif de la ConfigMap | P6 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/secrets.yml` | retire le câblage du secret client OIDC | P6 (réservé) |
| `k8s/infrastructure/auth/authentik/values.yaml` | retire le nom du Secret de blueprint applicatif | P6 (réservé) |
| `k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml` | retire les seules lignes `invoice-ninja` (modifieur partagé) | P6 |
| `k8s/infrastructure/controllers/velero/schedules/daily-invoice-ninja.yaml` | sauvegarde Velero quotidienne : conservée jusqu'à la fin de la conservation | P6 |
| `k8s/infrastructure/controllers/velero/schedules/kustomization.yaml` | retire la ligne du schedule (le reste du fichier reste) | P6 |
| `k8s/infrastructure/monitoring/alloy/values.yaml` | retire l'exclusion de namespace (le reste du fichier reste) | P6 |
| `k8s/infrastructure/network/externaldns-private/README.md` | mention de la route publique dans une documentation | P3 |
| `k8s/infrastructure/security/agent-operator/scope.tsv` | retire la ligne du namespace (le reste du fichier reste) | P5 (réservé) |
| `policy/baseline.tsv` | ratchet Kyverno : 8 lignes `invoice-ninja` à purger (`just policy-baseline-update`) | P5 |
| `scripts/affected-tests.conf` | retire la ligne de l'application | P5 |
| `scripts/check-v1-active-contract.sh` | contrat actif qui exige la route et ses deux Gateways | P3 |
| `scripts/lib/cluster_reality_render.py` | retire l'entrée du namespace quand il disparaît | P6 |
| `scripts/plan/roots.txt` | retire la racine de rendu | P5 |
| `images/invoice-ninja-mcp/Dockerfile` et `images/invoice-ninja-mcp/README.md` | contexte de build du MCP dormant, jamais construit par Argo | P5 |
| `website/docs/disaster/cnpg-velero-synthetic-restore.md` et `website/docs/infrastructure/controllers/velero-storage-class-mapping.md` | renomme la référence à la procédure de restauration | P5 |

L'exclusion de namespace d'Alloy a une phase unique, P6 : `namespace!~"…|invoice-ninja|…"` est une liste d'autorisation des logs envoyés à Grafana Cloud (`action = "drop"`) — `invoice-ninja` y figure, ses logs sont donc collectés pendant la conservation, et l'entrée part avec le namespace, à la fin.

## 3. MCP, intégrations et accès autorisé

| Sujet | Constat | Suite |
|---|---|---|
| MCP `invoice-ninja-mcp` | dormant : hors `kustomization.yaml`, sans HTTPRoute, sans consommateur ; le serveur amont refuse de démarrer sans `MCP_TOKEN_*` ; capacités de création, d'envoi et d'annulation de factures désactivées | rien à migrer ; contexte de build (`images/invoice-ninja-mcp/`) et clés Doppler sortis à P6, hors Git (P0 seulement sous mandat distinct) |
| Projection e-shop, Stripe, D1 | constat du 08/12 : aucun écrivain. Code `website` (`b85e220`) : le Worker commerce ne projette que vers Brevo, aucune référence à Invoice Ninja. Worker déployé `smadja-partner` : ni binding D1 ou R2, ni secret (Stripe dormant) ; la base D1 `studio-lechaplais-commerce` existe, sans table. La « projection asynchrone » des deux README `business/` de ce dépôt est périmée | rien à geler côté e-shop (`PASS`, à relire avant P2) ; un moyen de paiement configuré dans l'application reste `NOT_PROVEN` |
| SuperPDP, Migadu, PostHog | transport de la PA et de l'e-facturation externe ; SMTP différé (`MAIL_MAILER=log`) ; analyse et marketing | hors périmètre, aucune dépendance active |
| Formulaire Studio, cible freelance | ne sont plus des prérequis | aucun consommateur à déplacer dans ce dépôt |
| Accès autorisé | provider OAuth2 et application Authentik dédiés, policy bindings `lechaplais` (ordre 10) et `authentik-admins` (100), `policy_engine_mode: any` : un binding résiduel continuerait d'accorder l'accès | retrait par `apps-retired.yaml` (`state: absent`) à P6, lignes d'inventaire conservées — contrat `npm run check:authentik-retirements` ; retirer le blueprint ne suffit pas, un objet Authentik survit à la suppression du fichier |

## 4. Données, volumétrie et conservation

**Données présentes.** La base MySQL `ninja` porte clients, devis, factures, projets et feuilles de temps ; les fichiers exportés (PDF, pièces jointes, logo) vivent dans les PVC `public` et `storage` ; Redis ne porte que du dérivé. Le registre classe déjà ce namespace `IRR / GARDER / factures (D-05)` : données irremplaçables, à garder.

**Volumétrie : deux méthodes séparées, aucune voie contournée.** Elle est `NOT_PROVEN` : elle exige une lecture du cluster, absente de ce lot (§9).

- *Méthode applicative autorisée* — le compte MySQL `ninja`, celui du CronJob de sauvegarde, n'a de droits que sur le schéma `ninja` : il y compte les lignes (`SELECT COUNT(*)` par table). Paul l'exécute en local et ne conserve que des compteurs agrégés, jamais de nom, d'adresse, de contenu de pièce ni de valeur de secret. Ce compte ne lit pas `mysql.user` : le drill le note `inconnu_droit_refuse`, ce n'est pas un défaut.
- *Accès opérateur requis* — ce que le compte applicatif ne peut pas lire (`mysql.user`, les autres schémas, la datadir `data`) exige un accès SQL de niveau opérateur, avec l'identité opérateur, hors du chemin de l'agent. `scripts/kubectl-ro.sh` n'est pas une voie SQL : l'identité `agent-operator` n'a ni exécution dans un pod, ni port-forward sur ce namespace, ni Secret ; elle ne peut produire aucun `COUNT(*)`. Aucun contournement de RBAC n'est proposé : ni exécution depuis le chemin agent, ni création d'un rôle, ni lecture d'un Secret pour récupérer un mot de passe.

**Sauvegardes.** Velero quotidien (04:35 UTC) vers R2, volumes inclus, rétention `336h` (14 jours) ; les recurring jobs Longhorn (03:17 UTC, R2, 7 sauvegardes) sélectionnent **trois** des quatre PVC : `invoice-ninja-public` et `invoice-ninja-storage` par le job `persistent-offsite-backup`, `data-invoice-ninja-mysql-0` par le groupe `offsite` (PLT-264). `invoice-ninja-redis` n'est plus sélectionné : seul Velero le couvre. Le dump logique quotidien (04:15) vit dans le PVC `storage`, inclus dans le backup Velero ; le drill PLT-692 hebdomadaire (dimanche 04:40) restaure le dump dans une instance MySQL **de la même version** que la production — le contrat `tests/harness/invoice-mysql-drill-version-contract-test.sh` refuse tout écart — puis compare les comptes de tables et de lignes à la réouverture de la datadir. 14 jours de rétention Velero ne couvrent pas une obligation de conservation pluriannuelle : l'export du §6 doit vivre hors du cluster. Relevé du 08/12 (`RUNTIME`, lecture) : dump 04:15 réussi, backup Velero du jour `Completed` avec ses quatre volumes ; drill du 06/12 04:40 UTC réussi en 9.7.4 (`lastSuccessfulTime`, le Job n'aboutit qu'après import, réouverture et rapport ; son journal a expiré). Ne pas le rejouer.

**Conservation légale.** Les documents de facturation et les pièces commerciales sont soumis à une obligation de conservation (10 ans pour les documents de facturation, durée à faire confirmer par le comptable du Studio). Le dépôt ne tranche pas : la durée applicable et le sort des exports relèvent d'une décision écrite de Paul. Tant qu'elle manque, **aucun gel n'est ouvert — ni P2 (gel des écritures internes) ni P3 (gel public) — et aucun retrait (P5) ne s'enclenche** : le gel arrête la facturation, il ne se décide pas sans la durée applicable. PLT-692 n'est pas annulé avant que les données et la restaurabilité soient qualifiées.

## 5. Identités : chaîne de conservation et gates de révocation

Les identités ne sont pas toutes révocables au même moment : la chaîne de conservation en a besoin jusqu'au bout. **Ce lot n'autorise aucune révocation** : celles listées exigent un mandat distinct du propriétaire, et ne surviennent qu'après les gates énoncés. Les noms sont cités, jamais les valeurs.

| Identité Doppler | Utilisateur | Révocable à | Gate de révocation | Effet d'une révocation prématurée |
|---|---|---|---|---|
| `APP_INVOICE_NINJA_APP_KEY` | chiffrement applicatif : les colonnes chiffrées d'Invoice Ninja | P6 | export final copié hors cluster **et** clé mise sous séquestre **chiffré dès l'export** (§6) | les valeurs chiffrées des clients et des factures deviennent illisibles : l'export n'est plus restaurable |
| `APP_INVOICE_NINJA_DB_PASSWORD` | compte `ninja` : dump 04:15 et drill 04:40 | P6 | arrêt de la chaîne de conservation | les Job de dump et de drill échouent |
| `APP_INVOICE_NINJA_DB_ROOT_PASSWORD` | serveur MySQL de production | P6 | arrêt de la chaîne de conservation | une reconstruction de la datadir depuis l'export ne peut plus créer le compte root |
| `APP_INVOICE_NINJA_INITIAL_ADMIN_PASSWORD` | premier démarrage de l'application (`IN_PASSWORD`) | P6 | ExternalSecret runtime encore géré et **réconciliable** (`creationPolicy: Owner` : sans lui le Secret Kubernetes part avec lui), **redémarrage du pod et du drill démontré** | aucun effet sur les données : le mot de passe n'est pas re-encrypté |
| `APP_INVOICE_NINJA_OIDC_CLIENT_SECRET` | client OIDC de l'application | P6 | retrait du blueprint Authentik et de l'ExternalSecret, après **redémarrage du pod démontré** et objets conservés **réconciliables** | plus de connexion OIDC ; les données restent lisibles |
| `APP_INVOICE_NINJA_API_TOKEN` | API Invoice Ninja ; hors de l'ExternalSecret runtime, dormant avec le MCP | P6 | plus aucun consommateur — le MCP reste hors `kustomization.yaml` | aucun effet sur le cluster |
| `APP_INVOICE_NINJA_MCP_OPENCLAW_TOKEN`, `APP_INVOICE_NINJA_MCP_PAPERCLIP_TOKEN` | serveur MCP dormant ; consommateurs OpenClaw et Paperclip retirés | P0 (mandat distinct) | aucun consommateur actif (déjà le cas) — **mandat distinct**, ce lot n'autorise rien | aucun effet : le MCP n'est jamais rendu |
| `APP_INVOICE_NINJA_MAIL_PASSWORD` | SMTP différé, absent de l'ExternalSecret runtime | P0 (mandat distinct) | sans objet : la clé n'est pas dans l'ExternalSecret runtime — **mandat distinct** | aucun effet |

## 6. Export final après gel (P4)

L'export de P4 est **postérieur au gel de P3** : un dump pris avant le gel est un instantané périmé, la voie publique étant encore ouverte. P4 est le premier export qui fait foi ; l'export antérieur ne vaut que préparation.

1. **Base** — rejouer le dump du CronJob à l'identique (mêmes options : `--single-transaction --quick --skip-lock-tables --no-tablespaces --set-gtid-purged=OFF --routines --events --triggers`), sans élargir les droits du compte de sauvegarde. 2. **Fichiers applicatifs** — `invoice-ninja-public` (PDF et pièces jointes) et `invoice-ninja-storage` (stockage applicatif et `logical-backups/mysql-latest.sql`) ; le PVC `invoice-ninja-redis` est du dérivé : il n'est pas exporté. La datadir `data` du StatefulSet MySQL n'est **pas** exportée en copie brute live : une copie live n'est pas restaurable ; l'export porte le dump logique (point 1) ou un **snapshot cohérent** explicitement qualifié (`RESTORE_DRILL=PASS`). Chaque fichier est copié avec son `sha256`. 3. **Métadonnées de restauration** — sans elles l'export n'est pas restaurable : version MySQL épinglée de `mysql.yaml`, ligne de commande du dump et du drill, liste des PVC et classe `longhorn-bulk`, procédure `RESTORE.md` (déplacée dans `docs/operations/` avant P5), comptes de tables et de lignes attendus, identifiants requis **par leur nom seulement**, procédure de réimport dans une instance vide de même version. 4. **Copie hors cluster et vérification R2** — l'artefact vit dans un bucket R2 ; le PVC `invoice-ninja-storage` ne doit jamais rester l'unique copie ; la vérification R2 relit **tous** les fichiers exportés et **toutes** les métadonnées de restauration, compare chaque `sha256` à celui du dump et à celui de l'artefact relu ; l'`APP_KEY` est mise sous **séquestre chiffré dès l'export**, hors du cluster. 5. **Preuve de restauration** — import dans une instance MySQL de la version épinglée : base `ninja` créée, import à code de retour zéro, comptes de tables et de lignes concordants avec le drill (`RESTORE_DRILL=PASS`), application capable de lire la base restaurée.

Empreinte et taille attendues pour **chaque** artefact exporté — une empreinte tronquée ou une taille nulle fait échouer l'export :

| Artefact attendu | Empreinte | Taille |
|---|---|---|
| dump logique | `sha256` sur 64 caractères hexadécimaux | supérieure à zéro |
| fichiers `invoice-ninja-public` et `invoice-ninja-storage` | `sha256` sur 64 caractères hexadécimaux | supérieure à zéro |
| métadonnées de restauration | `sha256` sur 64 caractères hexadécimaux | supérieure à zéro |

Critères d'acceptation de P4 : empreinte et taille conformes pour chaque artefact ci-dessus, dump non vide, fichiers applicatifs des deux PVC exportés présents et hashés, snapshot cohérent qualifié le cas échéant, métadonnées de restauration livrées et revérifiées dans R2, séquestre chiffré de l'`APP_KEY` constitué dès l'export, import à code zéro et comptes concordants. Un export qui n'existe pas ne débloque pas P5.

## 7. Retrait par phases

| Phase | Objet | Changement | Preuve exigée | Libéré | Statut |
|---|---|---|---|---|---|
| P0 | Inventaire et plan | ce PR : document et contrat CI | CI verte, contrat du plan vert | rien | `PASS` |
| P1 | Qualification | aucun changement Git | volumétrie agrégée par la méthode applicative (§4), dont le nombre de factures émises ; décision écrite de conservation ; écrivains confirmés | rien | `NOT_PROVEN` |
| P2 | Gel des écritures internes | hors dépôt et Git : la projection e-shop est gelée (aucune n'existe au 08/12, §3 : le confirmer) ; l'API interne et les jobs d'écriture sont inventoriés et fermés | plus aucun écrivain identifié actif | rien | `NOT_PROVEN` |
| P3 | Gel public | retrait de la HTTPRoute `facture.smadja.dev` et de son contrat `scripts/check-v1-active-contract.sh` ; le DNS public suit la route ; Deployment, MySQL, Redis, dump et drill restent actifs | Argo Synced, aucune route sur les Gateways `external` et `internal`, backup et drill toujours verts | route et DNS | `NOT_PROVEN` |
| P4 | Export final | aucun changement Git ; export post-gel (§6) | `sha256`, fichiers des PVC, métadonnées de restauration, import à code zéro, `RESTORE_DRILL=PASS` | rien | `NOT_PROVEN` |
| P5 | Retrait GitOps réversible | l'arbre applicatif sort de Git ; la chaîne de conservation (MySQL, dump 04:15, drill 04:40) passe dans un arbre de rétention dédié qui **conserve le pod applicatif** (affinité `podAffinity` du drill) et les **ExternalSecrets** runtime et MySQL ; **aucune clé conservée n'est révoquée** ; les dépendants du §2 sont traités par leur ligne | Argo Synced, inventaire d'orphelins (`scripts/argo-orphan-inventory.sh`), backup et drill toujours verts, **redémarrage du pod et du drill démontré** et objets conservés **prouvés réconciliables** | rien au runtime | `NOT_PROVEN` |
| P6 | Fin de conservation et clôture | arrêt de la chaîne de rétention, révocation des identités (§5) **sous mandat distinct du propriétaire et après les gates** (redémarrage démontré, objets réconciliables), suppression explicite du namespace, des PVC et des PV ; mise à jour des inventaires datés (`docs/state/cluster-reality.md`, `docs/operations/backup-coverage-*.tsv`) et du ticket PLT-692 | export vérifié, copie R2, drill `PASS`, PV `Retain` traités explicitement | CPU, mémoire, namespace, PVC, PV, schedule Velero, drill, exclusion Alloy | `NOT_PROVEN` |

Contraintes de séquence : l'ordre est gel (P2, P3) **puis** export final (P4) **puis** retrait (P5) — un export antérieur au gel ne prouve pas l'état final. La validation de conservation par le propriétaire (§4, P1) **précède tout gel (P2, P3) et tout retrait (P5)** ; elle manque dans ce lot, qui **n'autorise aucune révocation**. Le gel ne passe pas par `replicas: 0` : le drill PLT-692 exige un pod `app.kubernetes.io/name=invoice-ninja` sur le nœud (`podAffinity` obligatoire) et le dump 04:15 exige MySQL vivant ; P3 retire l'accès, pas le service. La route `facture.smadja.dev` et son DNS sont retirés à P3 : P5 n'a rien à y retirer. P4 et P5 laissent les sauvegardes actives (dump, schedule Velero, drill) et P5 conserve le pod applicatif, ses ExternalSecrets et la chaîne de rétention : la conservation prime sur le retrait. P5 ne supprime ni le namespace ni les PVC (`Prune=false,Delete=false`, `preserveResourcesOnDeletion: true`) : l'empreinte de stockage reste jusqu'à P6. P3, P5 et P6 touchent des chemins réservés (`k8s/infrastructure/auth/`, `k8s/bootstrap/`, `k8s/infrastructure/security/agent-operator/`) : ces PR-là restent en draft, merge réservé à Paul. P0 à P5 sont réversibles, P6 ne l'est pas pour les données.

## 8. Rollback par phase

- P0 — aucun cluster touché : revert du commit de documentation.
- P1 — aucune mutation : sans objet, la décision écrite est révocable.
- P2 — réouverture **voie par voie** : la projection e-shop hors dépôt, l'API interne et les jobs d'écriture sont rouverts l'un après l'autre, chacun avec sa preuve ; hors dépôt, condition d'ouverture de P3.
- P3 — revert du commit qui retire la HTTPRoute : Argo recrée la route et le DNS ; l'export P4 devient caduc et doit être refait.
- P4 — aucune mutation : abandon de l'export, l'artefact restant ou effacé par décision.
- P5 — revert du commit de retrait : l'Application `app-invoice-ninja` et ses objets reviennent, l'arbre de rétention est rebranché ; le pod applicatif, ses ExternalSecrets et les clés conservées n'ont jamais été retirés ni révoqués ; le namespace et les PVC n'ont jamais été supprimés, `scripts/argo-orphan-inventory.sh` liste ce qui reste.
- P6 — restauration depuis l'export du §6 dans un namespace isolé ; la procédure `RESTORE.md` a été déplacée dans `docs/operations/` avant P5. Au-delà de la rétention Velero et Longhorn, l'export est la seule copie : sa perte est irréversible.

## 9. Ressources libérées

Empreinte déclarée, calculée sur les manifestes listés par le `kustomization.yaml` de l'application (requêtes et limites des conteneurs des workloads permanents ; les CronJob de dump et de drill sont éphémères et hors total) :

```
INVOICE_NINJA_FOOTPRINT cpu_requests=100m memory_requests=1120Mi cpu_limits=2600m memory_limits=2944Mi pvc_count=4 pvc_total=17Gi
INVOICE_NINJA_LONGHORN selected=data-invoice-ninja-mysql-0,invoice-ninja-public,invoice-ninja-storage unselected=invoice-ninja-redis
```

**Rien n'est libéré au runtime à P5** : `preserveResourcesOnDeletion: true` sur l'ApplicationSet et `Prune=false,Delete=false` sur le namespace et les PVC laissent les Pods, les volumes et les sauvegardes en place après le retrait Git ; le pod applicatif, les ExternalSecrets et les clés conservées restent gérés, et les objets Authentik ne disparaissent qu'en P6 (`state: absent`, §2). La libération réelle vient en P6 ; l'exclusion de namespace pour les logs (`k8s/infrastructure/monitoring/alloy/values.yaml`) tient jusqu'à la fin de la conservation. Les PV ne suivent pas : `longhorn-bulk` est en `reclaimPolicy: Retain` et le PVC `data` du StatefulSet MySQL survit à la suppression du StatefulSet ; leur suppression est une action distincte, à mesurer.

**Mesuré au runtime : `NOT_PROVEN`** — la valeur réelle (CPU et mémoire employés, taille des PV, occupation R2, durée effective des sauvegardes) exige un accès cluster, que le pod d'agent n'a pas : `scripts/kubectl-ro.sh` répond `KUBE_ACCESS=BLOCKED`, motif `canonical_operator_distribution_unavailable`. Mesure à produire par Paul en local : `just status-app invoice-ninja`, `just runtime-inventory`, `bash scripts/argo-orphan-inventory.sh`. L'empreinte déclarée est marginale pour le cluster : la justification du retrait est l'absence de rôle, pas le gain de capacité.

## 10. Preuves, statuts et reste à faire

| Contrôle | Statut | Preuve |
|---|---|---|
| Inventaire GitOps, dépendants et empreinte | `PASS` | §1, §2 et §9, dépendants couverts par le contrat CI |
| Contrat CI du plan | `PASS` | `tests/harness/invoice-ninja-retirement-plan-test.sh` |
| Ressources mesurées au runtime | `NOT_PROVEN` | §9, pas d'accès cluster |
| Volumétrie clients, devis, factures, projets | `NOT_PROVEN` | §4, aucune exécution dans le pod |
| Dernier drill PLT-692 sur données réelles | `PASS` | `RUNTIME` 06/12 04:40 UTC, statut du CronJob lu le 08/12 (§4) |
| Durée de conservation applicable | `NOT_PROVEN` | §4, décision externe |
| Projection e-shop (producteur hors dépôt) | `PASS` | §3 : aucun producteur actif au 08/12 |
| Export final post-gel, identités révoquées | `NOT_PROVEN` | §6 et §5, rien n'a été produit ni révoqué |

Reste à faire, dans l'ordre : (1) produire la volumétrie agrégée par la méthode applicative (§4) et dire si une facture a été émise depuis cette application : sans facture émise, la conservation ne porte que sur les devis et fiches clients ; (2) obtenir la décision écrite de conservation — durée applicable et sort des exports, **préalable à tout gel (P2, P3) et à tout retrait (P5)** ; (3) reconfirmer avant P2 qu'aucun écrivain n'est apparu ; (4) produire l'export final post-gel (§6) ; (5) révoquer les identités selon les gates du §5, **sous mandat distinct**, après redémarrage démontré et réconciliabilité prouvée ; (6) mesurer les ressources au runtime ; (7) valider la forme de l'arbre de rétention qui garde le dump, le drill réconciliés et le pod applicatif vivant après P5 ; (8) ouvrir les PR de P3, P5 et P6 en tenant compte des chemins réservés, dont le merge est réservé à Paul ; (9) ne pas annuler PLT-692 avant la qualification des données et de la restaurabilité.
