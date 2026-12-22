# Optio : outils de contrôle dans le pod d'agent (PLT-535)

## Pourquoi

Le 26/11, le pod d'agent n'avait ni `shellcheck`, ni `helm`, ni `kubectl`, ni le module Python `yaml`, ni
`jq` à la version du dépôt : les contrôles du dépôt échouaient et une tâche s'est bloquée. Optio 0.26.4
exécute `.optio/setup.sh` à la préparation du pod d'agent, avant tout agent ; ce script installe les
outils de contrôle, et `scripts/optio/preflight.sh` dit ensuite ce que le pod peut faire.

Exploitation générale : [optio.md](optio.md) — règles de revue : [optio-review.md](optio-review.md).

## Le contrat d'outils

Depuis PLT-925, la source unique des outils est le dépôt public `SmadjaPaul/dev-toolchain`, au SHA complet
écrit dans `.optio/setup.sh` (`DEV_TOOLCHAIN_SHA`, modules `base kube python node ci`). Le script télécharge
ce SHA, puis lance `mise install --locked` : le `mise.lock` du SHA donne URL et somme sha256 de chaque outil,
par plateforme (`linux-x64`, `linux-arm64`). Aucune version n'est recopiée dans `.optio/setup.sh`. mise
lui-même vient de la release officielle (version et sommes de contrôle écrites dans le script) ; un binaire
dont la somme diffère est refusé (`SETUP_SUMMARY=BLOCKED reason=mise_checksum_mismatch`), sans repli sur un
binaire non vérifié. Changer de version d'outil = changer le SHA, par PR.

Limites connues (revue adverse, PLT-925) : le tarball codeload de dev-toolchain n'a pas de somme propre, le SHA de
commit complet fixe son contenu et `mise.lock` protège chaque outil ; `scripts/optio/preflight.sh` lit encore le
`mise.toml` et le `mise.lock` du dépôt, pas ceux de dev-toolchain (suivi à ouvrir). `mise install` et `pip` sont
bornés par le budget restant (`timeout`) : au-delà, `SETUP_WARN reason=mise_install_timeout`, les outils déjà
installés sont liés et les autres signalés ABSENT.

## Ce que fait `.optio/setup.sh`

- **Sans privilège** : tout est écrit dans `$HOME/.local/bin`, déjà en tête du PATH des execs de tâche
  d'Optio et de l'image agent. Aucun `sudo`, aucun paquet système, aucune écriture dans le dépôt.
- **Versions exactes et sommes de contrôle** : la somme `mise.lock` est vérifiée avant installation ; un
  artefact qui ne correspond pas est jeté, rien n'est installé.
- **Idempotent** : un outil déjà à la bonne version n'est pas réinstallé. Une seconde exécution dure
  moins d'une seconde.
- **Budget de 4 minutes** (240 s, la tâche en impose 5) : passé ce délai, les outils restants sont
  signalés ABSENT, pas installés. Chaque téléchargement est plafonné par le temps restant : l'ajout de
  `helm` et `kubectl` ne change pas ce budget.
- **Code de retour toujours nul** : `scripts/repo-init.sh` de l'API Optio est en `set -e` et exécute ce
  script ; un code non nul empêcherait le pod de démarrer. Une installation impossible est signalée,
  jamais fatale.
- **Une ligne par outil** : `SETUP_TOOL=OK tool=<nom> version=<voulue> state=<installed|already_present>`
  ou `SETUP_TOOL=ABSENT tool=<nom> version=<voulue> reason=<raison>`, puis une ligne `SETUP_SUMMARY=...`.

Les hôtes autorisés sont ceux déjà autorisés aux pods d'agents par la CiliumNetworkPolicy `optio-agents`
(`k8s/applications/platform/optio/networkpolicy.yaml`) : `github.com`, `objects.githubusercontent.com`,
`pypi.org`, `files.pythonhosted.org`, `registry.npmjs.org`, plus `get.helm.sh`, `dl.k8s.io` et `nodejs.org`
depuis PLT-655 — les hôtes officiels de `helm`, `kubectl` et `node`, joignables depuis que la règle réseau des
pods ouvre le 443 public (PLT-541). **Aucune règle réseau n'est modifiée** : un outil dont l'artefact vient
d'un autre hôte est signalé ABSENT, pas installé.

## Liste des outils

| Outil | Version | Hôte de l'artefact | État |
|---|---|---|---|
| `jq` | 1.8.2 | github.com | installé |
| `yq` | 4.54.3 | github.com | installé |
| `just` | 1.59.0 | github.com | installé |
| `kustomize` | 5.8.3 | github.com | installé |
| `shellcheck` | 0.11.0 | github.com | installé |
| `python` | 3.12.13 | github.com | installé (site-packages) |
| `kubeconform` | 0.8.0 | github.com | installé |
| `ripgrep` | 14.1.1 | github.com | installé (binaire `rg`) |
| `prek` | 0.5.11 | github.com | installé |
| `vale` | 3.28.1 | github.com | installé |
| `gitleaks` | 8.30.1 | github.com | installé par la recette (PLT-596 ; non vérifié dans un pod) |
| `kyverno` | 1.20.0 | github.com | installé |
| `pyyaml` | 6.0.2 | pypi.org, files.pythonhosted.org | installé (module du python épinglé) |
| `node` | 26.15.1 | nodejs.org | installé s'il est absent (l'image du pod l'embarque déjà) |
| `helm` | 4.3.2 | get.helm.sh | installé |
| `kubectl` | 1.37.2 | dl.k8s.io | installé |

`gitleaks` sert au hook pre-commit et à `mise run check` : `scripts/gitleaks-scan.sh` scanne l'index Git avec
`.gitleaks.toml` et échoue si le binaire manque. La CI hébergée ne l'exécute pas encore (PLT-583).

## Ce que PLT-655 change

Depuis PLT-541 (26/11/2026), les pods d'agents joignent les adresses publiques en 80 et 443 : les hôtes
`get.helm.sh` et `dl.k8s.io` ne sont plus refusés par le réseau. PLT-655 branche ces hôtes sur
`.optio/setup.sh` et sur le contrôle préalable : `helm`, `kubectl` et `node` s'installent maintenant comme
les autres outils, à la version de `mise.toml` et avec la somme de contrôle de `mise.lock`.

- **`helm`** (`get.helm.sh`) : 32 racines Kustomize utilisent `helmCharts`, donc `kustomize build
  --enable-helm` — le rendu du dépôt — peut aboutir dans le pod. Le binaire est installé par le setup ; si
  le téléchargement échoue, l'outil est signalé ABSENT et le rendu échoue sur une cause nommée, pas sur une
  absence silencieuse.
- **`kubectl`** (`dl.k8s.io`) : le binaire est installé, mais le pod n'a ni CLI Doppler ni jeton d'accès
  cluster ; la lecture du cluster passe par `scripts/kubectl-ro.sh`, qui n'a pas de source utilisable dans le
  pod. Les contrôles du pod sont statiques (Git), comme le veut le modèle de l'agent.
- **`node`** (`nodejs.org`) : l'image de l'agent embarque déjà node à la version de `.nvmrc` (26.14.0) ;
  le script ne le retélécharge pas dans ce cas.

Une version déjà présente qui n'est pas celle de `mise.toml` est remplacée : le script installe la version
épinglée, pas celle de l'image.

## Contrôle préalable

```bash
bash scripts/optio/preflight.sh
```

Le script lit le même contrat (`mise.toml` pour les versions, `mise.lock` pour les hôtes) et affiche la
version réellement trouvée pour chaque outil :

```
PREFLIGHT=OK tool=jq version=1.8.2 expected=1.8.2 path=$HOME/.local/bin/jq
PREFLIGHT=OK tool=helm version=4.3.2 expected=4.3.2 path=$HOME/.local/bin/helm
PREFLIGHT=MISSING tool=shellcheck expected=0.11.0 reason=not_installed
PREFLIGHT=PASS required=6 checked=15 missing=0 mismatch=0 absent=0
```

- `OK` : l'outil est là, à la version voulue.
- `MISMATCH` : l'outil est là, mais à une autre version ; signalé, sans faire échouer le contrôle.
- `ABSENT` : le pod ne peut pas télécharger cet outil (hôte non autorisé) ; signalé, sans faire échouer
  le contrôle.
- `MISSING` : l'outil aurait pu être installé et ne l'est pas.

Code de retour : **1** si un outil requis manque — `jq`, `yq`, `kustomize`, `shellcheck`, `just` et le
module Python `yaml` — (la ligne `PREFLIGHT=FAIL` nomme les coupables), **0** sinon, **2** si le contrat
d'outils du dépôt est illisible.

## Notes d'exploitation

- `$HOME/.local/bin` doit être en tête du PATH : c'est le cas dans l'image agent et dans les execs de
  tâche d'Optio. Le script ne modifie aucun fichier de profil.
- PyYAML est installé dans le site-packages du python épinglé, pas dans le site utilisateur : les
  contrôles du dépôt lisent le module avec `python3 -I` (mode isolé), qui ignore le site utilisateur.
  `scripts/policy-check.sh --tests` n'a donc plus besoin de créer son venv épinglé.
- Le pod d'agent n'a pas d'accès au cluster : `scripts/kubectl-ro.sh` y reste inutilisable, faute de
  source de kubeconfig.

## Retour arrière

Revert de la PR : les pods suivants ne réinstallent plus rien. Les outils déjà installés restent dans le
PVC `/home/agent` ; pour revenir à l'état initial, supprimer les binaires installés dans
`$HOME/.local/bin` (et `$HOME/.local/python`).
