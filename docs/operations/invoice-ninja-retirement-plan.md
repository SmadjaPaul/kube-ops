# Invoice Ninja — inventaire d'usage et plan de retrait réversible (PLT-737)

Invoice Ninja n'est plus un prérequis du formulaire Studio ni de la cible
freelance : c'est un **candidat au retrait**, pas une décision de suppression.
Ce lot est un inventaire en lecture seule et un plan réversible : aucune
suppression, aucun `scale-down`, aucun secret lu, aucune modification de l'état
desired. Preuve : `STATIC` (Git). Statuts : `PASS`, `FAIL`, `BLOCKED`,
`NOT_TESTED`, `NOT_PROVEN`.

Le contrat `tests/harness/invoice-ninja-retirement-plan-test.sh` garde ce plan
aligné sur le dépôt : chaque dépendant hors arbre listé au §2 porte une phase,
et l'empreinte annoncée au §8 vaut celle des manifestes listés par le
`kustomization.yaml` de l'application.

## 1. Inventaire GitOps

Application Argo `app-invoice-ninja` (ApplicationSet `apps`, projet `apps`,
namespace `invoice-ninja`), chemin `k8s/applications/business/invoice-ninja`.

| Objet | Fichier | Point d'attention |
|---|---|---|
| Namespace `invoice-ninja` | `namespace.yaml` | `Prune=false,Delete=false` : le retrait Git ne supprime ni le namespace ni les PVC |
| Deployment `invoice-ninja` (php-fpm + nginx) | `deployment.yaml` | images épinglées par digest, `Recreate`, label `app.kubernetes.io/name=invoice-ninja` (podAffinity du drill) |
| StatefulSet `invoice-ninja-mysql` | `mysql.yaml` | MySQL épinglé ; PVC `data` (10 Gi) en `volumeClaimTemplate`, invisible dans Git, classe `longhorn-bulk` (`Retain`) |
| Deployment `invoice-ninja-redis` | `redis.yaml` | cache, session, file d'attente : données dérivées, non autoritaires |
| Service `invoice-ninja` + HTTPRoute `facture.smadja.dev` | `service-route.yaml` | Gateways `external` et `internal` ; le DNS public en dérive |
| CiliumNetworkPolicy (app, mysql, redis) | `networkpolicy.yaml` | ingress fermée par défaut |
| ConfigMap `invoice-ninja-env` / `invoice-ninja-nginx` | `config.yaml` | `MAIL_MAILER=log` (SMTP différé) ; compte applicatif initial déclaré ici |
| ExternalSecret `invoice-ninja-runtime`, `invoice-ninja-mysql` | `externalsecret.yaml` | clés Doppler du domaine runtime `cluster/prd` ; aucune valeur dans Git |
| CronJob `invoice-ninja-mysql-logical-backup` (04:15 UTC) | `backup-logical.yaml` | `mysqldump --single-transaction --set-gtid-purged=OFF` vers `logical-backups/mysql-latest.sql` sur le PVC `storage` |
| ConfigMap + CronJob `invoice-ninja-mysql-restore-drill` (dimanche 04:40 UTC) | `restore-drill.yaml` | drill PLT-692 : restaure le dump dans une instance MySQL vide, compare les comptes, rouvre la datadir |
| Schedule Velero `velero-daily-invoice-ninja` (04:35 UTC) | `k8s/infrastructure/controllers/velero/schedules/daily-invoice-ninja.yaml` | R2, `defaultVolumesToFsBackup: true`, `ttl: 336h` |
| ResourceModifier Velero `restore-pvc-isolation` | `k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml` | isole la restauration du PVC source ; modifieur partagé |
| Blueprint Authentik (provider, application, policy bindings) | `k8s/infrastructure/auth/authentik/extra/blueprints/apps-invoice-ninja.yaml` | `policy_engine_mode: any` : un binding résiduel continuerait d'accorder l'accès |
| MCP `invoice-ninja-mcp` (dormant) | `mcp.yaml`, `mcp-config.yaml`, `mcp-externalsecret.yaml`, `mcp-networkpolicy.yaml` | hors `kustomization.yaml` : jamais rendu, jamais déployé |

## 2. Dépendants hors arbre de l'application

Chaque fichier hors arbre qui mentionne `invoice-ninja` ou son hôte
`facture.smadja.dev` — dans `k8s/`, `scripts/`, `policy/`, `images/`,
`website/docs/` — est un dépendant du retrait, listé avec la phase qui le
traite. Un fichier partagé n'est modifié que par sa ligne `invoice-ninja` ;
« réservé » = chemin protégé, merge réservé à Paul.

| Chemin | Rôle au retrait | Phase |
|---|---|---|
| `k8s/applications/business/kustomization.yaml` | retire l'application du domaine `business` | P4 |
| `k8s/bootstrap/argocd-root/applications-project.yaml` | retire la destination de namespace du projet Argo `applications` | P4 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/blueprints/apps-invoice-ninja.yaml` | provider OIDC, application et policy bindings | P4 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/blueprints/apps-retired.yaml` | déclare l'application et le provider en `state: absent` | P4 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/authentik-objects.inventory.tsv` | les deux lignes restent (contrat de retrait) | P4 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/kustomization.yml` | retire le blueprint applicatif de la ConfigMap | P4 (réservé) |
| `k8s/infrastructure/auth/authentik/extra/secrets.yml` | retire le câblage du secret client OIDC | P4 (réservé) |
| `k8s/infrastructure/auth/authentik/values.yaml` | retire le nom du Secret de blueprint applicatif | P4 (réservé) |
| `k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml` | retire les seules lignes `invoice-ninja` (modifieur partagé) | P5 |
| `k8s/infrastructure/controllers/velero/schedules/daily-invoice-ninja.yaml` | sauvegarde Velero quotidienne : conservée jusqu'à la fin de la conservation | P5 |
| `k8s/infrastructure/controllers/velero/schedules/kustomization.yaml` | retire la ligne du schedule (le reste du fichier reste) | P5 |
| `k8s/infrastructure/monitoring/alloy/values.yaml` | retire l'exclusion de namespace (le reste du fichier reste) | P4 |
| `k8s/infrastructure/network/externaldns-private/README.md` | mention de la route publique dans une documentation | P6 |
| `k8s/infrastructure/security/agent-operator/scope.tsv` | retire la ligne du namespace (le reste du fichier reste) | P4 (réservé) |
| `policy/baseline.tsv` | ratchet Kyverno : 8 lignes `invoice-ninja` à purger (`just policy-baseline-update`) | P4 |
| `scripts/affected-tests.conf` | retire la ligne de l'application | P4 |
| `scripts/check-v1-active-contract.sh` | contrat actif qui exige la route et ses deux Gateways | P3 |
| `scripts/lib/cluster_reality_render.py` | retire l'entrée du namespace quand il disparaît | P5 |
| `scripts/plan/roots.txt` | retire la racine de rendu | P4 |
| `images/invoice-ninja-mcp/Dockerfile` | contexte de build du MCP dormant, jamais construit par Argo | P4 |
| `images/invoice-ninja-mcp/README.md` | idem | P4 |
| `website/docs/disaster/cnpg-velero-synthetic-restore.md` | renomme la référence à la procédure de restauration | P4 |
| `website/docs/infrastructure/controllers/velero-storage-class-mapping.md` | idem | P4 |

## 3. MCP, intégrations et accès autorisé

| Sujet | Constat | Suite |
|---|---|---|
| MCP `invoice-ninja-mcp` | dormant : hors `kustomization.yaml`, sans HTTPRoute, sans consommateur ; le serveur amont refuse de démarrer sans `MCP_TOKEN_*` ; capacités de création, d'envoi et d'annulation de factures désactivées | rien à migrer ; contexte de build (`images/invoice-ninja-mcp/`) et clés Doppler sortis à P4/P5, hors Git |
| D1 / Stripe | les commandes e-shop et les accords de licence sont la source de vérité ; la projection des commandes payées vers Invoice Ninja est asynchrone et **hors de ce dépôt** | implémentation à identifier et à geler avant P3, sinon la chaîne écrit dans une cible morte ; `NOT_PROVEN` |
| SuperPDP | transport de la PA et de l'e-facturation, externe à Invoice Ninja | hors périmètre |
| Migadu | SMTP différé (`MAIL_MAILER=log`) | aucune dépendance active |
| PostHog | analyse et marketing | hors périmètre |
| Formulaire Studio, cible freelance | ne sont plus des prérequis | aucun consommateur à déplacer dans ce dépôt |
| Accès autorisé | provider OAuth2 et application Authentik dédiés, policy bindings `lechaplais` (ordre 10) et `authentik-admins` (100), `policy_engine_mode: any` : un binding résiduel continuerait d'accorder l'accès | retrait par `apps-retired.yaml` (`state: absent`), lignes d'inventaire conservées — contrat `npm run check:authentik-retirements` ; retirer le blueprint ne suffit pas, un objet Authentik survit à la suppression du fichier |
| Identité agent | `agent-operator` n'a aucune écriture sur ce namespace | aucune voie d'écriture à un agent pendant le retrait |

## 4. Données, sauvegardes et conservation

**Données présentes.** La base MySQL `ninja` porte clients, devis, factures,
projets et feuilles de temps ; les fichiers exportés (PDF, pièces jointes,
logo) vivent dans les PVC `public` et `storage` ; Redis ne porte que du
dérivé. Le registre du dépôt classe déjà ce namespace `IRR / GARDER / factures
(D-05)` (`scripts/lib/cluster_reality_render.py`) : données irremplaçables, à
garder. La **volumétrie** (clients, devis, factures, projets) est `NOT_PROVEN` :
elle exige une lecture du cluster, absente de ce lot (§8). La lecture à
produire est un `COUNT(*)` par table via `scripts/kubectl-ro.sh`, en lecture
seule, et ne conserve que des compteurs agrégés, jamais de nom, d'adresse ou de
contenu de pièce.

**Sauvegardes.** Velero quotidien (04:35 UTC) vers R2, volumes inclus,
rétention `336h` (14 jours) ; recurring job Longhorn
(`persistent-offsite-backup: enabled`) sur **deux** des trois PVC déclarés en
Git — `invoice-ninja-public` et `invoice-ninja-storage` ; ni le PVC
`invoice-ninja-redis` ni le PVC `data` du StatefulSet MySQL ne portent ces
labels et ne sont couverts que par Velero ; dump logique quotidien dans le
PVC `storage`, inclus dans le backup Velero de 04:35 ; drill PLT-692
hebdomadaire (dimanche 04:40) qui restaure le dump dans une instance MySQL
**de la même version** que la production — le contrat
`tests/harness/invoice-mysql-drill-version-contract-test.sh` refuse tout
écart — puis compare les comptes de tables et de lignes à la réouverture de la
datadir. Conséquence : 14 jours de rétention Velero ne couvrent pas une
obligation de conservation pluriannuelle ; l'export du §5 doit vivre hors du
cluster.

**Conservation légale.** Les documents de facturation et les pièces commerciales
sont soumis à une obligation de conservation (10 ans pour les documents de
facturation, durée à faire confirmer par le comptable du Studio). Le dépôt ne
tranche pas et ne peut pas le prouver : la durée applicable et le sort des
exports relèvent d'une décision écrite de Paul. Tant qu'elle manque, P3 n'est
pas ouvert. Le ticket PLT-692 n'est pas annulé avant que les données et la
restaurabilité soient qualifiées.

## 5. Export vérifiable (P1)

1. Rejouer le dump du CronJob à l'identique (mêmes options : `--single-transaction --quick --skip-lock-tables --no-tablespaces --set-gtid-purged=OFF --routines --events --triggers`), sans élargir les droits du compte de sauvegarde.
2. Calculer le `sha256` du dump et du contenu des PVC `public` et `storage` ; le checksum va dans le rapport de preuve, le contenu n'en sort jamais.
3. Copier l'artefact hors du cluster (bucket R2) : le PVC `storage` ne doit jamais rester l'unique copie.
4. Vérifier l'import dans une instance MySQL de la version épinglée de production : base `ninja` créée, import à code de retour zéro, application capable de lire la base restaurée, comptes de tables et de lignes concordants avec le drill (preuve attendue : `RESTORE_DRILL=PASS`).
5. Recopier le `sha256` depuis le bucket et le comparer à celui du dump.

Critères d'acceptation de P1 : dump non vide, `sha256` enregistré, import à code
zéro, comptes concordants, copie hors cluster vérifiée par son `sha256`. Un
export qui ne passe pas ces cinq points ne débloque pas P3.

## 6. Retrait par phases

| Phase | Objet | Changement | Preuve exigée | Statut |
|---|---|---|---|---|
| P0 | Inventaire et plan | ce PR : document et contrat CI | CI verte, contrat du plan vert | `PASS` |
| P1 | Export vérifiable | aucun changement Git ; export hors cluster et rejeu du drill | `sha256`, import à code zéro, `RESTORE_DRILL=PASS` | `NOT_PROVEN` |
| P2 | Qualification | aucun changement Git | compteurs agrégés, décision écrite de conservation, projection e-shop identifiée et gelée | `NOT_PROVEN` |
| P3 | Gel des écritures | retrait de la HTTPRoute `facture.smadja.dev` (Git) et gel de la projection e-shop (hors dépôt) ; Deployment, MySQL, Redis, dump et drill restent actifs | Argo Synced, aucune route sur les Gateways `external` et `internal`, backup et drill toujours verts | `NOT_PROVEN` |
| P4 | Retrait GitOps réversible | l'arbre applicatif sort de Git, la chaîne de conservation (MySQL, dump 04:15, drill 04:40) passe dans un arbre de rétention dédié ; les dépendants du §2 sont traités par leur ligne | Argo Synced, inventaire d'orphelins (`scripts/argo-orphan-inventory.sh`), backup et drill toujours verts | `NOT_PROVEN` |
| P5 | Fin de conservation et suppression des données | l'arbre de rétention sort de Git ; suppression explicite du namespace, des PVC et des PV ; décision écrite de Paul | export vérifié, copie R2, drill `PASS`, PV `Retain` traités explicitement | `NOT_PROVEN` |
| P6 | Clôture | mise à jour de la documentation, des inventaires datés (`docs/state/cluster-reality.md`, `docs/operations/backup-coverage-*.tsv`) et du ticket PLT-692 | `just post-merge-verify`, inventaires régénérés | `NOT_PROVEN` |

Contraintes de séquence :

- Le gel ne passe pas par `replicas: 0` : le drill PLT-692 exige un pod `app.kubernetes.io/name=invoice-ninja` sur le nœud (`podAffinity` obligatoire) et le dump 04:15 exige MySQL vivant. P3 retire l'accès, pas le service.
- P3 et P4 laissent les sauvegardes actives (dump, schedule Velero, drill) : la conservation prime sur le retrait.
- P4 ne supprime ni le namespace ni les PVC (`Prune=false,Delete=false`, `preserveResourcesOnDeletion: true`) : l'empreinte de stockage reste jusqu'à P5.
- P3 et P4 touchent des chemins réservés (`k8s/infrastructure/auth/`, `k8s/bootstrap/`, `k8s/infrastructure/security/agent-operator/`) : ces PR-là restent en draft, merge réservé à Paul.
- P0 à P4 sont réversibles, P5 ne l'est pas pour les données.

## 7. Rollback par phase

- P0 — aucun cluster touché : revert du commit de documentation.
- P1 — aucune mutation : abandon de l'export, l'artefact hors cluster restant ou étant effacé par décision.
- P2 — aucune mutation : sans objet, la décision écrite est révocable.
- P3 — revert du commit qui retire la HTTPRoute : Argo recrée la route et le DNS, l'export P1 reste valable.
- P4 — revert du commit de retrait : l'Application `app-invoice-ninja` et ses objets reviennent, l'arbre de rétention est rebranché ; le namespace et les PVC n'ont jamais été supprimés (`Prune=false,Delete=false`), `scripts/argo-orphan-inventory.sh` liste ce qui reste.
- P5 — restauration depuis l'export du §5 dans un namespace isolé ; la procédure `k8s/applications/business/invoice-ninja/RESTORE.md` est déplacée dans `docs/operations/` avant P4 (ce chemin n'existe plus après P4). Au-delà de la rétention Velero et Longhorn, l'export est la seule copie : sa perte est irréversible.
- P6 — sans objet, clôture documentaire.

## 8. Ressources libérées

Empreinte déclarée, calculée sur les manifestes listés par le `kustomization.yaml` de l'application (requêtes et limites des conteneurs des workloads permanents ; les CronJob de dump et de drill sont éphémères et hors total) :

```
INVOICE_NINJA_FOOTPRINT cpu_requests=100m memory_requests=1120Mi cpu_limits=2600m memory_limits=2944Mi pvc_count=4 pvc_total=17Gi
```

**Libéré à P4 : rien au runtime.** `preserveResourcesOnDeletion: true` sur
l'ApplicationSet et `Prune=false,Delete=false` sur le namespace et les PVC : les
Pods, la route et les volumes restent après le retrait Git. Seuls les objets
Authentik disparaissent réellement, par `state: absent` au §2.

**Libéré à P5** : CPU et mémoire (100 m / 1120 Mi en requêtes, 2600 m / 2944 Mi
en limites), la route et le DNS `facture.smadja.dev`, l'exclusion de namespace
pour les logs, le schedule Velero et le drill — après suppression explicite du
namespace et des PVC. Les PV ne suivent pas : `longhorn-bulk` est en
`reclaimPolicy: Retain` et le PVC `data` du StatefulSet MySQL survit à la
suppression du StatefulSet (aucune `persistentVolumeClaimRetentionPolicy`) ;
leur suppression est une action distincte, à mesurer.

**Mesuré au runtime : `NOT_PROVEN`** — la valeur réelle (CPU et mémoire
employés, taille des PV, occupation R2, durée effective des sauvegardes)
exige un accès cluster, que le pod d'agent n'a pas : `scripts/kubectl-ro.sh`
répond `KUBE_ACCESS=BLOCKED`, motif
`canonical_operator_distribution_unavailable`. Mesure à produire par Paul en
local : `just status-app invoice-ninja`, `just runtime-inventory`,
`bash scripts/argo-orphan-inventory.sh`. L'empreinte déclarée est marginale
pour le cluster : la justification du retrait est l'absence de rôle, pas le
gain de capacité.

## 9. Preuves, statuts et reste à faire

| Contrôle | Statut | Preuve |
|---|---|---|
| Inventaire GitOps et dépendants | `PASS` | §1 et §2, dépendants couverts par le contrat CI |
| Empreinte de ressources déclarée | `PASS` | ligne `INVOICE_NINJA_FOOTPRINT` de ce document |
| Contrat CI du plan | `PASS` | `tests/harness/invoice-ninja-retirement-plan-test.sh` |
| Ressources mesurées au runtime | `NOT_PROVEN` | §8, pas d'accès cluster |
| Volumétrie clients, devis, factures, projets | `NOT_PROVEN` | §4 |
| Dernier drill PLT-692 sur données réelles | `NOT_PROVEN` | §4 |
| Durée de conservation applicable | `NOT_PROVEN` | §4, décision externe |
| Projection e-shop (hors dépôt) | `NOT_PROVEN` | §3 |

Reste à faire, dans l'ordre : (1) produire la volumétrie agrégée en lecture
seule ; (2) confirmer le dernier `RESTORE_DRILL=PASS` du drill PLT-692 sur les
données de production ; (3) obtenir la décision écrite de conservation —
durée applicable et sort des exports ; (4) identifier et geler la projection
e-shop, hors de ce dépôt ; (5) révoquer les clés Doppler de l'application à
P4/P5, hors Git : `APP_INVOICE_NINJA_APP_KEY`, `APP_INVOICE_NINJA_DB_PASSWORD`,
`APP_INVOICE_NINJA_DB_ROOT_PASSWORD`, `APP_INVOICE_NINJA_INITIAL_ADMIN_PASSWORD`,
`APP_INVOICE_NINJA_MAIL_PASSWORD`, `APP_INVOICE_NINJA_OIDC_CLIENT_SECRET`,
`APP_INVOICE_NINJA_API_TOKEN`, `APP_INVOICE_NINJA_MCP_OPENCLAW_TOKEN`,
`APP_INVOICE_NINJA_MCP_PAPERCLIP_TOKEN` ;
(6) mesurer les ressources au runtime ; (7) valider la forme de l'arbre de
rétention qui garde le dump et le drill réconciliés après P4, drill compris
(podAffinity) ; (8) ouvrir les PR de P3 et P4 en tenant compte des chemins
réservés, dont le merge est réservé à Paul ; (9) ne pas annuler PLT-692 avant
la qualification des données et de la restaurabilité.
