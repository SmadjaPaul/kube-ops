#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
selector="$repo_root/scripts/select-polyfin-contract-scope.sh"
fail() { echo "POLYFIN_SCOPE_TEST=FAIL $*" >&2; exit 1; }

expect_scope() {
  local expected="$1" files="$2" actual
  actual="$(POLYFIN_CHANGED_FILES="$files" bash "$selector")"
  [[ "$actual" == "$expected" ]] || fail "expected=$expected actual=$actual files=$files"
}

expect_scope true 'k8s/applications/media/polyfin/deployment.yaml'
expect_scope true '.github/polyfin/private-pilot-admission.json'
expect_scope false 'tests/harness/polyfin-private-pilot-contract-test.sh'
expect_scope true 'tests/harness/polyfin-private-pilot-admission-test.sh'
expect_scope true 'scripts/polyfin-admission-check.sh'
expect_scope true '.github/workflows/polyfin-image-audit.yaml'
expect_scope true $'docs/change.md\nk8s/applications/media/polyfin/tv-http-route.yaml'
expect_scope true 'k8s/clusters/oracle-a1/media/kustomization.yaml'
expect_scope true 'k8s/infrastructure/cilium/policy.yaml'
expect_scope true 'k8s/applications/media/aiostreams/networkpolicy.yaml'
expect_scope true 'images/worker/Dockerfile'
expect_scope true 'package.json'
expect_scope true 'pnpm-lock.yaml'
expect_scope true 'k8s/applications/media/polyfin/deployment.yaml'$'\ndocs/change.md'
expect_scope true 'new-unclassified-area/admission-impact.yaml'

# Unrelated media applications, the global CI workflow and its scope unit test
# must not inherit the Polyfin-specific admission failure.
expect_scope true 'k8s/applications/media/aiostreams/deployment.yaml'
expect_scope false '.github/workflows/v1-contract.yaml'
expect_scope false 'tests/harness/polyfin-private-pilot-scope-test.sh'
expect_scope false 'scripts/check-bash-tests-ci.list'
expect_scope false 'scripts/check-bash-tests.list'
expect_scope false 'scripts/check-node-toolchain.mjs'
expect_scope false '.github/workflows/documentation-integrity.yaml'
expect_scope false '.github/workflows/v1-contract.yaml'
expect_scope false $'scripts/select-polyfin-contract-scope.sh\ntests/harness/polyfin-private-pilot-scope-test.sh\ntests/harness/polyfin-private-pilot-contract-test.sh\n.github/workflows/v1-contract.yaml'
expect_scope false 'docs/operations/polyfin.md'
expect_scope false 'k8s/applications/maison/ha-dashboard/deployment.yaml'

# An unreadable or empty pull-request diff fails closed to the application gate.
[[ "$(GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA=missing-base GITHUB_HEAD_SHA=missing-head bash "$selector")" == true ]] || fail 'unreadable diff did not fail closed'
[[ "$(GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA=HEAD GITHUB_HEAD_SHA=HEAD bash "$selector")" == true ]] || fail 'empty PR diff did not fail closed'

# Main, scheduled, manual, and local invocations retain the application gate.
for event in push schedule workflow_dispatch ''; do
  [[ "$(GITHUB_EVENT_NAME="$event" bash "$selector")" == true ]] || fail "event=$event did not run app gate"
done

# The old contract named a removed route file. Inspect the rendered resources
# so the private-route invariant fails closed when any HTTPRoute is included.
grep -Fq 'id: polyfin-scope' "$repo_root/.github/workflows/v1-contract.yaml" || fail 'workflow does not select Polyfin admission scope'
grep -Fq "if: steps.polyfin-scope.outputs.run == 'true'" "$repo_root/.github/workflows/v1-contract.yaml" || fail 'workflow does not gate Polyfin validation on selected scope'
grep -Fq 'POLYFIN_RENDERED_MANIFEST=/tmp/polyfin-rendered.yaml' "$repo_root/.github/workflows/v1-contract.yaml" || fail 'workflow does not pass its rendered manifest'
grep -Fq 'select(.kind == "HTTPRoute")' "$repo_root/tests/harness/polyfin-private-pilot-contract-test.sh" || fail 'contract does not inspect rendered HTTPRoutes'

echo 'POLYFIN_SCOPE_TEST=PASS positive=7 negative=5 fail_closed=2 events=4'
