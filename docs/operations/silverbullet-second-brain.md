# Second brain SilverBullet (POC PLT-810)

Second brain SilverBullet deploye dans le cluster homelab, isole : une seule `HTTPRoute`
sur `Gateway/internal` (aucune sur `Gateway/external`), version epinglee
`ghcr.io/silverbulletmd/silverbullet:2.12.1-slim` (digest dans le manifeste, image slim
sans Chromium), un seul compte (`SB_USER`, mot de passe genere dans le cluster :
`ExternalSecret` + generateur `Password`, `CreatedOnce`, `Orphan`, aucun secret dans Git),
un seul pod et un seul volume RWO.

## Source de verite

| Element | Source | Ou |
|---|---|---|
| Manifestes, configuration, gabarits | Git | `k8s/applications/tools/silverbullet/` |
| Notes, pieces jointes, liens | L'espace SilverBullet | PVC `silverbullet-space`, monte sur `/space` |
| Plan de sauvegarde | Git | `k8s/infrastructure/controllers/velero/schedules/daily-silverbullet.yaml` |

Regle : **Git porte la structure** (ce qui rend l'espace valide), **l'espace porte les
donnees** : aucune note n'entre dans le depot Git partage et n'y revient ; configuration et
gabarits sont montes en lecture seule (ils se changent par Git, pas depuis l'interface).

## Convention Markdown et frontmatter

Cinq types de note (`Sources/`, `Connaissances/`, `Journal/`, `Projets/`, `Decisions/`) ;
frontmatter stable :

```yaml
id: kb-<type>-<YYYY-MM-DD>-<seq>
type: source|knowledge|journal|project|decision
status: draft|active|archived
created: YYYY-MM-DD
sources: []
tags: kb-note
```

- **ID de note** : `kb-<type>-<YYYY-MM-DD>-<seq>` (exemple `kb-decision-2026-12-08-01`),
  unique, stable, jamais reutilise, independant du titre : renommer une page ne change pas
  son identifiant. Les gabarits proposent `-01`, l'auteur ajuste la sequence.
- **Schema** : `tag.define` de `kb-note` dans `CONFIG.md` ; `sources` est une liste de
  chaines (URL ou reference de page).
- **Liens** : entre notes, wikilinks (`[[Projets/plume]]`) ; vers l'exterieur, references
  dans `sources` ; une note `source` materialise le document externe, les autres y renvoient.
- **Pieces jointes** : deposes dans `Attachments/`, lies par wikilink ; sur le PVC, donc
  sauvegardes.
- **Import** : depose du fichier dans l'espace (interface) ou ecriture d'une page dans le
  dossier de l'espace ; une source externe se copie, puis on fixe son frontmatter
  (`type: source`, `sources: [url]`).
- **Export** : l'espace est un dossier de Markdown, sans format proprietaire ; l'export
  est une copie du dossier (Velero, ou copie par `bash scripts/kubectl-ro.sh`).

## Un seul redacteur, pas de double synchronisation

- Un seul redacteur, un seul serveur, un seul volume RWO : pas d'ecriture concurrente.
- `SB_DISABLE_SERVICE_WORKER=1` : le navigateur ne conserve pas de copie de l'espace ;
  lecture et ecriture passent par le serveur, donc il n'existe pas de seconde copie.
- **Pas de double sync avec Drive** : ces moteurs se basent sur la date de modification et
  introduiraient une seconde source de verite ; Drive reste la source des documents
  externes, importes manuellement comme notes `source`.
- Conflits : aucune fusion automatique ; une edition faite hors application est rechargee
  par le watcher du serveur, l'arbitrage se fait sur l'historique de sauvegarde.

## Sauvegarde et restauration

Velero/Kopia : `velero-daily-silverbullet` couvre le namespace `silverbullet` avec
`defaultVolumesToFsBackup: true` vers `storageLocation: r2` (TTL 14 jours) : le PVC et les
pieces jointes sont sauvegardes en FS vers R2 ; configuration et gabarits sont dans Git.
Le PVC porte aussi les labels de recurring job Longhorn (`default`, `offsite`).

Procedure de restauration (ecrite, non executee dans cette PR ; format de reference :
`docs/operations/pg-shared-oke-backup-drill.md`) :

1. `just backup-audit` : confirmer une sauvegarde Velero recente du namespace.
2. Restaurer dans un namespace isole (chemin admin, operateur avec le CLI velero) :
   `velero restore create --from-backup <backup> --namespace silverbullet-restore`.
3. Controler : `bash scripts/kubectl-ro.sh get pvc -n silverbullet-restore` puis
   `bash scripts/kubectl-ro.sh get pods -n silverbullet-restore` (fichiers : `kubectl exec`
   est hors perimetre de `kubectl-ro.sh`, chemin admin).
4. Controler l'application : redeployer l'app (reconciliation Argo), verifier que
   l'espace affiche les notes du backup.
5. En cas d'echec de la restauration Velero : retention du PV (ordre : Velero d'abord).

## Gates de promotion (hors de cette PR)

Preuve STATIC livree ici (`just check-affected` vert). Promotion selon les gates
existantes : Runtime (`just post-merge-verify`), Restauration (drill execute), Isolation
(preuve Hubble via `bash scripts/kubectl-ro.sh hubble observe`).

## Limites connues

- SilverBullet 2.x en mode single-space (identifiants par variables d'environnement) :
  mode deprecie en amont ; la branche 3.x impose une migration (`users.json`) : ne pas
  fusionner un bump majeur sans migration.
- `Library/` et la configuration sont en lecture seule (Workbench ne les edite pas).
- Aucun `ServiceMonitor` : surveillance par la couverture generique kube-prometheus-stack.
- `CONFIG.md` monte en `subPath` : un changement dans Git exige un redemarrage du pod.
