# Descripteur `argocd-app.yaml` : une Application Argo CD par app (PLT-394)

Statut : ApplicationSet `apps` et AppProject `apps` en place (etape 4). Domaine pilote `tools` migre (etape 5) : Application `app-it-tools` remplace `apps-tools`. Tous les domaines ont migre ; l'ApplicationSet `applications` (`apps-<domaine>`) a ete supprime (PLT-394). Le projet `applications` subsiste : il porte les runners ARC (`apps-arc-*`, `k8s/optional/github-actions-arc-*`, decision documentee) et `personal-sparkyfitness`.

## Contrat

Un fichier `k8s/applications/<domaine>/<app>/argocd-app.yaml` declare l'app. Il n'est **jamais** liste dans une kustomization (le nom `app.yaml` est pris : 6 apps y mettent leurs manifestes). L'ApplicationSet `apps` (`k8s/bootstrap/argocd-root/apps-applicationset.yaml`, git files generator, goTemplate `missingkey=error`) cree `app-<name>` dont la source est le dossier de l'app.

| Champ | Type | Defaut | Role |
|---|---|---|---|
| `name` | DNS-1123, 59 caracteres max | obligatoire, egal au dossier | Application `app-<name>` |
| `namespace` | DNS-1123 | obligatoire, doit etre rendu par l'app | `destination.namespace` |
| `project` | AppProject du root (hors `default`) | `apps` | projet Argo CD |
| `postMerge` | `revert` ou `notify` | `revert` | politique du post-merge (`notify` : etat, platform) |
| `preview` | booleen | `false` | opt-in aux previews par PR : `true` = les ApplicationSets `previews` et `previews-guardrails` peuvent generer `preview-pr<n>-<app>` (voir ci-dessous) |
| `extraPaths` | liste de chemins depuis la racine du depot | `[]` | chemins hors dossier de l'app qui declenchent un refresh (ex. `k8s/applications/media/shared`) ; annotation `manifest-generate-paths` = `.` + `/<chemin>` |

Exemple : `name: it-tools`, `namespace: it-tools`, puis optionnellement `postMerge`, `preview`, `extraPaths`.

Ajouter une app = creer son dossier et son `argocd-app.yaml` : aucun fichier partage n'est modifie. `project: apps` admet tout namespace sauf ceux d'infrastructure (destinations `!ns`, doc Argo CD « Projects »).

## Placer une app sur OKE (PLT-405, D-2026-11-21-01)

Chaque cluster a son Argo CD et son ApplicationSet `apps` sur le meme depot. Le fichier du descripteur choisit le cluster :

| Fichier | Cluster | ApplicationSet |
|---|---|---|
| `argocd-app.yaml` | homelab | `k8s/bootstrap/argocd-root/apps-applicationset.yaml` |
| `argocd-app.oracle-a1.yaml` | OKE | `k8s/clusters/oracle-a1/argocd-root/apps-applicationset.yaml` |

Le descripteur OKE a les memes champs, plus `cluster: oracle-a1` (obligatoire, egal au suffixe du fichier) et `disposableData` (optionnel, voir ci-dessous). Differences : `postMerge` ne vaut que `notify` (defaut ; pas de revert automatique sur OKE), `preview` est refuse (previews homelab seulement), `project` designe un AppProject de `k8s/clusters/oracle-a1/argocd-root` (defaut `apps`, qui admet tout namespace sauf `argocd`, `kube-*` et l'infrastructure d'OKE). L'Application s'appelle `app-<name>` dans l'Argo CD d'OKE, avec le label `kube-ops.dev/cluster: oracle-a1`.

```yaml
# k8s/applications/<domaine>/<app>/argocd-app.oracle-a1.yaml
name: it-tools
namespace: it-tools
cluster: oracle-a1
```

Regles controlees par `scripts/check-argo-app-descriptors.sh` :

- pas de donnees durables sur OKE (PLT-407) : un rendu avec PVC, `Cluster` CNPG ou StatefulSet a `volumeClaimTemplates` est refuse (rien tant qu'une restauration hors Oracle n'est pas prouvee, PLT-190). Exception : `disposableData: "<pourquoi la donnee est jetable et recreable>"` dans le descripteur OKE (raison non vide ; refusee si le rendu n'a aucun objet durable). Exemple : un SQLite de cache recree au demarrage. Seconde voie, pour une base nommee : `replicated-offsite` (plus bas) ;
- sur OKE (noeud unique), un `PodDisruptionBudget` qui interdit toute eviction (`minAvailable` >= 1 ou 100 %, `maxUnavailable` 0) est refuse : il bloquerait le drain d'une mise a jour du noeud ; utiliser `maxUnavailable: 1` ou pas de PDB (PLT-405) ;
- une app n'a qu'un cluster a la fois : les deux fichiers dans un meme dossier sont refuses. Basculer = supprimer l'un et ajouter l'autre dans la meme PR (le retrait du descripteur homelab ne supprime pas les ressources : `preserveResourcesOnDeletion`) ;
- le dossier de l'app est le meme pour les deux clusters : il doit donc etre valide sur OKE (arm64, pas de LoadBalancer, pas de `Gateway/external` du homelab) ;
- un suffixe inconnu (`argocd-app.<autre>.yaml`) est refuse.

Cilium est en chaining sur OKE (PLT-384) : une app OKE porte sa `CiliumNetworkPolicy` (ou `NetworkPolicy`) comme une app homelab. `scripts/policy-check.sh` (regle `repo-contract-cnp-per-namespace`) et `scripts/app-test.sh` (check `network`) n'exemptent plus les apps a descripteur `argocd-app.oracle-a1.yaml` (PLT-405). Images : `scripts/check-oke-images-arm64.sh` (CI `v1-contract`) exige que chaque image rendue par une app OKE ou un dossier `infrastructure` d'oracle-a1 soit un index multi-arch avec `linux/arm64` ; test : `tests/harness/oke-images-arm64-contract-test.sh`. Refus d'un pod privilegie : voir `k8s/clusters/oracle-a1/README.md` (test statique `tests/oke-baseline/vap-pod-hardening-test.sh`). Pas de CRD `ServiceMonitor` non plus : une app sans `/metrics` declare `exceptions.observability` dans `app-test.yaml`. Pilote : `k8s/applications/tools/whoami` (`traefik/whoami` epingle par digest, aucune route).

Verification apres merge (PLT-407) : `post-merge-affected.sh` sort `argo=app-<name> cluster=oracle-a1` ; `post-merge-verify.sh` appelle `verify-revision.sh` et `app-test` avec `--cluster oracle-a1` et ne decide jamais REVERT pour une app OKE (`NOTIFY`, raison `oke_notify_only_no_revert`). Le runner post-merge est dans le homelab (`KUBECTL_RO_IN_CLUSTER`, homelab seulement) : sur OKE la revision sort `NOT_PROVEN` depuis le workflow tant que ce runner n'atteint pas OKE ; la preuve se fait a la main : `just verify-delivery oracle-a1 <app>` (Grafana, accepte `<app>` ou `app-<app>`) ou `kubectl-ro.sh --cluster oracle-a1 get applications.argoproj.io app-<app> -n argocd`.

Bootstrap et baseline d'OKE : `k8s/clusters/oracle-a1/README.md`.

## Champ `preview` (previews par PR, PLT-394/395)

Les ApplicationSets `previews` et `previews-guardrails` (`k8s/bootstrap/argocd-root/`) croisent le generateur de PR (label `preview`, base `main`) avec un git files generator sur `k8s/applications/*/<app>/argocd-app.yaml`, ou `<app>` est le label `preview:<app>` de la PR (meme regex qu'avant), lu au SHA de tete de la PR. Un `selector` sur le generateur (`preview: "true"`) ne garde que les apps dont le descripteur declare `preview: true` ; champ absent ou `false` : aucune Application de preview, meme avec le label. Nom (`preview-pr<n>-<app>`), namespace (`pr-<n>-<app>`), patches et parent `Gateway/internal` ne dependent pas du descripteur : ni `namespace` ni `project` du descripteur ne sont utilises par les previews.

`preview: true` exige un Service `<app>-preview-service` (port 8080) dans le rendu : la route de preview y est redirigée (la référence vers l'interceptor KEDA d'un autre namespace est refusée). `preview: true` n'est valide que si l'app ne rend que des kinds admis par l'AppProject `previews` (hors `Namespace`, `ScaledObject`, `InterceptorRoute`, retires par l'ApplicationSet). Les secrets restent regis par Kyverno (aucun store de prod). Les apps sans descripteur (domaine non migre, aujourd'hui `media/polyfin`) n'ont plus de preview tant que leur domaine n'est pas migre.

## Durcissement Argo CD (PLT-586, lot B1 de PLT-394)

Trois regles, declarees dans Git pour les deux Argo CD du depot (homelab : `k8s/infrastructure/controllers/argocd/values.yaml`, OKE : `k8s/clusters/oracle-a1/bootstrap/values.yaml`) :

| Ou | Regle | Pourquoi |
|---|---|---|
| `argocd-cm` | `resource.customizations.health.argoproj.io_Application` (Lua) | Argo CD 3.x n'evalue plus la sante des Applications enfants : sans la regle, un App of Apps reste Healthy alors qu'une app est cassee, et les vagues de sync ne servent a rien. Regle identique sur les deux clusters (elle avait ete perdue a la reprise du bootstrap OKE, PLT-405) ; une Application auto-geree (le root se suit lui-meme) est Healthy sans attendre sa propre sante. |
| `argocd-cm` | `resource.customizations.ignoreDifferences.argoproj.io_Rollout` | Argo CD ne connait pas nativement le kind `argoproj.io/Rollout` : `creationTimestamp: null` dans le template de pods et le status ecrit par le controleur font toujours differer le diff, l'Application reste OutOfSync. |
| `AppProject` et `ApplicationSet` | annotation `argocd.argoproj.io/sync-options: Prune=false` | Ces objets portent les Applications de toutes les apps : le root ne doit jamais les elaguer. La protection est permanente ici, contrairement au `Prune=false` pose avant une migration puis retire apres. |

Le controle statique est `tests/harness/argo-health-prune-contract-test.sh` (declare dans `scripts/check-bash-tests.list`, joue par `mise run check`) : regle de sante et exclusions dans les deux `argocd-cm`, `Prune=false` sur chaque AppProject et ApplicationSet de `k8s/`. Le Lua est execute avec `lupa` quand la bibliotheque est installee, sinon le test le declare SKIP (jamais un PASS). La CI de la PR (`v1-contract`) ne joue pas ce test.

**Application : le merge ne suffit pas sur OKE.** Sur le homelab, les Applications `root` et `infra-controllers` appliquent ces regles apres le merge. Sur `oracle-a1`, `k8s/clusters/oracle-a1/bootstrap/` n'est synchronise par aucun Argo CD : la regle de sante, `ignoreDifferences` et l'annotation de `bootstrap-project.yaml` restent dans Git tant qu'un operateur n'a pas lance `scripts/oke-bootstrap.sh --kubeconfig <admin>`. Seul `argocd-root/infrastructure-project.yaml` s'applique au merge. Releve du 29/11/2026 (lecture seule) : l'`argocd-cm` d'`oracle-a1` n'a pas la regle de sante, et le chart en place est `argo-cd-10.3.3` alors que Git demande `10.18.2` : ce geste met donc aussi le chart a niveau. Lancer d'abord `--dry-run` et comparer le rendu.

## Controles CI

`scripts/check-argo-app-descriptors.sh` (valide aussi les descripteurs OKE ; test : `tests/harness/argo-app-descriptors-contract-test.sh`, branche dans `check:argo-app-descriptors`, `scripts/check-bash-tests.list` et le workflow `v1-contract`) :

- schema, `name` unique et egal au dossier, `namespace` present dans le rendu, namespaces rendus admis par le projet ;
- `extraPaths` existent ;
- `preview: true` : rendu limite aux kinds de la liste blanche de l'AppProject `previews` ;
- un domaine ne migre que **complet** (chaque sous-dossier a son descripteur) et l'union des rendus `kustomize build --enable-helm` des apps est identique au rendu du domaine, objet par objet `(kind, namespace, name)` sur contenu normalise : sinon une transformation de domaine (patch, labels, fichier de niveau domaine) serait perdue et l'ancienne Application `apps-<domaine>` elaguerait des objets ;
- le projet `apps` refuse chaque namespace d'infrastructure.

## Post-merge et migration d'un domaine

`scripts/post-merge-affected.sh` nomme l'Application Argo attendue d'une app : `app-<name>` si `k8s/applications/<domaine>/<app>/argocd-app.yaml` ou `argocd-app.oracle-a1.yaml` existe, sinon `apps-<domaine>`. `post-merge-verify.sh` et `verify-revision.sh` reprennent ce nom tel quel ; `scripts/lib/argo-app.sh` et `scripts/observe.sh` resolvent aussi `app-<name>`. Le skill `deploy-a-service` (section Files) decrit la creation d'une app ; `scripts/argo-orphan-inventory.sh` lit les descripteurs (`--list-applications`) pour connaitre les Applications `app-<name>`.

Migration d'un domaine, dans **un seul commit** : descripteurs de toutes les apps, retrait du domaine du generateur de `applications`, `scripts/affected-tests.conf` (une entree par app migree a la place du domaine), `scope.tsv` (colonne racine Argo). L'ancienne Application `apps-<domaine>` disparait sans cascade (`preserveResourcesOnDeletion`, pas de finalizer) ; `app-<name>` reprend les ressources : Argo CD identifie les objets par le tracking annotation (`argocd.argoproj.io/tracking-id`, `<application>:<group>/<kind>:<ns>/<name>`) et la reecrit au premier sync de la nouvelle Application, sans suppression ni recreation (ServerSideApply et `ApplyOutOfSyncOnly` : l'ecriture suit le premier sync).

## Retour arriere d'une app generee par l'ApplicationSet `apps` (PLT-589)

Portee : homelab. Git est la source : `selfHeal` ecrase tout changement fait a la main sur le cluster. Un retour arriere est donc une PR. Aucune etape ci-dessous ne supprime une Application, une ressource, un PVC ou un finalizer a la main.

L'ancienne forme ne revient pas avec un `git revert` de la PR de migration : l'ApplicationSet `applications` (`apps-<domaine>`) est supprime (PLT-394). Le retour a une Application par domaine n'a pas de procedure et n'a jamais ete essaye.

### Avant toute PR de retour

Relever l'etat, et garder la sortie pour la comparaison (`<app>`, `<ns>`) :

```bash
bash scripts/kubectl-ro.sh get applications.argoproj.io app-<app> -n argocd \
  -o jsonpath='{.status.sync.status}{" "}{.status.health.status}{" "}{.status.sync.revision}{" finalizers="}{.metadata.finalizers}{"\n"}'
bash scripts/kubectl-ro.sh get applicationsets.argoproj.io apps -n argocd \
  -o jsonpath='{.spec.syncPolicy}{"\n"}'
bash scripts/kubectl-ro.sh get deploy,statefulset,service,pvc,scaledobject,httproute -n <ns> \
  -o custom-columns=KIND:.kind,NAME:.metadata.name,UID:.metadata.uid
bash scripts/kubectl-ro.sh get clusters.postgresql.cnpg.io -n <ns> \
  -o custom-columns=KIND:.kind,NAME:.metadata.name,UID:.metadata.uid
bash scripts/kubectl-ro.sh get namespace <ns> -o jsonpath='{.metadata.uid}{"\n"}'
```

Arret si `app-<app>` porte un finalizer (`resources-finalizer.argocd.argoproj.io` : la suppression de l'Application supprimerait ses ressources), ou si l'ApplicationSet n'a plus `preserveResourcesOnDeletion: true`.

### Cas 1 : annuler un changement de l'app (cas normal)

1. `git revert <sha>` sur une branche `claude/`, PR, checks verts, merge.
2. Avant le merge, lire le diff du revert : `prune: true` est actif. Un revert qui retire un objet du rendu le **supprime** du cluster. Si cet objet porte des donnees (PVC, `Cluster` CNPG), arreter : poser d'abord `argocd.argoproj.io/sync-options: Prune=false,Delete=false` sur l'objet, dans une PR separee, et verifier l'annotation sur l'objet vivant.
3. Le revert ne restaure aucune donnee et n'annule aucune migration de base ou de volume.
4. Le revert automatique ([post-merge-verify.md](post-merge-verify.md)) ne s'applique qu'avec `postMerge: revert`, un deploiement casse, une app sans etat et un commit qui ne touche que des apps. Une app avec PVC ou CNPG sort en ESCALATE. Une PR de revert existe peut-etre deja : la chercher avant d'en ouvrir une (`claude/post-merge-revert-<sha12>`).

### Cas 2 : retirer l'app de l'ApplicationSet (retrait du descripteur)

A utiliser seulement pour que Argo cesse de gerer l'app. Ce n'est pas un retour a une version anterieure.

1. Dans une seule PR : supprimer `k8s/applications/<domaine>/<app>/argocd-app.yaml` **et** retirer `<app>` de `k8s/applications/<domaine>/kustomization.yaml`. Sans la seconde ligne, `check-argo-app-descriptors.sh` refuse la PR tant que le domaine garde un autre descripteur (objets rendus par le domaine mais par aucune app). Lancer `mise run check` : `scripts/affected-tests.conf`, `scope.tsv` ou l'inventaire peuvent aussi nommer `app-<app>`.
2. Effet attendu : l'ApplicationSet supprime l'Application `app-<app>`. `preserveResourcesOnDeletion: true` fait qu'elle est creee sans finalizer de ressources : les objets restent sur le cluster, avec leurs UID. Ils n'ont alors plus de proprietaire Git : plus de `selfHeal`, plus de mise a jour. Ne pas les supprimer.
3. Le workflow post-merge ne couvre pas ce cas : `post-merge-affected.sh` nomme `apps-<domaine>` pour un dossier sans descripteur, qui n'existe plus. Verifier a la main (section suivante).
4. Reprise : revert de la PR du point 1. L'ApplicationSet recree `app-<app>`, qui retrouve les objets par leur annotation `argocd.argoproj.io/tracking-id`. L'UID de l'Application change ; ceux des ressources ne doivent pas changer.

### Controle apres le merge

```bash
just verify-delivery homelab app-<app>   # signal Grafana ; ne prouve pas la revision
```

- Cas 1 et reprise du cas 2 : `app-<app>` `Synced`, `Healthy`, revision egale au commit merge (commande `get applications.argoproj.io` ci-dessus).
- Cas 2 : `app-<app>` est introuvable (`NotFound`) ; les pods restent `Ready`.
- Dans tous les cas, comparer les UID avec le releve : lignes identiques. Un UID different signifie une recreation ; un objet absent signifie une suppression. Arreter et prevenir Paul, sans autre merge sur l'app.

### Ce qui a ete essaye, ce qui ne l'a pas ete

Essaye en reel : drill `app-searxng` du 22/11/2026 (kube-ops#1810, revert automatique kube-ops#1822 ; releve dans PLT-394). Casse : `progressDeadlineSeconds: 300` et un `secretRef` vers un Secret absent.

| Instant (UTC) | Fait |
|---|---|
| 02:06 | merge du changement casse |
| 02:16 | `app-searxng` `Degraded` |
| 02:34 | `DECISION=REVERT` (le job a attendu un runner 18 min) |
| 02:42 | PR de revert mergee |
| 02:45 au plus tard | `Synced` et `Healthy` |

UID identiques avant et apres (Deployment, Service, HTTPRoute, ConfigMap, ExternalSecret, CiliumNetworkPolicy) ; l'ancien pod n'a pas redemarre.

Limites du drill : une seule app, sans PVC ni CNPG ; l'ancien pod servait toujours ; le revert n'ajoutait ni ne retirait aucun objet (aucun prune) ; le descripteur est reste en place ; aucune migration de domaine n'a ete annulee.

Preuve statique seulement (29/11/2026) : retrait du descripteur `it-tools` dans un worktree : `check-argo-app-descriptors.sh` echoue seul, passe avec la ligne retiree du domaine. Lecture seule du meme jour : `preserveResourcesOnDeletion: true` sur l'ApplicationSet `apps` et aucun finalizer sur les Applications `app-*`.

Non essaye : cas 2 sur le cluster (retrait puis reprise), revert d'une app avec etat, revert qui retire un objet, OKE (`argocd-app.oracle-a1.yaml`, `postMerge: notify`, sans revert automatique), retour a l'ApplicationSet `applications`.

## Cas du domaine `ai` (objets Argo hors du domaine)

Le domaine `ai` rendait aussi, via `k8s/optional/personal-ai-2026/{hindsight,librechat}`, des objets du namespace `argocd` (Applications `personal-hindsight`, `personal-librechat`, AppProject `personal-ai-pilot`) que le projet `apps` refuse (`!argocd`). Ils sont desormais geres par le `root` : fichiers `k8s/bootstrap/argocd-root/personal-*.yaml` (`git mv`, kustomize refuse les fichiers hors de son arbre), listes dans `kustomization.yaml` du root. Le reste de chaque dossier optional devient une app (`k8s/applications/ai/personal-hindsight`, `personal-librechat`, kustomization vers le dossier optional, `extraPaths`).

Consequence pour le controle d'equivalence : `k8s/applications/ai/kustomization.yaml` n'est plus suivi par Argo, c'est un agregat des 5 dossiers d'apps ; le controle (domaine == union des apps) reste donc valable mais ne voit plus les 3 objets Argo. La preuve que rien n'est perdu a ete faite a la migration : rendu de l'ancien domaine (52 objets) == union des rendus des 5 apps + 3 objets du root, objet par objet sur contenu normalise. L'annotation `Prune=false` posee avant la migration protege les objets vivants pendant le changement de proprietaire.

## Cas du domaine `platform` (dernier domaine migre, objets Argo et sources hors du domaine)

Le domaine `platform` a ete eclate en 10 apps (trois retirees depuis par PLT-478 : Factory Mastra ; les sept autres : `agent-operator-access`, `agentgateway`, `fleet`, `matrix`, `open-connector`, `rustical-pilot`, `sparkyfitness`). Il rendait aussi trois objets du namespace `argocd`, que le projet `apps` refuse (`!argocd`) : AppProject `hermes-tenants`, ApplicationSet `hermes-personal-tenants` (registre de tenants vide ; ces deux objets et leurs fichiers sont retires depuis le 2026-12-26, PLT-776) et Application `personal-sparkyfitness`. Ils sont geres par le `root` (`k8s/bootstrap/argocd-root/hermes-tenants-project.yaml`, `hermes-personal-tenants-applicationset.yaml`, `personal-sparkyfitness-application.yaml`, `git mv`, listes dans `kustomization.yaml` du root). `k8s/optional/hermes-personal/manage_tenants.py` ecrit desormais l'ApplicationSet directement dans le root.

- `fleet` et `sparkyfitness` (anciennement importes depuis `k8s/optional/*`) deviennent des apps dont la kustomization pointe vers le dossier optional (`extraPaths`) ; `rustical-pilot` declare `k8s/optional/rustical`.
- `agent-operator-access` ne rend aucun workload : uniquement des RoleBindings `agent-operator-workload` dans les namespaces de `scope.tsv` (descripteur `namespace: agentgateway`, `postMerge: revert`).
- Sources externes : le projet `apps` n'admet que le depot kube-ops. L'Application `personal-sparkyfitness` (chart Helm `CodeWithCJ/SparkyFitness`, projet `applications`) et le chart OCI `ess-helm` de `matrix` (via `helmCharts` de kustomize, pas une source Argo) ne sont pas des sources de l'Application `app-*` : l'app `sparkyfitness` ne rend que les manifestes kube-ops, le chart externe reste porte par l'Application enfant geree par le root.
- Aucun objet cluster-scoped hors `Namespace` (admis par le projet `apps`).
- Toutes les apps ont `preview: false` (etat, ou aucun workload) ; `postMerge: notify` sauf `agent-operator-access` (`revert`).
- `k8s/applications/platform` est retire du generateur de l'ApplicationSet `applications`, qui garde `k8s/applications/media` (il n'est donc pas vide). `apps-platform` disparait sans cascade.

Preuve d'equivalence faite a la migration : rendu de l'ancien domaine (180 objets, apres pose de `Prune=false`) == union des rendus des 10 apps (177 objets) + 3 objets du root, objet par objet sur contenu normalise, aucun objet rendu par deux apps. `Prune=false` a ete pose avant la migration (commit precedent) sur les objets Argo et les objets a etat.

## Cas du domaine `media` (migre en entier, Polyfin en dernier)

`media` est eclate en `aiostreams`, `bookorbit`, `immich`, `media-shared`, `qbittorrent-mam` et `polyfin` (tous `postMerge: notify`). Polyfin a migre en dernier : ses fichiers sont figes pendant les montees de version et l'admission CVE, donc `apps-media` a continue de le rendre seul jusque-la. `apps-media` pruning encore, tout objet qui change d'Application doit porter `Prune=false` **vivant** avant le changement (annotation posee par un patch kustomize transitoire, retiree par le commit de migration). Deux PR : proteger, synchroniser, verifier l'annotation sur les objets vivants, puis migrer.

- Polyfin : la route `polyfin-media`, l'ExternalSecret Nebula (`k8s/optional/polyfin-nebula`) et les deux patches (Deployment et CiliumNetworkPolicy `polyfin-pilot`) vivent maintenant dans `polyfin/kustomization.yaml`, rendu strictement identique (15 objets).
- `k8s/applications/media/kustomization.yaml` n'est plus suivi par Argo : agregat des six apps pour le controle d'equivalence. `apps-media` disparait sans cascade (`preserveResourcesOnDeletion`).
- L'ApplicationSet `applications` a ete supprime (PLT-394) : `preserveResourcesOnDeletion: true` et aucune Application generee, donc aucune cascade (UID des Deployments, StatefulSets, PVC et Clusters CNPG inchanges, relevee avant/apres). Le controle de partie « domaine partiel » du script `check-argo-app-descriptors.sh` a disparu avec lui.
- Le PVC orphelin `prowlarr-config` (Prowlarr retire) garde `Prune=false,Delete=false` et reste en place, sans propriétaire dans le rendu.

## Bloc `placement:` (PLT-760)

Propre a OKE : obligatoire dans `argocd-app.oracle-a1.yaml`, refuse dans `argocd-app.yaml` (homelab). Le socle OKE, sans
descripteur, est compte dans `capacity.yaml`. Aucun effet sur le deploiement : `scripts/check-argo-app-descriptors.sh` le lit seul.

```yaml
placement:
  class: public               # public | risk-isolated | always-on | ephemeral | data-heavy | local-only (refusee sur OKE)
  state: none                 # none | disposable | replicated-offsite | persistent
  exposure: public            # none | lan | public
  survivesHomelabOff: true
  arch: arm64                 # amd64 | arm64 | multi
  requests: {cpu: 20m, memory: 32Mi, pods: 1}
  dependsOn: []
  # restoreProof: docs/...    # replicated-offsite : restauration hors Oracle prouvee
  # restoreTrial: docs/...    # replicated-offsite, avant la preuve : procedure de l'essai
```

`requests` doit etre egal aux requests du rendu (somme des pods, CronJob compris) ; chaque conteneur doit en declarer.

Capacite des apps OKE : `allocatable - socle - reserve`, calculee depuis `k8s/clusters/oracle-a1/capacity.yaml`.
`scripts/oke-capacity.sh` verifie le socle contre le rendu et affiche la table. Aucun plafond saisi a la main.

- Perte du noeud : aucune reserve possible. Il n'y a qu'un noeud et le quota Always Free interdit d'en ajouter un ;
  il faudrait garder 100 % de l'allocatable. La perte arrete tout jusqu'au remplacement : rien de durable sans
  restauration prouvee hors Oracle.
- Mise a jour du noeud : remplacement sans surge (meme quota), donc coupure ; pas de reserve utile.
- Mise a jour des charges : un pod de plus (RollingUpdate), au moins le plus gros Deployment.
- Depassement mesure : memoire utilisee au-dessus des requests du socle.
- `socle.okeManaged.cpu` n'est pas mesure : relever les requests des pods kube-system et corriger la valeur.

### Base d'application sur OKE : `replicated-offsite` (PRD-231)

`replicated-offsite` leve le refus des objets durables pour une base CNPG **nommee** dans `oke_offsite_databases`
(`scripts/check-argo-app-descriptors.sh`), et pour elle seule. Ajouter un nom est une decision de Paul. Le rendu doit porter,
pour cette base : l'archivage WAL actif, un `ObjectStore` S3 avec retention, un `ScheduledBackup` actif, et aucun autre volume.

1. Essai : `restoreTrial: <procedure>`, avec `exposure: none`. Le rendu ne porte aucune route, et sa politique reseau n'admet que
   son namespace, `cnpg-system` et `monitoring`. Donnees d'essai seulement : l'archive a besoin d'une base en marche.
2. Preuve : la restauration hors Oracle reussit ; la procedure recoit la ligne
   `RESTORE_PROOF=PASS cluster=<namespace>/<cluster> date=<AAAA-MM-JJ>`.
3. Service : `restoreTrial` devient `restoreProof`, dans une PR relue. L'ouverture reseau et la route viennent apres.

Mutations : `tests/harness/oke-offsite-database-contract-test.sh`.
