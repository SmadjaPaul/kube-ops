# Overlays RHDH inertes (PLT-725)

Conclusion : overlays prets, hors ligne et **non references** (ni Argo, ni ApplicationSet, ni
kustomization active). Aucun cluster, aucun deploiement, aucun appel de modele, aucun secret,
`values.yaml` inchange. Preuve **STATIC** ; ce qui exige le cluster est **NOT_TESTED**. Fixtures :
`tests/fixtures/rhdh-plugins/`, contrat `tests/harness/rhdh-plugin-overlay-contract-test.sh`.

Cibles : `rhdh-community/rhdh:2.1.0`, chart `redhat-developer-hub` 3.4.21, index epingle
`quay.io/rhdh/plugin-catalog-index:2.1` (`sha256:370f3c4e...`, publie le 2026-11-04, Backstage
1.54.9). Source de verite des versions, supports et digests : l'image de l'index elle-meme
(`dynamic-plugins.default.yaml`, `rhdh-supported-plugins.csv`, entites `Package`), figee dans
`tests/fixtures/rhdh-plugins/pinned-index.yaml` ; configuration : documentation upstream et
code des plugins, `rhdh-plugin-export-overlays` ; blog vikaspogu : concepts seulement.

## Plugins retenus

| Plugin | Origine | Support | Version | Digest | Role |
|---|---|---|---|---|---|
| `@backstage/plugin-kubernetes` | upstream | Production | 0.12.22 | `sha256:286f0cee` | frontend, deja actif |
| `@backstage/plugin-kubernetes-backend` | upstream | Production | 0.21.10 | `sha256:4ded99eb` | backend, deja actif |
| `@backstage-community/plugin-topology` | communaute | Production | 3.0.7 | `sha256:e40ff8f8` | frontend, candidat |
| `...-backstage-plugin-scorecard` | Red Hat | Red Hat Tech Preview | 4.5.2 | `sha256:51c58070` | frontend, candidat |
| `...-backstage-plugin-scorecard-backend` | Red Hat | Red Hat Tech Preview | 4.5.2 | `sha256:2803980c` | backend, candidat |
| `...-scorecard-backend-module-filecheck` | Red Hat | Red Hat Tech Preview | 1.1.7 | `sha256:094503b0` | module, candidat |
| `...-backstage-plugin-ai-catalog` | Red Hat | absent de l'index 2.1 | — | — | aucune image OCI pour 2.1 |

Licences : plugins upstream Backstage et Topology sous Apache-2.0 ; plugins Red Hat sous les
RHDH Terms and Conditions ; licence de l'image construite dans `licenses/build-container-LICENSE`
(Apache-2.0 pour le conteneur de build), a confirmer sur l'image pinsee a l'activation.

## AI Catalog : donnees pretes, aucune activation possible

L'index 2.1 ne contient aucun package AI Catalog (ni dans `dynamic-plugins.default.yaml`, ni
dans le CSV des plugins supportes, ni dans les entites `Package`) : pas d'image OCI pour RHDH
2.1. L'overlay prepare les **donnees** et les **regles de catalogue**, pas un plugin. Kinds du
SDK : `AiResource` (categories `agent`, `skill`, `rule`, `mcp-server`, `ai-model`) et
`AiModelServerAPI` (categorie `model-server`) ; annotations exigees :
`rhdh.io/ai-asset-category`, `rhdh.io/ai-asset-version` (semver), `rhdh.io/ai-asset-source`.
Le SDK n'expose aucune cle de app-config : il se configure via son fournisseur d'entites, d'ou
l'absence de dependance a la livraison Atlas (entites Backstage ordinaires, `example.com`
seulement). rhdh-poc autorise deja `AiResource` ; `AiModelServerAPI` s'ajouterait a l'activation.

## Scorecards : trois indicateurs pilotes, sans score invente

Red Hat Tech Preview. Configuration : `scorecard.dataRetentionDays`,
`scorecard.metricProviders.<datasource>.<provider>...`, `scorecard.aggregationKPIs`, seuils par
cle (`success`, `warning`, `error`) avec couleur et icone. Le module `filecheck` produit une
metrique booleenne `filecheck.<id>` : chemin relatif au depot de l'entite, entite `Component`
avec `backstage.io/source-location` ; seuils par defaut `exist` (vert) et `missing` (rouge).

| Indicateur | Metrique | Statut | Source | Date | Preuve |
|---|---|---|---|---|---|
| `gitops-declared` | `filecheck.gitops` | `declared` | `k8s/applications/platform/rhdh-poc/argocd-app.yaml` | 2026-12-02 | STATIC |
| `backup-declared` | `filecheck.backup` | `absent` | `k8s/applications/platform/rhdh-poc/kustomization.yaml` | 2026-12-02 | STATIC |
| `last-known-restore` | — | `unknown` | — | — | — |

`gitops-declared` : descripteur Argo CD dans Git, deploiement **declare**, reconciliation non
prouvee. `backup-declared` : base du portail en `emptyDir` reconstruit depuis Git, aucune
sauvegarde declaree ; le chemin de la metrique est l'emplacement attendu, absent du depot,
donc `missing`, jamais un vert invente. `last-known-restore` : aucune restauration prouvee,
indicateur `unknown` (source, date et niveau de preuve vides). Dependance : `filecheck` ne voit
que des entites `Component` issues d'une ingestion catalogue (`source-location`), absente de
cette PR : resultat runtime **NOT_TESTED**.

## Vues operationnelles : lecture seule

Kubernetes (Production) et Argo CD (overlay communautaire, deja actifs) sont en lecture seule ;
Topology (Production) est un candidat frontend qui consomme ces donnees. Aucun cluster ni
instance Argo CD declare (`clusters: []`, `instances: []`) : aucun identifiant reel. Droits
minimum, en lecture seule par le compte de service du portail :

```yaml
rules:
  - {apiGroups: ['*'], resources: [pods, pods/log, configmaps, services, deployments, replicasets, horizontalpodautoscalers, ingresses, statefulsets, limitranges, resourcequotas, daemonsets], verbs: [get, list, watch]}
  - {apiGroups: [batch], resources: [jobs, cronjobs], verbs: [get, list, watch]}
  - {apiGroups: [metrics.k8s.io], resources: [pods], verbs: [get, list]}
```

Association des entites (hors de cette PR) : `backstage.io/kubernetes-id`,
`backstage.io/kubernetes-namespace`, `backstage.io/kubernetes-label-selector` ; `argocd/app-name`,
`argocd/project-name`, `argocd/app-namespace`, `argocd/app-selector`, `argocd/instance-name`.

## Ordre d'activation, rollback, budget, stockage

1. Vues operationnelles : activer Topology, declarer le `ClusterRole` lecture seule, poser les
   annotations sur une entite pilote. Preuve : RUNTIME (pods et EndpointSlice du portail via
   `scripts/kubectl-ro.sh`, logs du backend sans erreur de plugin).
2. Scorecards : frontend, backend et module `filecheck`, avec l'ingestion catalogue
   (`source-location`). Preuve : RUNTIME (metriques `filecheck.*` presentes, etats attendus,
   aucun vert invente) ; `just app-test rhdh-poc` reste la porte applicative.
3. AI Catalog : uniquement quand une image compatible 2.1 existe ; fusionner entites et regles.

Rollback : chaque lot se revert seul (`git revert` du commit d'activation, Argo reconcile) ; les
plugins inertes n'ont aucun effet de bord a defaire. Intelligent Assistant et Orchestrator
restent desactives dans tous les lots.

Budget memoire, lecture des **requests** (reservation) : portail `768Mi` + base `256Mi` =
`1 Gio`, sous la borne de `2 Gio`. Les **limites** cumulent `2Gi + 1Gi` (a surveiller) ; la
mesure runtime (RSS reels) est **NOT_TESTED**, comme demande. Aucun overlay ne touche aux
`resources`.

Stockage : la base du portail est un `emptyDir` (aucun PVC), contenu reconstruit depuis Git. Le
backend Scorecards y conserve son historique (`dataRetentionDays: 365`) : aujourd'hui aucun effet
sur le stockage persistant ; si la persistance est activee plus tard, cet historique devient
persistant et devra entrer dans la couverture de sauvegarde. `intelligentAssistant.enabled: false`
reste declare dans `values.yaml` ; aucun overlay ne mentionne Intelligent Assistant ni
Orchestrator (verifie par le contrat).
