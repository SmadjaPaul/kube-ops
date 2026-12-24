#!/usr/bin/env bash
# PLT-624 : la CI de la PR (check `v1-contract`) joue `npm run check`, qui ne jouait pas
# `scripts/check-bash-tests.list` : les tests bash de la porte locale, dont ceux
# d'Optio, ne tournaient jamais en CI. La CI joue desormais la liste dediee
# `scripts/check-bash-tests-ci.list`.
#
# Ce test couvre le contrat de cette liste :
#   - la liste CI existe et declare les onze tests `tests/harness/optio-*-test.sh` ;
#   - la liste CI declare aussi les neuf tests de verification apres merge et de livraison
#     (PLT-631) : sans eux, la CI ne joue pas ces contrats et une porte verte ne les prouve pas ;
#   - la liste CI declare les treize contrats de sauvegarde, de stockage et de mise a l'echelle
#     (PLT-632) : sans eux, la CI ne joue pas ces contrats non plus ;
#   - la liste CI declare les sept tests des gardes d'acces des agents (PLT-633) : sans eux,
#     la CI ne joue pas ces gardes et une porte verte ne les prouve pas ;
#   - chaque entree de la liste CI existe dans le depot ;
#   - chaque entree de la liste CI est aussi declaree dans `scripts/check-bash-tests.list`
#     (une liste CI ne peut pas jouer un test que la porte locale ignore) ;
#   - `package.json` branche `--bash-list scripts/check-bash-tests-ci.list` sur `check` ;
#   - le controle `scripts/check-bash-tests-ci-contract.sh` refuse une entree absente de
#     la liste locale, refuse une entree inexistante et accepte une liste valide.
#
# Lecture seule, aucun acces cluster, aucun appel reseau. Autonome : mktemp,
# aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
contract="$repo_root/scripts/check-bash-tests-ci-contract.sh"
ci_list="$repo_root/scripts/check-bash-tests-ci.list"
local_list="$repo_root/scripts/check-bash-tests.list"
package="$repo_root/package.json"
test_file="$repo_root/tests/harness/check-bash-tests-ci-contract-test.sh"

fail() {
  echo "CHECK_BASH_TESTS_CI=FAIL $*" >&2
  exit 1
}

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/check-bash-tests-ci-contract-test.sh' "$local_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

[[ -f "$contract" ]] || fail "reason=missing_contract path=scripts/check-bash-tests-ci-contract.sh"
[[ -f "$ci_list" ]] || fail "reason=missing_ci_list path=scripts/check-bash-tests-ci.list"

# --- la liste CI declare les tests Optio --------------------------------------------
# La liste est explicite : un nouveau test Optio n'y entre que par decision.
optio_tests=(
  tests/harness/optio-clusterwide-exclusion-test.sh
  tests/harness/optio-dispatch-test.sh
  tests/harness/optio-dispatch-quota-test.sh
  tests/harness/optio-dispatch-verify-test.sh
  tests/harness/optio-dispatch-pi-test.sh
  tests/harness/optio-factory-report-test.sh
  tests/harness/optio-metrics-contract-test.sh
  tests/harness/optio-pi-image-test.sh
  tests/harness/optio-pi-prerequisites-test.sh
  tests/harness/optio-pi-release-test.sh
  tests/harness/optio-pr-gate-test.sh
  tests/harness/optio-pr-scope-check-test.sh
  tests/harness/optio-select-actions-test.sh
  tests/harness/optio-triage-test.sh
)
for entry in "${optio_tests[@]}"; do
  grep -qxF "$entry" "$ci_list" || fail "reason=not_in_ci_list entry=$entry"
done

# --- la liste CI declare les tests de verification apres merge et de livraison -----------
# PLT-631 : ces contrats n'etaient joues que par la porte locale (`mise run check`) : la CI
# pouvait etre verte sans jamais avoir joue la verification apres merge ni la livraison.
delivery_tests=(
  tests/harness/affected-tests-test.sh
  tests/harness/app-test-contract-test.sh
  tests/harness/post-merge-decision-test.sh
  tests/harness/post-merge-revert-test.sh
  tests/harness/post-merge-verify-test.sh
  tests/harness/velero-node-boot-wait-test.sh
  tests/harness/velero-skipped-volumes-alert-test.sh
  tests/harness/verify-delivery-test.sh
  tests/harness/verify-revision-test.sh
)
for entry in "${delivery_tests[@]}"; do
  grep -qxF "$entry" "$ci_list" || fail "reason=not_in_ci_list entry=$entry"
done

# --- la liste CI declare les contrats de sauvegarde, de stockage et de scale-to-zero -----
# PLT-632 : ces contrats n'etaient joues que par la porte locale (`mise run check`) : la CI
# pouvait etre verte sans les jouer. La liste CI les declare desormais.
backup_storage_scale_tests=(
  tests/harness/keda-backup-window-contract-test.sh
  tests/harness/mealie-stirling-pdf-keda-scale-to-zero-contract-test.sh
  tests/harness/opencode-keda-scale-to-zero-contract-test.sh
  tests/harness/immich-ml-keda-scale-to-zero-contract-test.sh
  tests/harness/longhorn-servicemonitor-contract-test.sh
  tests/harness/longhorn-tier-restore-runbook-test.sh
  tests/harness/fleet-mysql-backup-precheck-test.sh
  tests/harness/backup-audit-contract-test.sh
  tests/harness/agentgateway-cost-catalog-test.sh
  tests/harness/invoice-backup-test.sh
  tests/harness/restic-backup-contract-test.sh
  tests/harness/cnpg-cluster-allowlist-test.sh
  tests/harness/db-storage-tier-guard-test.sh
)
for entry in "${backup_storage_scale_tests[@]}"; do
  grep -qxF "$entry" "$ci_list" || fail "reason=not_in_ci_list entry=$entry"
done

# --- la liste CI declare les tests des gardes d'acces des agents -------------------------
# PLT-633 : les gardes d'acces des agents (lecture seule, ecritures bornees, session
# partagee, mode in-cluster, memoire, e2e, couverture de sauvegarde) n'etaient joues que
# par la porte locale (`mise run check`) : la CI pouvait etre verte sans jamais les jouer.
agent_guard_tests=(
  tests/agent-guard/kubectl-rw-exec-test.sh
  tests/agent-guard/investigation-read-path-test.sh
  tests/agent-guard/kubectl-ro-session-test.sh
  tests/agent-guard/kubectl-ro-in-cluster-test.sh
  tests/agent-guard/agent-memory-entry-test.sh
  tests/harness/agent-e2e-run-test.sh
  tests/harness/polyfin-backup-coverage-contract-test.sh
)
for entry in "${agent_guard_tests[@]}"; do
  grep -qxF "$entry" "$ci_list" || fail "reason=not_in_ci_list entry=$entry"
done

# --- chaque entree de la liste CI existe et est aussi dans la liste locale ----------
mapfile -t ci_entries < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$ci_list" | sed '/^$/d')
[[ "${#ci_entries[@]}" -gt 0 ]] || fail "reason=empty_ci_list file=scripts/check-bash-tests-ci.list"
for entry in "${ci_entries[@]}"; do
  [[ -f "$repo_root/$entry" ]] || fail "reason=entry_not_a_file entry=$entry"
  grep -qxF "$entry" "$local_list" || fail "reason=entry_not_in_local_list entry=$entry"
done

# --- `npm run check` joue la liste CI -----------------------------------------------
check_cmd="$(node -p "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).scripts.check" "$package")"
grep -q -- '--bash-list scripts/check-bash-tests-ci.list' <<<"$check_cmd" ||
  fail "reason=ci_list_not_used_by_check file=package.json"
grep -q 'check:bash-tests-ci-contract' <<<"$check_cmd" ||
  fail "reason=contract_not_used_by_check file=package.json"

# --- le controle refuse ce qu'il doit refuser ----------------------------------------
tmp="$(mktemp -d "${TMPDIR:-/tmp}/check-bash-tests-ci-contract.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

CONTRACT_RC=0
CONTRACT_OUT=""
run_contract() { # <liste-ci> [liste-locale] : lance le controle, stdout+stderr captures
  CONTRACT_RC=0
  CONTRACT_OUT="$("$contract" "$@" 2>&1)" || CONTRACT_RC=$?
}

# Une liste valide est acceptee.
printf '%s\n' tests/harness/optio-triage-test.sh >"$tmp/valid.list"
run_contract "$tmp/valid.list"
[[ "$CONTRACT_RC" -eq 0 ]] ||
  fail "reason=valid_list_refused rc=$CONTRACT_RC out=$(tr '\n' ' ' <<<"$CONTRACT_OUT")"

# Une entree inexistante est refusee.
printf '%s\n' tests/harness/does-not-exist-test.sh >"$tmp/missing-file.list"
run_contract "$tmp/missing-file.list"
[[ "$CONTRACT_RC" -ne 0 ]] || fail "reason=missing_file_accepted"
grep -q 'CHECK_BASH_TESTS_CI=FAIL' <<<"$CONTRACT_OUT" ||
  fail "reason=missing_file_not_reported out=$(tr '\n' ' ' <<<"$CONTRACT_OUT")"

# Une entree qui n'est pas dans la liste locale est refusee (le fichier existe).
printf '%s\n' scripts/optio/dispatch.sh >"$tmp/not-in-local.list"
run_contract "$tmp/not-in-local.list"
[[ "$CONTRACT_RC" -ne 0 ]] || fail "reason=entry_not_in_local_list_accepted"
grep -q 'CHECK_BASH_TESTS_CI=FAIL' <<<"$CONTRACT_OUT" ||
  fail "reason=not_in_local_not_reported out=$(tr '\n' ' ' <<<"$CONTRACT_OUT")"

# Meme refus avec une liste locale de fixture : la liste locale peut etre remplacee.
printf '%s\n' tests/harness/optio-triage-test.sh >"$tmp/local-fixture.list"
run_contract "$tmp/not-in-local.list" "$tmp/local-fixture.list"
[[ "$CONTRACT_RC" -ne 0 ]] || fail "reason=entry_not_in_fixture_local_list_accepted"

# Une liste locale de fixture qui declare l'entree : la liste est acceptee.
printf '%s\n' scripts/optio/dispatch.sh >>"$tmp/local-fixture.list"
run_contract "$tmp/not-in-local.list" "$tmp/local-fixture.list"
[[ "$CONTRACT_RC" -eq 0 ]] ||
  fail "reason=valid_fixture_refused rc=$CONTRACT_RC out=$(tr '\n' ' ' <<<"$CONTRACT_OUT")"

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$test_file" "$contract" || fail "reason=shellcheck_failed"
fi

echo "CHECK_BASH_TESTS_CI=PASS cases=11"
