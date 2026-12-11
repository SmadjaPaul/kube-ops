# Notes d'outillage pour les agents (pièges connus)

## kubectl-ro.sh : le verbe d'abord

`bash scripts/kubectl-ro.sh get pods -n media` est correct. `kubectl-ro.sh -n media get pods` est refusé (code 64) avec un message explicite : seul `--cluster <nom>` peut précéder le verbe.

## policy-check --tests et PyYAML

`tests/policies/gen-tests.py` importe PyYAML. `bash scripts/policy-check.sh --tests` (et `just policy-check`) crée tout seul un venv épinglé (`pyyaml==6.0.2`) dans `${POLICY_VENV:-${TMPDIR:-/tmp}/kube-ops-policy-venv}` quand le python système n'a pas PyYAML. Le binaire `kyverno` reste requis (`POLICY_CHECK=BLOCKED missing_tool=kyverno` sinon).

## Tests qui importent PyYAML (poste sans module yaml)

Plusieurs tests de `just check` importent PyYAML, que le python de mise n'a pas. `just check` s'arrête alors tout de suite avec `CHECK=BLOCKED missing_python_module=yaml` (code 2). La CI installe PyYAML elle-même. Sur le poste, créer le venv une fois, puis l'activer (après mise) avant `just check` :

```bash
python3 -m venv ~/.cache/kube-ops-venv && ~/.cache/kube-ops-venv/bin/pip install PyYAML==6.0.3
source ~/.cache/kube-ops-venv/bin/activate
```

Sur macOS, garder `/sbin` dans le PATH (`sha256sum`).

## Dérive de main et merge

- Ne pas tester « ma branche est à jour avec main » par `git merge-base --is-ancestor origin/main HEAD` strict : main avance toutes les minutes avec ~12 agents. Rebaser avant le push, puis laisser `gh pr merge --squash --delete-branch` trancher (GitHub refuse si le merge est vraiment impossible).
- Ne pas lancer `gh pr update-branch` sur une PR dont `mergeStateStatus` est `CLEAN` : cela crée un commit de merge, relance toute la CI et fait perdre des minutes sans rien corriger. Ne l'utiliser que si la PR est `BEHIND` ou `DIRTY`, et préférer `git rebase origin/main` puis push.

## app-test-changed.sh : digest dans un replacements

Un digest `@sha256:` placé dans un bloc `replacements:` de `kustomization.yaml` n'est suivi par aucun manager Renovate. `scripts/app-test-changed.sh` échoue (`replacements_digest`) pour toute app touchée dont la kustomization en contient un. Le digest va dans `images:` ou dans le manifeste.

## Inscription d'un test de tests/harness/

Un test que rien n'appelle n'est jamais joué : il ne prouve rien. `tests/harness/harness-test-registration-test.sh` refuse tout `tests/harness/*-test.sh` qui n'est inscrit ni dans `scripts/check-bash-tests.list`, ni dans `package.json`, ni dans un script du dépôt, ni dans un workflow de la CI. Pour inscrire un test bash : une ligne dans `scripts/check-bash-tests.list` (joué par `just check`) ; pour un test `.mjs` : un sous-check npm dans `package.json` (joué par `npm run check` et `npm run check:local`). Une exception se déclare dans `scripts/check-bash-tests.exemptions.tsv` avec sa raison : une exception sans raison, ou devenue inutile parce que le test est désormais inscrit, est refusée.

## Où sont les ApplicationSets des previews

`k8s/bootstrap/argocd-root/`, pas `k8s/previews/` (qui ne contient que les guardrails). Voir `docs/runbooks/preview-environments.md`.
