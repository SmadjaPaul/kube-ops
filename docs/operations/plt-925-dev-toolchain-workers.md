# PLT-925 — Workers sur dev-toolchain

Objective : les workers ARC (image `arc-ci-runner`) et les pods Optio utilisent les modules et le `mise.lock` de `SmadjaPaul/dev-toolchain` au SHA épinglé, comme le Mac.

Status : NOT_PROVEN. Niveau atteint : STATIC. Accès : résolu (dépôt public, `include` git sans identifiant).

## Blocage d'accès

`dev-toolchain` était privé ; Paul l'a rendu public le 2026-12-19 (option A). Constats avant le changement :

- Réglage d'accès Actions du dépôt : `none`. Le `GITHUB_TOKEN` du build d'`arc-ci-runner` ne peut pas le lire.
- Le dépôt est absent de la liste des dépôts Optio. Un pod n'a aucun identifiant pour `include = git::…`.

## Options (décision de Paul)

| | A. Dépôt public | B. GitHub App en lecture seule |
|---|---|---|
| Geste de Paul | Réglages du dépôt, visibilité publique | Ajouter `dev-toolchain` aux dépôts de l'App ; créer le secret et la variable d'App dans kube-ops ; ajouter le dépôt à Optio |
| Contenu exposé | Versions d'outils, aucun secret (`scripts/check.sh` le contrôle) | Aucun |
| Jeton à renouveler | Non | Non (jeton d'installation de 1 h, généré à chaque build) |
| Pods Optio | `include = git::https://…` sans identifiant | Identifiant à fournir au pod, non prouvé |
| Contrainte | Décision D-2026-12-18-02 dit « privé » : amendement à écrire dans `homelab-infra/docs/decisions.md` (merge de Paul seul) | Même amendement non nécessaire |

Recommandation : A.

## Contenu STATIC prêt

- `bin/mise` : retiré de cette PR (revue `factory-review` : repli sur un binaire du cache sans somme de contrôle, `bin/mise:23`). Il revient avec la PR de `.optio/setup.sh`, après décision sur ce point. Version à épingler : mise 2026.12.2 (le lock de dev-toolchain est au format 5, illisible par 2026.11.7).
- `images/arc-ci-runner/Dockerfile` : télécharge dev-toolchain au SHA `ac0f0d0e7150b1f3bf262335f88bc839701e03bc` (`DEV_TOOLCHAIN_SHA`), puis `mise install --locked` des modules `base kube iac python node ci security` dans le dossier partagé. Aucune version recopiée. La liste historique de `mise.toml` (multi-versions, pilotée par `drift.py`) reste le cache des dépôts non migrés ; elle se vide à mesure que chaque dépôt inclut les modules.
- dev-toolchain (PR #5 mergée) : module `ci` (terraform, yamllint, markdownlint-cli2, zizmor, kyverno, vale, prek, ruby).

## Limites connues (revue adverse du 2026-12-19, PASS conditionnel)

- Les liens `/usr/local/bin` de l'image viennent encore de `images/arc-ci-runner/mise.toml`. Les versions de dev-toolchain s'ajoutent dans le dossier partagé ; un dépôt qui inclut les modules (`include` au même SHA, `mise install --locked`) les trouve sans téléchargement. La taille de l'image grossit ; elle n'est pas encore mesurée.
- `check-pins.sh` et `drift.py` lisent `mise.toml` et `mise.lock` de l'image, pas ceux de dev-toolchain. Un suivi est à ouvrir : sans lui, une fausse alerte de dérive est possible.
- `DEV_TOOLCHAIN_SHA` n'est suivi par aucun Renovate : il change par PR manuelle.
- Le tarball codeload n'a pas de somme de contrôle : le SHA complet fixe le contenu, et le lock vérifie les téléchargements d'outils. Exceptions sans somme de plateforme : yamllint (pipx) et markdownlint-cli2 (npm).
- L'amendement de D-2026-12-18-02 (dépôt public) n'est pas écrit dans `homelab-infra/docs/decisions.md` : merge de Paul seul. Ne pas clore PLT-925 sans lui.

## Écarts de versions à trancher avant la bascule

kube-ops épingle kubectl 1.37.4, Python 3.15.3, yq 4.54.3, gh 2.106.x, shfmt 3.10 ; `dev-toolchain` donne kubectl 1.38.0, Python 3.12, yq 4.55.1, gh 2.108.0, shfmt 3.15.0. L'image ARC garde plusieurs versions par outil pour les cinq dépôts ; les modules n'en portent qu'une.

## Preuve attendue (RUNTIME)

1. Dans un job ARC ou un pod Optio : `bin/mise install --locked` avec un dossier de données vide, puis `mise ls --current` sans version recopiée.
2. Même version de Python sur le Mac et sur le worker.
