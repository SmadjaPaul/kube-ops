# Overlays RHDH et premier Scorecard (PLT-725)

Le scorecard de toolchain est activé dans `values.yaml`; AI Catalog, Topology et les overlays
opérationnels de test restent inertes. Aucun accès cluster, permission, secret ni budget mémoire
n'est ajouté. Preuve de configuration **STATIC** et contrat offline **CI** ; fonctionnement dans le
portail **NOT_PROVEN** jusqu'au test runtime. Les fixtures inertes restent dans
`tests/fixtures/rhdh-plugins/`; contrat `tests/harness/rhdh-plugin-overlay-contract-test.sh`.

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
| `...-backstage-plugin-scorecard` | Red Hat | Red Hat Tech Preview | 4.5.2 | `sha256:51c58070` | frontend, actif |
| `...-backstage-plugin-scorecard-backend` | Red Hat | Red Hat Tech Preview | 4.5.2 | `sha256:2803980c` | backend, actif |
| `...-scorecard-backend-module-filecheck` | Red Hat | Red Hat Tech Preview | 1.1.7 | `sha256:094503b0` | module, actif |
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

## Scorecards : contrat de toolchain déclaré

Red Hat Tech Preview. Le premier scorecard actif vérifie uniquement la présence de `mise.lock`
pour les dépôts qui déclarent `toolchain: mise` dans Atlas. Il mesure le contrat STATIC, pas les
versions installées, la CI ou les workers. Le module `filecheck` produit `filecheck.mise-lock` à
partir du chemin relatif et de `backstage.io/source-location` ; le fichier manquant est une erreur.
Atlas génère `scorecard.io/disabled-metrics: filecheck.mise-lock` sur les autres Components : la
métrique ne s'applique pas et reste unknown, sans erreur rouge inventée.

| Indicateur | Métrique | Portée | Preuve |
|---|---|---|---|
| Contrat lock déclaré | `filecheck.mise-lock` | Components dont Atlas déclare `toolchain: mise` | STATIC (présence de fichier uniquement) |
| Contrat toolchain absent | métrique désactivée sur l'entité | Components sans déclaration | unknown / non applicable |

Le catalogue Atlas et ses annotations doivent être ingérés pour que le filtrage par entité soit
effectif. La configuration et le rendu offline sont testables dans cette PR ; résultat Scorecards
runtime **NOT_PROVEN** jusqu'à vérification dans le portail. Les indicateurs backup et GitOps
restent inactifs tant que les droits runtime associés ne sont pas validés.

## Vues opérationnelles : préparation en lecture seule

Depuis PLT-781, le plugin Kubernetes a une cible en lecture seule sur le homelab (cluster `homelab`, droits
limités à des namespaces listés) ; Argo CD reste sans instance jusqu'à PLT-731 ; Topology reste désactivé. Mise en place, droits exacts et
preuves : [rhdh-kubernetes-argocd-readonly.md](../platform/rhdh-kubernetes-argocd-readonly.md). Le backend
Kubernetes utilise le compte de service du portail pour tous ses utilisateurs : la vue n'est donc pas filtrée par
identité tant que le RBAC (PLT-731) n'est pas actif. Les
fixtures ci-dessous restent inactives et servent de référence au contrat.

Le contrat PLT-743 prépare une fixture **inactive** dans
`tests/fixtures/rhdh-plugins/readonly-integrations/`. Le Role est limité au namespace de la fixture,
énumère les API groups et ressources nécessaires, et n'accorde que `get`, `list`, `watch` (metrics
`get`, `list`). Les logs de pods sont exclus : ils peuvent contenir des données sensibles et ne sont
pas nécessaires aux vues catalogue/Topology qualifiées ici. Secrets, ConfigMaps, wildcard, binding,
token et instance ne sont pas inclus. Le
périmètre devra être choisi et revu pour le namespace pilote avant toute activation.

Argo CD doit utiliser un compte de lecture dédié et une policy custom bornée. La fixture
`argocd-rbac-proposal.yaml` n'est pas le ConfigMap actif `argocd-rbac-cm`, ne mappe aucun compte
et ne contient aucun jeton : elle propose uniquement `applications,get` pour `apps/app-rhdh-poc` et
`projects,get` pour `apps`. Le rôle `role:readonly` intégré peut lire toutes les applications;
ne pas l'utiliser sans vérifier son périmètre et le `policy.default`. Le choix du compte, le
default role et un test négatif sur `sync`/`create` restent à qualifier avant toute liaison.
Le plugin Argo CD enregistre aussi une action `create-resources` : ne pas exposer ses actions par
`backend.actions.pluginSources`. `find-applications` et `get-application` sont les actions de
lecture. Topology consomme les entités Kubernetes et reste éteint jusqu'à qualification.

Après validation de l'identité et du périmètre, l'association des entités pourra employer
`backstage.io/kubernetes-id`, `backstage.io/kubernetes-namespace`,
`backstage.io/kubernetes-label-selector` ; `argocd/app-name`, `argocd/project-name`,
`argocd/app-namespace`, `argocd/app-selector`, `argocd/instance-name`.

Références amont : [configuration Kubernetes Backstage](https://backstage.io/docs/features/kubernetes/configuration/),
[authentification Kubernetes Backstage](https://backstage.io/docs/features/kubernetes/authentication/),
[RBAC Argo CD](https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/),
[backend Argo CD communautaire](https://github.com/backstage/community-plugins/blob/main/workspaces/argocd/plugins/argocd-backend/README.md).

## Recherche dans les pages TechDocs

RHDH 2.1 n'inclut pas le module `@backstage/plugin-search-backend-module-techdocs`. `values.yaml` l'ajoute
depuis `rhdh-plugin-export-overlays` (tag `bs_1.54.9__0.4.17`, digest `sha256:cf133fdd...`, Backstage
1.54.9). Il indexe les sites des entités annotées `backstage.io/techdocs-ref` toutes les 10 minutes,
rythme de la synchronisation git-sync ; une page publiée apparaît donc après 20 minutes environ au plus.
Un passage lit les fichiers `search_index.json` (environ 5 Mo au total pour les sites publiés le
2026-12-24). Effet mémoire attendu : pointe brève de quelques dizaines de Mio pendant un passage, pour une
limite de 2 Gio ; estimation, **NOT_PROVEN** avant mesure runtime. La limite ne change pas. Preuve
runtime : sonde S15 de `smoke.yaml`. Rollback : revert du commit.

## Ordre d'activation, rollback, budget, stockage

1. Vues opérationnelles : après la qualification de l’identité, choisir le namespace pilote,
   appliquer un Role/RoleBinding minimal et un compte Argo CD dédié, puis seulement activer
   Topology et les entités pilotes. Preuve RUNTIME requise ; activation **NOT_PROVEN**.
2. Scorecards : frontend, backend et module `filecheck` sont activés avec le seul contrôle `mise.lock`.
   Preuve : vérifier que les Components toolchain ont la métrique, que les autres restent unknown,
   et qu'aucune donnée runtime n'est extrapolée ; `just app-test rhdh-poc` reste la porte applicative.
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
