# arc-ci-runner

Image commune des scale sets ARC (`kube-ops-ci-arc`, `homelab-infra-ci-arc`,
`homelab-iac-pilot-arc`, `website-ci-arc`, `agent-harness-ci-arc`) :
`ghcr.io/actions/actions-runner` (digest épinglé) plus tous les outils de CI
préinstallés, pour qu'un job ne télécharge plus rien.

Multi-arch : `linux/amd64` (homelab) et `linux/arm64` (OKE A1,
`kube-ops-oke-arc`). Le digest publié est celui de l'index OCI ; chaque nœud
tire la variante de son arch. Le Dockerfile choisit le binaire mise et le
dossier du cache d'outils (`x64` ou `arm64`) selon `TARGETARCH`. `mise.lock`
porte `linux-x64` et `linux-arm64` pour chaque outil binaire. Le fichier
`platforms` liste les plateformes construites.

| Source | Contenu |
|---|---|
| `mise.toml` + `mise.lock` | Versions ARC communes et projections dépôt : Python 3.12/3.15, Node 22/24/26, ripgrep 14/16, Ruff, Talosctl, kubectl, Vale, shellcheck, shfmt, jq, yq, gh, gitleaks, tofu, terraform, tflint, terraform-docs, pre-commit, prek, yamllint, zizmor, helm, kustomize, kubeconform, kyverno, pnpm, just, uv, actionlint, conftest, ruby. Installés en `--locked` dans `/usr/local/share/mise/installs`. |
| `package.json` + `package-lock.json` | CLI `claude` (agent-harness : `claude plugin validate`). |
| `Dockerfile` | apt (libatomic1, xz-utils, Python de bootstrap), mise, liens dans `/usr/local/bin`, Node dans `/opt/hostedtoolcache`, Chromium de Playwright (website), `drift.py` et `verify-install.py` dans `/usr/local/share/arc-ci-runner/`. Les jobs qui exécutent du code du dépôt utilisent `mise exec` avec l'auto-install désactivé ; le build échoue si une entrée du lock n'a pas son répertoire versionné et son exécutable. |
| `platforms` | Plateformes construites par `image-build.yaml` (une par ligne). |

pnpm : la version fait foi dans chaque dépôt (`packageManager` de website, puis
son propre `mise.lock`). Le dépôt ne compte pas sur corepack, que Node 25+ ne
distribue plus. L'image porte une copie préchauffée, égale à `packageManager` de
website, parce que la CI de website la vérifie. Renovate ne monte pas pnpm ici.
Quand un dépôt change de version, `arc-ci-runner-drift` alerte ; `packageManager` compte,
sa version n'est jamais retirée.

Mises à jour : Renovate met à jour `mise.toml`/`mise.lock` (gestionnaire mise),
`package.json`, l'ARG `MISE_VERSION` et le digest de l'image amont. Playwright
(`env.PLAYWRIGHT_VERSION` de `mise.toml`) suit `scripts/visual/playwright-version.txt` du dépôt
website : à changer ensemble, à la main.

`mise.toml` part de celui de homelab-infra (mêmes versions que son `mise.lock`).
Si homelab-infra change une version avant le prochain build de l'image,
`mise install --locked` ne télécharge que l'outil modifié dans le HOME éphémère
du job ; reporter ensuite la version ici.

Contrôle de build : la dernière étape du Dockerfile lance les outils et vérifie
que `mise install --locked` ne télécharge rien (`MISE_OFFLINE=1`) depuis un HOME
vierge.

Publication : workflow `Build and Push Docker Images` (push sur main touchant
`images/`), vers `ghcr.io/smadjapaul/arc-ci-runner`. Chaque plateforme est
construite sur un runner natif (`ubuntu-latest` pour amd64, `ubuntu-24.04-arm`
pour arm64, sans QEMU) et poussée sous `<révision>-<arch>`. Un job assemble
ensuite l'index multi-arch et écrit son digest dans le résumé du run. Bascule
d'un scale set : `image: ghcr.io/smadjapaul/arc-ci-runner:<tag>@sha256:<digest
de l'index>` dans son `runner-application.yaml` (ou `values.yaml` sur OKE).

## Retour arrière

Quand : après une bascule, des jobs échouent à cause d'un outil absent ou cassé, ou les runners ne démarrent plus.

1. Trouver la PR de bascule : `git log --oneline -5 -- k8s/optional/github-actions-arc-homelab-infra/runner-application.yaml`.
   `git show <commit>` donne l'ancienne référence, sur les lignes `-` : `tools1-<commit>@sha256:<digest>`.
2. Vérifier que l'ancien digest existe encore :
   `docker buildx imagetools inspect ghcr.io/smadjapaul/arc-ci-runner@sha256:<ancien digest>`.
   S'il n'existe plus, s'arrêter : reconstruire l'image depuis l'ancien commit, puis l'épingler comme une bascule.
3. Dans un worktree, remettre l'ancienne référence, tag et digest ensemble, dans chaque `image:` qui porte la
   référence fautive (`git grep -l <digest fautif> -- k8s tests`), et dans `tests/harness/arc-gitops-contract-test.sh`.
   Si la PR de bascule ne contient rien d'autre, `git revert <commit>` suffit.
4. Lancer `bash tests/harness/arc-gitops-contract-test.sh`, ouvrir la PR, la fusionner sur CI verte. Argo CD applique
   l'ancienne image. Les runners déjà lancés finissent leur job avec l'image fautive.
5. Prouver : `Synced` au commit de retour, puis un job réel réussi sur chaque scale set touché.

Les workflows de PR de kube-ops `v1-contract`, `security-scan` et `workflow-integrity` tournent sur `ubuntu-latest` :
une image ARC cassée ne les bloque pas. Ne pas annuler le commit qui change `images/` à la place : cela
construit une nouvelle image, sans changer celle des runners. `arc-ci-runner-drift` peut alerter tant que
l'ancienne image n'a pas toutes les versions demandées.

## Suivi automatique des versions

- Source de vérité : les fichiers de version des dépôts (`.node-version`, `mise.toml`, `.config/mise/config.toml`, `.tool-versions`, versions fixées dans `.github/workflows/`, `scripts/agent-iac.sh`, `scripts/visual/playwright-version.txt`...) ; un outil déclaré à la racine remplace celui de `.config/mise` ; l'image en porte une copie dans `mise.toml`.
- Le manifeste `/etc/arc-ci-runner/tools.json` (sortie de `mise ls --installed --json`) liste les versions embarquées ; le label OCI `io.github.smadjapaul.arc-ci-runner.manifest` indique son chemin.
- Le workflow `arc-ci-runner-drift` (quotidien et au push sur ce dossier, script `drift.py`) compare ces fichiers à `mise.toml` et alerte avec un patch qui ajoute la version manquante, sans retirer celles encore utilisées. Un outil que l'image n'embarque dans aucune version est signalé (`ARC_DRIFT_HORS_IMAGE`) sans être ajouté. Un `terraform_version` avec `engine: opentofu` compte pour OpenTofu.
- Les jobs hébergés `ubuntu-latest` restent hors de cette preuve ARC : ils utilisent les actions, pins de dépendances et outils système déclarés par leur workflow, ou les versions du runner GitHub. Le contrat CI distingue ces exécutions des jobs ARC.
- La dérive locale signale dans `$GITHUB_STEP_SUMMARY` les exécutables absents ou d'une autre version. Un outil non encore déclaré par l'image est signalé comme dérive, puis le job de PR échoue en demandant son ajout explicite à `mise.toml` au lieu de l'ignorer.
- Dans un job sur un runner ARC : `python3 /usr/local/share/arc-ci-runner/drift.py --local .` écrit la dérive dans `$GITHUB_STEP_SUMMARY` (ne casse jamais le job). Le script est dans l'image, donc épinglé par son digest : aucun téléchargement.
- Hors image (runner hébergé) : télécharger `drift.py` à un SHA de commit précis, vérifier sa somme, puis l'exécuter. Ne jamais l'envoyer dans `python3 -` depuis `main`.

  ```bash
  rev=<SHA de commit de kube-ops>
  curl -fsSLo drift.py "https://raw.githubusercontent.com/SmadjaPaul/kube-ops/$rev/images/arc-ci-runner/drift.py"
  echo "<sha256 de drift.py à ce commit>  drift.py" | sha256sum -c -
  python3 drift.py --local .
  ```
- Les dépôts privés exigent le secret `ARC_DRIFT_TOKEN` (lecture de contenu) ; sans lui seuls les dépôts publics sont lus et rien n'est retiré.

### Publication de la dérive : alerte seule (PLT-705)

Décision de Paul (07/12) : aucune GitHub App de publication. Le workflow calcule le patch, le garde en artefact (14 jours) et échoue avec `ARC_DRIFT_UNPUBLISHED`. Un agent ouvre alors une PR contrôlée :

1. lire la cause dans le dépôt servi (une déclaration incohérente se corrige là-bas) ;
2. `gh run download <run> -n arc-ci-runner-drift-patch-<run>`, puis `git apply` dans un worktree ;
3. après le merge et le build, épingler le digest de l'index dans les `runner-application.yaml` concernés (seconde PR), puis vérifier un job réel.

Le job `publish` reste en mode artefact seul tant que l'environnement `arc-drift-publisher` est vide : ne pas le configurer.
