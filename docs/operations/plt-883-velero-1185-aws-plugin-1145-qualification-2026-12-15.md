# PLT-883 qualification Velero 1.18.5 + plugin AWS 1.14.5

Status: **desired state qualified (STATIC) ; runtime R2 non exerce** (2026-12-15).

## Perimetre

Le core Velero et le plugin AWS sont qualifies ensemble : la ligne plugin 1.14.x est
la ligne compatible avec Velero 1.18.x (le plugin 1.15.x exige Velero 1.19.x, cf.
kube-ops#2339 qui a revert v1.15.0). Le chart Helm reste en 12.2.5 : ce ticket ne
monte pas le chart et ne passe pas en Velero 1.19.

| Composant | Avant | Apres | Source du desired state |
|---|---|---|---|
| Core Velero | `docker.io/velero/velero:v1.18.2` (defaut du chart 12.2.5) | `docker.io/velero/velero:v1.18.5` | `k8s/infrastructure/controllers/velero/values.yaml` (`image.tag`) |
| Plugin AWS | `velero/velero-plugin-for-aws:v1.14.4@sha256:c85a7fa8...` | `velero/velero-plugin-for-aws:v1.14.5@sha256:10e72157...` | `k8s/infrastructure/controllers/velero/values.yaml` (`initContainers`) |
| Chart | `velero` 12.2.5 | `velero` 12.2.5 (inchange) | `k8s/infrastructure/controllers/velero/kustomization.yaml` |

Le core reste en forme **tag, sans digest** : la barriere d'admission du drill
Home Assistant (`ha-restore-test-pod-guard`,
`k8s/infrastructure/controllers/velero-ha-restore-drill/admission.yaml`) n'admet que
`docker.io/velero/velero:vX.Y.Z` pour l'init container `restore-wait` que Velero
cree depuis l'image du serveur. Un digest sur le core changerait la forme rendue et
fermerait ce drill. La regle Renovate du core porte donc `pinDigests: false`.

Le label `app.kubernetes.io/version` du chart reste `1.18.2` (c'est l'`appVersion`
du chart, pas l'image) : il ne decrit plus le binaire en cours d'execution.

## Verification des images publiees et provenance

Constate sur le registre Docker Hub le 2026-12-15 (index multi-architecture) :

| Image | Digest de l'index | Manifeste linux/amd64 | Cree | Attestation |
|---|---|---|---|---|
| `velero/velero:v1.18.5` | `sha256:cb6211a50cc2e14392399b071ff2346585edf5f93a5039b61a5f3f7f88aab71e` | `sha256:f404dedc4b32b43ef9aebdab839d86914e1d1bd3876da9160dba19d25c5dbe1a` | 2026-11-30 | aucune (ni SBOM ni provenance publies) |
| `velero/velero-plugin-for-aws:v1.14.5` | `sha256:10e721576fcdad8b3cf2824015f8bab859d86282bb70f4492be80bec00ff5d84` | `sha256:3efabda2ea104429d50bc725e36fe3d59b16fc0f96bc958ac3b002a478def9bc` | 2026-11-30 | provenance SLSA pour `linux/amd64`, `linux/arm64`, `linux/arm/v7` |

La provenance SLSA du plugin est publiee par Docker Hub ; l'image du core n'en
publie aucune : sa provenance repose sur la release amont et le digest de l'index,
pas sur une attestation de build.

## Variables checksum R2 : conservees

`AWS_REQUEST_CHECKSUM_CALCULATION=when_required` et
`AWS_RESPONSE_CHECKSUM_VALIDATION=when_required` restent declares dans
`configuration.extraEnvVars` (le chart 12.x les injecte dans le serveur **et**
dans le node-agent). Le plugin 1.14.5 fait heriter a l'uploader S3 le parametre de
checksum du client, ce qui est la correction visee pour les uploads multipart vers
un stockage S3-compatible.

Ces variables ne sont **pas** declarees dans `nodeAgent.extraEnvVars` : le chart
les y injecte deja, un doublon produit des cles env en double et fait echouer le
diff server-side apply d'Argo pour toute l'application `infra-controllers`
(cf. kube-ops#1304). Le contrat
`tests/harness/velero-image-qualification-test.sh` verifie qu'elles apparaissent
exactement une fois dans le serveur et une fois dans le node-agent du rendu.

Elles sont conservees tant qu'un test controle n'a pas prouve qu'elles sont
redondantes : ce ticket ne les retire pas.

## Point securite GO-2026-7051 / GO-2026-7052

`govulncheck` **n'a pas ete execute** : ni `go` ni `govulncheck` ne sont
presents dans le pod de travail (outil absent, non installe). L'analyse ci-dessous
est une lecture statique du binaire publie, pas un `govulncheck`.

Constat tire du build info des deux binaires (extrait des couches OCI publiees) :

| Binaire | Toolchain | `golang.org/x/net` | Module |
|---|---|---|---|
| `velero` (core v1.18.5) | `go1.26.11` | `v0.62.0` | `github.com/vmware-tanzu/velero v1.18.5` |
| `velero-plugin-for-aws` (v1.14.5) | `go1.26.11` | `v0.62.0` | `github.com/vmware-tanzu/velero-plugin-for-aws v1.14.5` |

La base de vulnerabilites Go corrige ces deux entree dans la bibliotheque
standard en **Go 1.26.12** et dans `golang.org/x/net` en **v0.64.0** :

- `GO-2026-7051` (CVE-2026-97044, consommation CPU excessive dans le traitement
  IDNA de `net/http`) ;
- `GO-2026-7052` (CVE-2026-97047, consommation CPU excessive dans `ReverseProxy`
  quand il relaie beaucoup de trailers).

Les images v1.18.5 / v1.14.5 sont donc **en dessous des seuils de correction**
(Go 1.26.11 < 1.26.12, x/net v0.62.0 < v0.64.0). Atteignabilite, lue sur les
symboles presents dans les binaires publies :

- `GO-2026-7051` : `net/http.idnaASCII` et `net/http.(*Request).write` sont
  lies dans les deux binaires ; le SDK AWS passe par `net/http` a chaque
  requete. La conversion IDNA ne se declenche que sur un hote non ASCII (le point
  de terminaison R2 est en ASCII), mais la presence des symboles ne permet pas de
  conclure a l'absence d'atteignabilite : **un `govulncheck` reste a lancer** sur
  les deux images avant de qualifier ces tags de « corriges ».
- `GO-2026-7052` : ni `net/http/httputil.(*ReverseProxy)` ni
  `golang.org/x/net/http2.(*responseWriterState)` ne sont lies dans les deux
  binaires : les symboles concernes sont absents du programme.

Conclusion : ces tags **ne sont pas promus comme « corriges »** des CVE
GO-2026-7051/7052. Ils apportent les correctifs OpenSSL de l'image du core, la
sync BSL qui ignore les PodVolumeBackup incomplets, et le checksum herite de
l'uploader S3 du plugin. La correction `x/net >= v0.64.0` / `Go >= 1.26.12`
reste un backport amont a attendre, ou un backport signe a qualifier
separement.

## Rendu du chart

Rendu de `k8s/infrastructure/controllers/velero` (`kustomize build --enable-helm`) :
serveur et node-agent en `docker.io/velero/velero:v1.18.5`, init container du
serveur en `velero/velero-plugin-for-aws:v1.14.5@sha256:10e72157...`, une seule
occurrence de chaque variable checksum dans chaque workload. Le contrat
`tests/harness/velero-image-qualification-test.sh` fige ce rendu.

## Bornes Renovate

| Regle | Borne | Raison |
|---|---|---|
| `Velero core` | `^v1.18.` | le plugin AWS reste en 1.14.x, qui exige Velero 1.18.x |
| `Velero core` | `pinDigests: false` | la barriere du drill HA exige la forme `docker.io/velero/velero:vX.Y.Z` |
| `Velero plugin AWS` | `^v1.14.` | regle existante (kube-ops#2339) |

La regle `Velero core` se leve dans la PR qui monte le chart (12.2.x -> 12.3.x),
comme la regle du plugin.

## Runtime non exerce

Ce qui reste a prouver, sur donnees jetables, apres merge et reconciliation
Argo (le cluster n'est pas accessible depuis ce poste) :

1. Backup multipart vers R2, puis verification des objets et de leurs checksums
   dans le bucket `homelab-backup-velero` (prefixe `velero/`) ;
2. Restauration d'un PVC de test dans un namespace isole, sans toucher la
   production ;
3. Verification du repository Kopia et de la BSL `r2` (lisibles, ecritures
   possibles).

Commandes du depot pour cette preuve :

```bash
just investigate velero homelab
bash scripts/kubectl-ro.sh --cluster homelab get backups.velero.io -n velero
bash scripts/velero-restore-drill.sh preflight --source <ns> --backup <nom>
bash scripts/velero-restore-drill.sh verify --restore <nom>
just backup-audit
```

## Niveaux de preuve

- **STATIC** : versions, digests, provenance des images publiees, rendu du chart,
  absence de doublon des variables checksum, bornes Renovate — `PASS` (contrat
  `tests/harness/velero-image-qualification-test.sh` et
  `tests/renovate-policy-test.mjs`).
- **CI** : la porte de la PR rejoue ces contrats.
- **RECONCILED** : Argo Synced + Healthy sur le commit — non exerce ici.
- **RUNTIME** : backup multipart vers R2, restauration d'un PVC de test,
  repository Kopia et BSL — `NOT_EXECUTED`.
- **USER** : hors perimetre.

## Suivi PLT-1069 : chart 12.2.6 (2026-12-23)

Status: **desired state qualified (STATIC)**. Les sections ci-dessus decrivent
l'etat au 2026-12-15, avec le chart 12.2.5.

Le chart passe de 12.2.5 a 12.2.6. Le core (`v1.18.5`) et le plugin AWS
(`v1.14.5`) ne changent pas. La regle Renovate `Velero core` reste : la ligne
Velero reste 1.18.x.

- Archives publiees `velero-12.2.5` et `velero-12.2.6` : `appVersion` 1.18.2 dans
  les deux. `diff -r` : `version` dans `Chart.yaml` et un avis de deplacement du
  depot en tete du `README.md`. Templates, CRD et valeurs identiques.
- Rendu de `k8s/infrastructure/controllers/velero` avant et apres : seules les
  etiquettes `helm.sh/chart` changent. Images et CRD identiques.
- `tests/harness/velero-image-qualification-test.sh` admet la seule version
  12.2.6.

Effet au merge : les etiquettes des pods changent, donc `velero` et `node-agent`
redemarrent. Preuve RUNTIME a obtenir apres la synchro : un Backup `Completed`
avec ses PodVolumeBackup.
