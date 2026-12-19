# PLT-925 — Workers sur dev-toolchain

Objective : les workers ARC (image `arc-ci-runner`) et les pods Optio utilisent les modules et le `mise.lock` de `SmadjaPaul/dev-toolchain` au SHA épinglé, comme le Mac.

Status : NOT_PROVEN. Niveau atteint : STATIC.

## Blocage d'accès

`dev-toolchain` est privé. Constats du 2026-12-19 :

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

- `bin/mise` : script d'amorçage (`mise generate install-script`), mise 2026.11.7 (version de l'image ARC), somme de contrôle vérifiée par le script.
- dev-toolchain : module `ci` (terraform, yamllint, markdownlint-cli2, zizmor, kyverno, vale, prek, ruby).

## Écarts de versions à trancher avant la bascule

kube-ops épingle kubectl 1.37.4, Python 3.15.3, yq 4.54.3, gh 2.106.x, shfmt 3.10 ; `dev-toolchain` donne kubectl 1.38.0, Python 3.12, yq 4.55.1, gh 2.108.0, shfmt 3.15.0. L'image ARC garde plusieurs versions par outil pour les cinq dépôts ; les modules n'en portent qu'une.

## Preuve attendue (RUNTIME)

1. Dans un job ARC ou un pod Optio : `bin/mise install --locked` avec un dossier de données vide, puis `mise ls --current` sans version recopiée.
2. Même version de Python sur le Mac et sur le worker.
