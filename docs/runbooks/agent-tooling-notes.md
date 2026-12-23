# Notes d'outillage pour les agents (pièges connus)

## kubectl-ro.sh : le verbe d'abord

`bash scripts/kubectl-ro.sh get pods -n media` est correct. `kubectl-ro.sh -n media get pods` est refusé (code 64) avec un message explicite : seul `--cluster <nom>` peut précéder le verbe.

## policy-check --tests et PyYAML

`tests/policies/gen-tests.py` importe PyYAML. `bash scripts/policy-check.sh --tests` (et `mise run policy-check`) crée tout seul un venv épinglé (`pyyaml==6.0.2`) dans `${POLICY_VENV:-${TMPDIR:-/tmp}/kube-ops-policy-venv}` quand le python système n'a pas PyYAML. Le binaire `kyverno` reste requis (`POLICY_CHECK=BLOCKED missing_tool=kyverno` sinon).

## Tests qui importent PyYAML (poste sans module yaml)

Plusieurs tests de `mise run check` importent PyYAML, que le python de mise n'a pas. Après `./bin/mise install --locked`, `./bin/mise run setup` crée une fois le venv `~/.cache/kube-ops-venv` (PyYAML 6.0.3, comme la CI) et vérifie la présence de `sqlite3` et `rsync` ; `mise.toml` met ce venv en tête du PATH de chaque tâche, sans activation. Sans lui, `mise run check` s'arrête avec `CHECK=BLOCKED missing_python_module=yaml` (code 2). La CI installe PyYAML elle-même.

Sur macOS, garder `/sbin` dans le PATH (`sha256sum`).

## Dérive de main et merge

- Ne pas tester « ma branche est à jour avec main » par `git merge-base --is-ancestor origin/main HEAD` strict : main avance toutes les minutes avec ~12 agents. Rebaser avant le push, puis laisser `gh pr merge --squash --delete-branch` trancher (GitHub refuse si le merge est vraiment impossible).
- Ne pas lancer `gh pr update-branch` sur une PR dont `mergeStateStatus` est `CLEAN` : cela crée un commit de merge, relance toute la CI et fait perdre des minutes sans rien corriger. Ne l'utiliser que si la PR est `BEHIND` ou `DIRTY`, et préférer `git rebase origin/main` puis push.

## app-test-changed.sh : digest dans un replacements

Un digest `@sha256:` placé dans un bloc `replacements:` de `kustomization.yaml` n'est suivi par aucun manager Renovate. `scripts/app-test-changed.sh` échoue (`replacements_digest`) pour toute app touchée dont la kustomization en contient un. Le digest va dans `images:` ou dans le manifeste.

## Inscription d'un test de tests/harness/

Un test que la CI ne joue pas ne prouve rien sur une PR. `tests/harness/harness-test-registration-test.sh` refuse tout test bash de `tests/harness/`, de `tests/agent-guard/` ou de la liste locale que la CI n'appelle pas ; une simple mention ne compte pas. Pour inscrire un test bash : une ligne dans `scripts/check-bash-tests.list` (joué par `mise run check`) et la même dans `scripts/check-bash-tests-ci.list` (joué par la CI) ; pour un test `.mjs` : un sous-check npm dans `package.json` (joué par `npm run check` et `npm run check:local`). Une exception se déclare dans `scripts/check-bash-tests.exemptions.tsv` avec sa raison : une exception sans raison, ou devenue inutile parce que la CI joue désormais le test, est refusée.

## La porte se mesure : bilan consolidé et manifeste

`mise run check` (`npm run check:local`) et la CI (`npm run check`) jouent la même porte par `scripts/run-checks-parallel.mjs`. Depuis PLT-867, la porte publie sa propre mesure : `GATE_BILAN wall_ms=… sequential_ms=… checks=… ok=… failed=… cases=… cases_legacy=… cases_reported=… cases_unknown=… case_timings=… cases_inconsistent=…` (durée totale, nombre de sous-checks, nombre de cas exécutés), `GATE_SLOWEST_CASES …` (les cas les plus lents), `GATE_CASES_INCONSISTENT check=… cases=… case_timings=…` (compteur de cas mesurés qui ne vaut pas les durées publiées : la porte refuse la mesure et reste rouge) et un manifeste JSON (`::group::GATE_MANIFEST`, écrit sur disque quand `GATE_MANIFEST=<chemin>` est posé).

Un test publie son instrumentation sur sa sortie standard, avec `scripts/lib/gate-instrument.sh` : `gate_case_begin "<nom>"` ouvre un cas et le compte, `gate_case_end` publie sa durée, `gate_cases` publie le nombre de cas mesurés depuis son dernier appel. Les marqueurs sont `GATE_CASES=<n>` (nombre de cas) et `GATE_CASE <nom> <ms>` (durée d'un cas).

Le compteur de cas mesurés vient de la mesure, jamais d'un nombre écrit à la main, et il doit décrire exactement les durées publiées (chaque compteur suit ses durées et les compte depuis le précédent, une durée sans compteur est refusée, plusieurs compteurs s’additionnent) : sinon la porte signale `GATE_CASES_INCONSISTENT` et reste rouge. La convention historique `NOM=PASS cases=N` compte des assertions : elle est publiée à part (`cases_legacy`), jamais comparée aux durées et jamais sommée avec les cas mesurés. Un test qui ne publie rien reste jouable : ses cas sont comptés comme inconnus (`cases_unknown`).

## Où sont les ApplicationSets des previews

`k8s/bootstrap/argocd-root/`, pas `k8s/previews/` (qui ne contient que les guardrails). Voir `docs/runbooks/preview-environments.md`.
