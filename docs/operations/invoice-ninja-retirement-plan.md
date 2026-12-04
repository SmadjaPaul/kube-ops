# Invoice Ninja — inventaire d'usage et plan de retrait réversible (PLT-737)

Invoice Ninja n'est plus un prérequis du formulaire Studio ni de la cible
freelance : c'est un **candidat au retrait**, pas une décision de suppression.
Ce lot est un inventaire en lecture seule et un plan réversible : aucune
suppression, aucun `scale-down`, aucun secret lu, aucune modification de l'état
desired. Preuve : `STATIC` (Git). Statuts : `PASS`, `FAIL`, `BLOCKED`,
`NOT_TESTED`, `NOT_PROVEN`.

Le contrat `tests/harness/invoice-ninja-retirement-plan-test.sh` garde ce plan
aligné sur le dépôt : chaque dépendant GitOps listé au §2 doit être couvert par
une phase, et l'empreinte annoncée au §8 doit correspondre aux manifestes
rendus.

## 1. Inventaire GitOps

Application Argo `app-invoice-ninja` (ApplicationSet `apps`, projet `apps`,
namespace `invoice-ninja`), chemin `k8s/applications/business/invoice-ninja`.

| Objet | Fichier | Point d'attention |
|---|---|---|
| Namespace `invoice-ninja` | `namespace.yaml` | `Prune=false,Delete=false` : le retrait Git ne supprime ni le namespace ni les PVC |
| Deployment `invoice-ninja` (php-fpm + nginx) | `deployment.yaml` | images épinglées par digest, stratégie `Recreate` |
| StatefulSet `invoice-ninja-mysql` | `mysql.yaml` | MySQL épinglé ; son PVC `data` (10 Gi) est un `volumeClaimTemplate`, invisible dans Git |
| Deployment `invoice-ninja-redis` | `redis.yaml` | cache, session, file d'attente : données dérivées, non autoritaires |
| Service `invoice-ninja` + HTTPRoute `facture.smadja.dev` | `service-route.yaml` | Gateways `external` et `internal` ; DNS public |
| CiliumNetworkPolicy (app, mysql, redis) | `networkpolicy.yaml` | ingress fermée par défaut |
| ConfigMap `invoice-ninja-env` / `invoice-ninja-nginx` | `config.yaml` | `MAIL_MAILER=log` (SMTP différé) ; compte applicatif initial déclaré ici |
| ExternalSecret `invoice-ninja-runtime`, `invoice-ninja-mysql` | `externalsecret.yaml` | clés Doppler `infrastructure/prd` ; aucune valeur dans Git |
| CronJob `invoice-ninja-mysql-logical-backup` (04:15 UTC) | `backup-logical.yaml` | `mysqldump --single-transaction --set-gtid-purged=OFF` vers `logical-backups/mysql-latest.sql` sur le PVC `storage` |
| ConfigMap + CronJob `invoice-ninja-mysql-restore-drill` (dimanche 04:40 UTC) | `restore-drill.yaml` | drill PLT-692 : restaure le dump dans une instance MySQL vide, compare les comptes, rouvre la datadir |
| Schedule Velero `velero-daily-invoice-ninja` (04:35 UTC) | schedule Velero | R2, `defaultVolumesToFsBackup: true`, `ttl: 336h` |
| ResourceModifier Velero `restore-pvc-isolation` | modifieur Velero | isole la restauration du PVC source |

## 2. Dépendants hors arbre de l'application

Chaque fichier `k8s/` hors arbre qui mentionne `invoice-ninja` est un
dépendant du retrait : il est listé ici avec la phase qui le traite.

| Chemin | Rôle au retrait | Phase |
|---|---|---|
| `k8s/applications/business/kustomization.yaml` | retire l'application du domaine `business` | P4 |
| `k8s/bootstrap/argocd-root/applications-project.yaml` | destination de namespace du projet Argo `applications` | P4 (chemin réservé) |
| `k8s/infrastructure/auth/authentik/extra/blueprints/apps-invoice-ninja.yaml` | provider OIDC, application et policy bindings | P4 (chemin réservé) |
| `k8s/infrastructure/auth/authentik/extra/authentik-objects.inventory.tsv` | inventaire Authentik : les deux lignes restent | P4 (chemin réservé) |
| `k8s/infrastructure/auth/authentik/extra/kustomization.yml` | charge le blueprint dans la ConfigMap Authentik | P4 (chemin réservé) |
| `k8s/infrastructure/auth/authentik/extra/secrets.yml` | câblage du secret client OIDC | P4 (chemin réservé) |
| `k8s/infrastructure/auth/authentik/values.yaml` | nom du Secret de blueprint applicatif | P4 (chemin réservé) |
| `k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml` | modifieur de restauration isolé | P4 |
| `k8s/infrastructure/controllers/velero/schedules/daily-invoice-ninja.yaml` | sauvegarde Velero quotidienne | P4, à conserver jusqu'à la fin de la conservation |
| `k8s/infrastructure/controllers/velero/schedules/kustomization.yaml` | liste le schedule Velero | P4 |
| `k8s/infrastructure/monitoring/alloy/values.yaml` | exclusion de namespace pour la collecte des logs | P4 |
| `k8s/infrastructure/security/agent-operator/scope.tsv` | namespace exclu des écritures de l'identité agent | P4 (chemin réservé) |

## 3. MCP, intégrations et accès autorisé

**MCP dormant.** Le MCP `invoice-ninja-mcp` (Deployment + Service, ConfigMap
d'instance, ExternalSecret de jeton, CiliumNetworkPolicy à ingress vide) n'est
pas rendu par le Kustomize, n'a pas de HTTPRoute et n'a aucun consommateur. Le
serveur amont refuse de démarrer sans un `MCP_TOKEN_*` : le réveiller exigerait
une identité de consommateur revue, un jeton porteur borné et une politique
d'entrée. Les capacités de création, d'envoi et d'annulation de factures sont
désactivées dans l'instance : rien à migrer. La clé Doppler
`APP_INVOICE_NINJA_API_TOKEN` référencée par le manifeste dormant est à révoquer
à P4/P5, hors Git.

**Intégrations.**

- **D1 / Stripe** : les commandes e-shop et les accords de licence sont la
  source de vérité. La projection des commandes payées vers Invoice Ninja est
  asynchrone et **hors de ce dépôt** : son implémentation doit être identifiée
  et gelée avant P3, sinon la chaîne continue d'écrire dans une cible morte.
  Statut dans ce lot : `NOT_PROVEN`.
- **SuperPDP** : transport de la PA et de l'e-facturation, externe à Invoice
  Ninja. **Migadu** : SMTP différé (`MAIL_MAILER=log`), aucune dépendance
  active. **PostHog** : analyse et marketing, hors périmètre.
- **Formulaire Studio et cible freelance** : ne sont plus des prérequis ; aucun
  consommateur à déplacer dans ce dépôt.

**Accès autorisé.** Provider OAuth2 et application Authentik dédiés, policy
bindings sur les groupes `lechaplais` (ordre 10) et `authentik-admins` (100). Le
mode `policy_engine_mode: any` fait qu'un binding résiduel continuerait
d'accorder l'accès : le retrait passe par `apps-retired.yaml` (`state: absent`),
en conservant les lignes de l'inventaire Authentik — contrat
`npm run check:authentik-retirements`. L'identité `agent-operator` n'a aucune
écriture sur ce namespace : aucune voie d'écriture à un agent pendant le
retrait.

## 4. Données, sauvegardes et conservation

**Données présentes.** La base MySQL `ninja` porte clients, devis, factures,
projets et feuilles de temps ; les fichiers exportés (PDF, pièces jointes,
logo) vivent dans les PVC `public` et `storage` ; Redis ne porte que du
dérivé. La **volumétrie** (nombre de clients, devis, factures, projets) est
`NOT_PROVEN` : elle exige une lecture du cluster, absente de ce lot (§8). La
lecture à produire est un `COUNT(*)` par table via `scripts/kubectl-ro.sh`, en
lecture seule, et le résultat ne conserve que des compteurs agrégés, jamais de
nom, d'adresse ou de contenu de pièce.

**Sauvegardes.** Velero quotidien (04:35 UTC) vers R2, volumes inclus,
rétention `336h` (14 jours) ; recurring job Longhorn sur les trois PVC déclarés
en Git (`persistent-offsite-backup: enabled`), le PVC du StatefulSet MySQL
n'ayant pas ces labels et n'étant couvert que par Velero ; dump logique
quotidien dans le PVC `storage`, inclus dans le backup Velero de 04:35 ; drill
PLT-692 hebdomadaire (dimanche 04:40) qui restaure le dump dans une instance
MySQL **de la même version** que la production — le contrat
`tests/harness/invoice-mysql-drill-version-contract-test.sh` refuse tout écart —
puis compare les comptes de tables et de lignes à la réouverture de la
datadir. Conséquence : 14 jours de rétention Velero ne couvrent pas une
obligation de conservation pluriannuelle ; l'export du §5 doit vivre hors du
cluster.

**Conservation légale.** Les documents de facturation et les pièces commerciales
sont soumis à une obligation de conservation (10 ans pour les documents de
facturation, durée à faire confirmer par le comptable du Studio). Le dépôt ne
tranche pas et ne peut pas le prouver : la durée applicable et le sort des
exports relèvent d'une décision écrite de Paul, pas de ce document. Tant
qu'elle manque, P3 n'est pas ouvert. Le ticket PLT-692 n'est pas annulé avant
que les données et la restaurabilité soient qualifiées.

## 5. Export vérifiable (P1)

1. Rejouer le dump du CronJob à l'identique (mêmes options : `--single-transaction
   --quick --skip-lock-tables --no-tablespaces --set-gtid-purged=OFF --routines
   --events --triggers`), sans élargir les droits du compte de sauvegarde.
2. Calculer le `sha256` du dump et du contenu des PVC `public` et `storage` ; le
   checksum va dans le rapport de preuve, le contenu n'en sort jamais.
3. Copier l'artefact hors du cluster (bucket R2 de sauvegarde) : le PVC
   `storage` ne doit jamais rester l'unique copie.
4. Vérifier l'import dans une instance MySQL de la version épinglée de
   production : base `ninja` créée, import du dump à code de retour zéro,
   application capable de lire la base restaurée, comptes de tables et de lignes
   concordants avec le drill (preuve attendue : `RESTORE_DRILL=PASS`).
5. Recopier le `sha256` depuis le bucket et le comparer à celui du dump.

Critères d'acceptation de P1 : dump non vide, `sha256` enregistré, import à code
zéro, comptes concordants, copie hors cluster vérifiée par son `sha256`. Un
export qui ne passe pas ces cinq points ne débloque pas P3.

## 6. Retrait par phases

| Phase | Objet | Changement | Preuve exigée | Statut |
|---|---|---|---|---|
| P0 | Inventaire et plan | ce PR : document et contrat CI | CI verte, contrat du plan vert | `PASS` |
| P1 | Export vérifiable | aucun changement Git ; export hors cluster et rejeu du drill | `sha256`, import à code zéro, `RESTORE_DRILL=PASS` | `NOT_PROVEN` |
| P2 | Qualification des accès, des données et de la conservation | aucun changement Git | compteurs agrégés, décision écrite de conservation | `NOT_PROVEN` |
| P3 | Gel des écritures | `replicas: 0` sur l'application, MySQL et Redis ; gel de la projection e-shop (hors dépôt) | Argo Synced, application en lecture seule | `NOT_PROVEN` |
| P4 | Retrait GitOps réversible | suppression de l'arbre de l'application et des dépendants du §2 | Argo Synced, inventaire d'orphelins (`scripts/argo-orphan-inventory.sh`) | `NOT_PROVEN` |
| P5 | Suppression des données | hors Git, décision de Paul après la fin de conservation | export vérifié, copie R2, drill `PASS` | `NOT_PROVEN` |
| P6 | Clôture | mise à jour de la documentation et du ticket PLT-692 | `just post-merge-verify` | `NOT_PROVEN` |

Contraintes de séquence : P3 laisse actives les sauvegardes (dump, schedule
Velero, drill) — la conservation prime sur le retrait ; P4 ne supprime ni le
namespace ni les PVC (`Prune=false,Delete=false`), l'empreinte de stockage
reste jusqu'à P5 ; P3 et P4 touchent des chemins réservés
(`k8s/infrastructure/auth/`, `k8s/bootstrap/`,
`k8s/infrastructure/security/agent-operator/`), ces PR-là sont réservées à
Paul (D-2026-11-30-06) ; P0 à P4 sont réversibles, P5 ne l'est pas pour les
données.

## 7. Rollback par phase

- P0 — aucun cluster touché : rollback = revert du commit de documentation.
- P1 — aucune mutation : rollback = abandon de l'export, l'artefact hors
  cluster restant ou étant effacé par décision.
- P2 — aucune mutation : rollback = sans objet, la décision écrite est
  révocable.
- P3 — revert du commit qui met `replicas: 0` : Argo remet les Pods, l'export
  P1 reste valable.
- P4 — revert du commit de retrait : l'Application `app-invoice-ninja` et ses
  objets reviennent. Le namespace et les PVC n'ont jamais été supprimés
  (`Prune=false,Delete=false`), l'application repart sur ses données ;
  `scripts/argo-orphan-inventory.sh` liste ce qui reste.
- P5 — restauration depuis l'export du §5 dans un namespace isolé, procédure
  `k8s/applications/business/invoice-ninja/RESTORE.md`. Au-delà de la rétention
  Velero et Longhorn, l'export est la seule copie : sa perte est irréversible.
- P6 — sans objet, clôture documentaire.

## 8. Ressources libérées

Empreinte déclarée, calculée sur les manifestes rendus par le Kustomize de
l'application (requêtes et limites des conteneurs des workloads permanents ;
les CronJob de dump et de drill sont éphémères et hors total) :

```
INVOICE_NINJA_FOOTPRINT cpu_requests=100m memory_requests=1120Mi cpu_limits=2600m memory_limits=2944Mi pvc_count=4 pvc_total=17Gi
```

Libéré à P4 : CPU et mémoire (100 m / 1120 Mi en requêtes, 2600 m / 2944 Mi en
limites), la route et le DNS `facture.smadja.dev`, l'application Authentik,
l'exclusion de namespace pour les logs, le schedule Velero et le drill. **Non
libéré à P4** : 4 volumes Longhorn (17 Gi) et les données qu'ils portent ; la
suppression du namespace est l'objet de P5. **Mesuré au runtime :
`NOT_PROVEN`** — la valeur réelle (CPU et mémoire employés, taille des PV,
occupation R2, durée effective des sauvegardes) exige un accès cluster, que le
pod d'agent n'a pas : `scripts/kubectl-ro.sh` répond `KUBE_ACCESS=BLOCKED`,
motif `canonical_operator_distribution_unavailable`. Mesure à produire par Paul
en local : `just status-app invoice-ninja`, `just runtime-inventory`,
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
seule ; (2) confirmer le dernier résultat `RESTORE_DRILL=PASS` du drill
PLT-692 sur les données de production ; (3) obtenir la décision écrite de
conservation — durée applicable et sort des exports ; (4) identifier et geler la
projection e-shop, hors de ce dépôt ; (5) révoquer les clés Doppler de
l'application à P4/P5, hors Git :
`APP_INVOICE_NINJA_APP_KEY`, `APP_INVOICE_NINJA_DB_PASSWORD`,
`APP_INVOICE_NINJA_DB_ROOT_PASSWORD`,
`APP_INVOICE_NINJA_INITIAL_ADMIN_PASSWORD`,
`APP_INVOICE_NINJA_OIDC_CLIENT_SECRET`, `APP_INVOICE_NINJA_API_TOKEN` ;
(6) mesurer les ressources au runtime ; (7) ouvrir les PR de P3 et P4 en
tenant compte des chemins réservés, dont le merge est réservé à Paul ; (8) ne
pas annuler PLT-692 avant la qualification des données et de la
restaurabilité.
