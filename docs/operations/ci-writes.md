# Écritures CI, OOM et évictions des runners (PLT-935)

Fiche de capacité et runbook du volume d'écritures des runners CI et de leur
stabilité. La mesure vient de **Prometheus**, jamais d'une mesure physique de
l'hôte (PLT-885, ticket PLT-935) : pas de SMART, pas de compteur de disque lu
sur la machine, seulement les métriques du cluster.

## Les cinq workloads mesurés

Un workload est un scale set ARC, c'est-à-dire une Application
`k8s/optional/github-actions-arc-*` : son `releaseName` est le nom du scale set
et son namespace est celui des pods runner.

| Workload | Scale set ARC | Namespace |
| --- | --- | --- |
| `homelab-infra-ci` | `homelab-infra-ci-arc` | `arc-runners` |
| `website` | `website-ci-arc` | `arc-runners-website` |
| `agent-harness` | `agent-harness-ci-arc` | `arc-runners-agent-harness` |
| `kube-ops-pr` | `kube-ops-pr-ci-arc` | `arc-runners-kube-ops-pr` |
| `kube-ops` | `kube-ops-ci-arc` | `arc-runners-kube-ops` |

Le namespace `arc-runners` héberge aussi le scale set `homelab-iac-pilot-arc`
et le namespace `arc-runners-agent-harness` le scale set
`agent-harness-agents-arc` : aucun des deux n'est l'un des cinq workloads
mesurés. Le rapport les montre par namespace, il ne les attribue pas à un
workload : le total par namespace dépasse donc le total par workload, c'est
attendu.

## Les deux bases

| Base | Valeur | Rôle |
| --- | --- | --- |
| Référence | 134 Go/jour | **par CI** (chaque workload) : seuil de l'alerte `CIRunnerWritesAboveReference`, qui nomme la CI au-dessus |
| Plafond | 290 Go/jour | **pour le total** des cinq workloads : seuil de l'alerte `CIRunnerWritesAboveCeiling` |

1 Go = 10^9 octets. Les deux bases viennent de PLT-885 et sont reprises par
PLT-935 ; la valeur comparée à ces bases vient de Prometheus, pas de l'hôte.

**Métrique d'origine.** Les bases ont été relevées sur les volumes Longhorn
(`longhorn_volume_write_throughput`), le 2026-12-14 : 133,3 Go pour le namespace
`arc-runners` (homelab-infra-ci) et 290,0 Go pour website. Les alertes
`CIRunnerWritesAboveReference` et `CIRunnerWritesAboveCeiling` lisent donc cette
métrique. Jusqu'au 2026-12-22, les alertes les comparaient à la
couche conteneur (cAdvisor), qui ne rend qu'une fraction de ces octets : elles
étaient aveugles aux volumes.

**Couche conteneur.** Elle garde deux alertes distinctes aux mêmes valeurs et mêmes portées,
`CIRunnerContainerWritesAboveReference` et `CIRunnerContainerWritesAboveCeiling`. Ici
134 et 290 Go/jour sont des garde-fous, pas des bases mesurées : website n'a plus de
volume, un emballement n'apparaîtrait que dans cette couche.

**Par workload ou pour le total.** PLT-885 a relevé chaque base pour un seul
workload (134 : homelab-infra-ci, 290 : website avant le passage de ses dossiers en
RAM, kube-ops#2708). Les règles, le tableau et cette fiche les appliquent depuis leur
création (kube-ops#2794) au total des cinq workloads. Depuis PLT-935, chaque base a sa
portée :

- la référence vaut par CI, comme à son origine : une CI qui dérive seule sonne avec son
  nom (label `workload`), une journée chargée mais répartie ne sonne pas ;
- le plafond vaut pour le total : il voit plusieurs CI moyennes qui s'additionnent.

En contrepartie, un total entre 134 et 290 Go sans aucune CI au-dessus de 134 ne sonne
pas. Le tableau le montre.

## Où la mesure vit

| Élément | Emplacement |
| --- | --- |
| Tableau de bord | `CI Writes & Stability` (uid `ci-writes-stability`), dossier `40 — Software Factory`, ConfigMap `grafana-ci-writes-dashboard` |
| Règles Prometheus | `k8s/infrastructure/monitoring/prometheus-stack/ci-writes-rules.yaml` |
| Script de rapport | `scripts/ci-write-measurement.sh` |
| Contrats | `tests/harness/ci-writes-dashboard-test.sh`, `tests/harness/ci-write-measurement-test.sh`, `tests/harness/ci-writes-promtool-test.sh` (comportement des règles, joué par `v1-contract.yaml`) |

Ce document ne couvre pas le cache de providers OpenTofu des jobs
`homelab-infra` (volume `homelab-infra-ci-tf-plugin-cache`) : son alerte de
remplissage et sa procédure de purge sont dans
[ci-tf-plugin-cache.md](ci-tf-plugin-cache.md) (PLT-997).

Les six règles d'enregistrement lues par le tableau de bord :

| Série | Sens |
| --- | --- |
| `kubeops:ci_longhorn_writes_bytes:1d` | octets écrits sur les volumes Longhorn en 24 h, par workload ; **série comparée aux bases** |
| `kubeops:ci_longhorn_writes_bytes_namespace:1d` | même volume par namespace `arc-*`, tous scale sets compris |
| `kubeops:ci_container_writes_bytes:1d` | octets écrits par la couche conteneur (cAdvisor) en 24 h, par workload |
| `kubeops:ci_container_writes_bytes_namespace:1d` | même volume par namespace |
| `kubeops:ci_oom_kills:1d` | conteneurs runner OOMKilled par workload |
| `kubeops:ci_evictions:1d` | pods runner évincés par workload |

Une septième règle, `kubeops:ci_longhorn_write_bytes:rate`, est intermédiaire : le
débit par namespace et par scale set, relevé toutes les 30 s. Les fenêtres de 24 h
lisent ces quelques séries au lieu de centaines de PVC éphémères par jour.

Les séries `kubeops:ci_writes_bytes:1d` et `kubeops:ci_writes_bytes_namespace:1d`
n'existent plus : leur nom ne disait pas la couche. Elles s'appellent
`kubeops:ci_container_writes_bytes:1d` et `..._namespace:1d`.

Les sept alertes : `CIRunnerWritesAboveReference` (warning, 134 Go/jour par CI) et
`CIRunnerWritesAboveCeiling` (critical, 290 Go/jour au total) sur les volumes Longhorn,
`CIRunnerContainerWritesAboveReference` (warning, 134 Go/jour par CI) et
`CIRunnerContainerWritesAboveCeiling` (critical, 290 Go/jour au total) sur la couche conteneur, `CIRunnerWritesUnattributed`
(warning : plus de 1 Go en 24 h vient de pods ou de PVC dont le nom ne porte aucun
scale set connu, même si d'autres runners du workload restent attribués ; le label
`layer` dit dans quelle couche, les deux alertes de cette couche sous-estiment
alors le total), `CIRunnerOOMKilled`,
`CIRunnerEvicted`.

## Produire le rapport versionné

```bash
bash scripts/ci-write-measurement.sh --days 1 --cluster homelab \
  --sortie docs/operations/ci-writes-<date>.md
```

La lecture passe par `scripts/kubectl-ro.sh` (proxy de lecture Prometheus du
cluster, identité `agent-operator`) : c'est le seul chemin de lecture autorisé
pour un agent. Sans accès, le script sort en **2** et n'écrit aucun rapport :
aucune valeur n'est inventée. Un rapport versionné porte donc toujours des
valeurs réellement lues.

## Méthode

| Mesure | Source |
| --- | --- |
| Écritures Longhorn | somme sur 24 h de la jauge `longhorn_volume_write_throughput` (octets/s) relevée toutes les 30 s (le pas de collecte de Longhorn), multipliée par 30 ; un volume vu par deux longhorn-manager compte une fois |
| Couche conteneur | `increase(container_fs_writes_bytes_total{...}[1d])`, pseudo-conteneur `POD` exclu (les écritures du pod sont déjà celles de ses conteneurs) |
| Attribution par workload | le nom du pod runner porte le nom du scale set (`<scale-set>-...`), celui du PVC éphémère aussi (`<scale-set>-runner-<id>-<work\|tmp>`) |
| OOM | `max_over_time(kube_pod_container_status_terminated_reason{reason="OOMKilled"}[1d]) > 0`, compté par pod |
| Évictions | `max_over_time(kube_pod_status_reason{reason="Evicted"}[1d]) > 0`, compté par pod |

L'attribution par workload ne peut pas passer par les séries de
kube-state-metrics : un runner qui a terminé n'existe plus, ses écritures
restent pourtant dans l'historique cAdvisor. Le nom du pod, lui, reste dans
l'étiquette de la série.

### Pourquoi les deux couches ne sont pas additionnées

Rien ne prouve qu'elles ne comptent pas deux fois les mêmes octets : cAdvisor lit
les écritures du cgroup par périphérique, et le système de fichiers d'un volume
Longhorn est monté dans le même pod. Le 2026-12-14, website écrivait 134 Go côté
conteneur et 290 Go côté Longhorn ; kube-ops-pr n'a de valeur que côté Longhorn. Les
deux séries restent donc séparées.

### Pourquoi une somme d'échantillons

La source est une jauge : `increase` ne s'y applique pas. `avg_over_time(...) * 86400`
serait faux aussi, car un PVC de runner ne vit que quelques minutes et sa moyenne ne
porte pas sur 24 h.

## Limites connues

- OOM et évictions : kube-state-metrics est relevé toutes les 45 s. Un pod supprimé juste après
  son arrêt peut n'avoir aucun relevé : le compte est un minimum, zéro ne prouve pas l'absence d'OOM.
- Le volume Longhorn est une estimation : la jauge du moteur ne porte que sur la
  dernière seconde et elle est relevée toutes les 30 s. Une rafale entre deux relevés
  échappe ou est surestimée ; un pod de moins de 30 s peut n'avoir aucun relevé.
  Incertitude estimée : environ 30 Go sur 200 pour le 2026-12-21, avec les relevés
  toutes les 60 s de Grafana Cloud (racine de la somme des carrés des relevés x 60 s,
  relevés supposés indépendants) ; un relevé toutes les 30 s la réduit. Un
  dépassement d'une base de quelques Go n'est donc pas significatif. Ce sont des octets logiques, pas l'usure du
  disque. Un arrêt de Prometheus fait sous-estimer la fenêtre.
- Après la création de `kubeops:ci_longhorn_write_bytes:rate`, la fenêtre de 24 h se
  remplit en 24 h : les alertes et le tableau sous-estiment pendant ce temps. Le script
  lit la jauge brute et n'a pas cette limite.
- website et homelab-infra-ci n'ont plus de volume par job (dossiers en RAM) : leur
  absence de série Longhorn est normale. Le rapport
  affiche « sans volume (RAM) » et ne rend pas le total partiel pour autant.
- Le cache `homelab-infra-ci-tf-plugin-cache` est un PVC partagé, pas celui d'un
  runner : il compte dans son namespace, pas dans le workload, et ne déclenche pas
  l'alerte « non attribué ».
- `arc-runners-ha-config`, `arc-runners-atlas`, `arc-runners-devices` et `arc-runners-orilue` ne font pas partie des cinq workloads :
  le tableau les montre par namespace, les alertes ne les comptent pas.
- Une série absente sur la fenêtre (workload ou namespace) s'affiche « aucune
  série » : c'est une absence, pas un zéro mesuré. Un zéro est un zéro observé.
- L'attribution par workload repose sur la convention de nom du pod runner
  (`<scale-set>-...`). Le rapport vérifie que chaque workload tient dans son
  namespace : il annonce « attribution non établie » si un workload dépasse
  son propre namespace, ou si aucun workload n'est attribué alors que les
  namespaces écrivent (le nom du pod ne porte pas le scale set) ; les valeurs
  par namespace font alors foi. Une fenêtre sans aucune écriture s'annonce
  « aucune mesure ».
- Le total ne somme que les workloads qui ont une série. S'il manque un workload qui
  a un volume, il s'affiche « Total CI Longhorn partiel (k/n) » et un verdict « sous » une base est non
  conclusif ; sans aucune série, ni total ni verdict (« non mesuré »). Une réponse
  Prometheus en erreur, du cluster ou d'un fichier `--input`, sort en 3.
- Le rapport compare le plus gros workload à la référence, nomme tous ceux qui la
  dépassent, et compare le total au plafond.
- La fenêtre par défaut est 24 h, celle des bases de PLT-885. Avec `--days N`,
  les Go/jour affichés et comparés aux bases sont le volume de la fenêtre
  divisé par N ; le total de la fenêtre reste affiché à côté.
- Avec `--input`, le rapport annonce le fichier comme source et précise qu'il
  ne prouve rien au niveau RUNTIME : seule une lecture du cluster en fait foi.

## Preuve

| Niveau | Ce que ce niveau établit | Comment |
| --- | --- | --- |
| STATIC | les règles, le tableau de bord, le script et leurs contrats | `tests/harness/ci-writes-dashboard-test.sh`, `tests/harness/ci-write-measurement-test.sh`, `tests/harness/ci-writes-promtool-test.sh` |
| RECONCILED | Argo a appliqué les règles et le tableau de bord | `just verify-delivery homelab infra-monitoring-prometheus-stack` |
| RUNTIME | les valeurs réelles par workload | `bash scripts/ci-write-measurement.sh` (lecture Prometheus) |
| USER | — | sans objet : aucune action utilisateur dans ce ticket |

État à la livraison de la PR : STATIC seulement (tests ci-dessus). RECONCILED et RUNTIME
restent à produire après le merge, par les commandes du tableau ; ce document ne les
affirme pas.

La mesure d'écriture du 2026-11-12 (runners ARC, 391 Go/jour tous scale sets
confondus) reste la référence d'avant PLT-214 et PLT-417, qui ont déplacé les
écritures des runners vers la RAM et le tier bulk :
[compute-baseline-2026-11-12.md](compute-baseline-2026-11-12.md).

## Qualification de l'image `tools1-b929a0c`

Relevé du 2026-12-24, avant la promotion sur les dix scale sets (PLT-1074).

| Point | Image en service | Image promue |
| --- | --- | --- |
| Tag | `tools1-e2f3644` | `tools1-b929a0c` |
| Index | `sha256:b6b0f5d810b291ef1939a7084196e97cd8193280d85f1db12d4fe6931da5b401` | `sha256:c33583e43bdcb9e49049efbf4ab675a11a8a56aae96e9ce04f1853515f461878` |
| Révision de `main` | `e2f3644fecc98d96fa0ed4765fbebcd80667cc75` | `b929a0c954db0b5de574046398fee466acca5084` |
| Run `image-build.yaml` (push sur `main`) | 51464681524 | 51599449601 |

Publication : le journal du run 51599449601, `docker buildx imagetools inspect` et l'API du registre
donnent le même digest d'index. L'index contient `linux/amd64` et `linux/arm64`.

SBOM : sur chaque plateforme, 174 ajouts et aucun retrait, hors la ligne du digest de l'image.

Outils :

- `prek` 0.6.2 s'ajoute ; `/usr/local/bin/prek` suit `images/arc-ci-runner/mise.toml`. La version
  0.6.1 reste dans l'image par les modules `dev-toolchain` ;
- `semgrep` 1.190.0 et `osv-scanner` 2.8.1 s'ajoutent par le module `security`. Ils sont dans le
  dossier partagé de `mise`, sans lien dans `/usr/local/bin`.

Refaire la preuve : mêmes commandes que ci-dessous, avec les runs et le digest de ce tableau.

Niveau : CI. Un job réussi par scale set sur la nouvelle image reste à produire après la fusion.
Retour arrière : remettre le tag et le digest de l'image en service dans les dix fichiers et le contrat.

## Qualification de l'image `tools1-e2f3644`

Relevé du 2026-12-24, avant la promotion sur les dix scale sets.

| Point | Image en service | Image promue |
| --- | --- | --- |
| Tag | `tools1-27b431c` | `tools1-e2f3644` |
| Index | `sha256:e02f688fafc04e69158811f071d07d07dbfbf3dd4bc55bc2f7c30eeffe564d4d` | `sha256:b6b0f5d810b291ef1939a7084196e97cd8193280d85f1db12d4fe6931da5b401` |
| Révision de `main` | `27b431c72dc67ca114805bde64357197eef579df` | `e2f3644fecc98d96fa0ed4765fbebcd80667cc75` |
| Run `image-build.yaml` (push sur `main`) | 51203721524 | 51464681524 |

SBOM : aucun ajout, au digest de l'image près ; 153 retraits sur chaque plateforme.

Outils (`images/arc-ci-runner/mise.toml`) : `just` 1.60.0 s'ajoute à 1.59.0. Python 3.12.13,
`uv` 0.13.5 et `ripgrep` 14.1.1 sortent : aucun dépôt servi ne les épingle sur `main`.

Refaire la preuve : mêmes commandes que ci-dessous, avec les runs et le digest de ce tableau.

Niveau : CI. Un job réussi par scale set sur la nouvelle image reste à produire après la fusion.

## Qualification de l'image `tools1-27b431c`

Relevé du 2026-12-23, avant la promotion sur les dix scale sets, `incident-sentinel` compris.

| Point | Image en service | Image promue |
| --- | --- | --- |
| Tag | `tools1-8c92d83` | `tools1-27b431c` |
| Index | `sha256:cae8e21a222d67682c5d3d18e50adcc53d6bf84941244073cdf5e4241ca91c5f` | `sha256:e02f688fafc04e69158811f071d07d07dbfbf3dd4bc55bc2f7c30eeffe564d4d` |
| Révision de `main` | `8c92d834aa3f14a8df25169d3ffaa3119ca7d70d` | `27b431c72dc67ca114805bde64357197eef579df` |
| Run `image-build.yaml` (push sur `main`) | 51032308725 | 51203721524 |
| Signature | aucune | aucune |

Publication : le journal de chaque run montre la publication du digest de sa colonne.

Paquets : les SBOM Syft sont produits par ces runs depuis les digests publiés.

| Plateforme | Ajouts | Retraits |
| --- | --- | --- |
| amd64 | 90 | 358 |
| arm64 | 90 | 359 |

Les ajouts sont les mêmes sur les deux plateformes, au digest de l'image près :

- Python 3.14.11 ;
- `uv` et `uv-version` 0.14.0, `astral-ini` 0.0.2 ;
- les composants internes de `uv` : `uv-*` 0.0.110, et `uv-sigstore` 0.0.108.

Le SBOM ne liste pas tous les binaires : `mise` passe aussi de 2026.12.12 à 2026.12.14.

Effet sur `incident-sentinel` : la commande, les montages, les variables et les secrets du
runner ne changent pas. Seule l'image change, et c'est celle des neuf autres scale sets.

Refaire la preuve, pour chaque run et chaque plateforme (`amd64`, `arm64`) :

```bash
gh run view 51203721524 --repo SmadjaPaul/kube-ops --log | grep e02f688fafc0
gh run download 51203721524 --repo SmadjaPaul/kube-ops --name sbom-arc-ci-runner-amd64 --dir new
gh run download 51032308725 --repo SmadjaPaul/kube-ops --name sbom-arc-ci-runner-amd64 --dir old
for d in old new; do
  jq -r '.packages[] | "\(.name) \(.versionInfo)"' "$d/sbom.spdx.json" | sort -u >"$d.txt"
done
comm -13 old.txt new.txt
```

Niveau : CI. Un job réussi par scale set sur la nouvelle image reste à produire après la fusion.
