#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
selector="$repo_root/scripts/select-polyfin-contract-scope.sh"
fail() { echo "POLYFIN_SCOPE_TEST=FAIL $*" >&2; exit 1; }
positive=0
negative=0

expect_scope() {
  local expected="$1" files="$2" actual
  actual="$(POLYFIN_CHANGED_FILES="$files" bash "$selector")"
  [[ "$actual" == "$expected" ]] || fail "expected=$expected actual=$actual files=$files"
  if [[ "$expected" == true ]]; then
    positive=$((positive + 1))
  else
    negative=$((negative + 1))
  fi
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
workflow="$repo_root/.github/workflows/v1-contract.yaml"
steps_json="$(yq -o=json '.jobs.validate.steps' "$workflow")" || fail 'cannot parse v1-contract steps'
python3 - "$steps_json" <<'PY' || fail 'workflow does not execute the conditional Polyfin contract'
import json, sys

steps = json.loads(sys.argv[1])
selector = [step for step in steps if step.get("id") == "polyfin-scope"]
validator = [step for step in steps if step.get("name") == "Validate dormant Polyfin private pilot"]
assert len(selector) == 1, "missing unique selector step"
assert "scripts/select-polyfin-contract-scope.sh" in selector[0].get("run", ""), "selector step does not run scope script"
assert len(validator) == 1, "missing unique Polyfin validator step"
step = validator[0]
assert step.get("if") == "steps.polyfin-scope.outputs.run == 'true'", "validator step is not conditional on scope output"
run = step.get("run", "")
assert "kustomize build k8s/applications/media/polyfin" in run, "validator does not render Polyfin"
assert "kubeconform" in run, "validator does not validate rendered resources"
assert "POLYFIN_RENDERED_MANIFEST=/tmp/polyfin-rendered.yaml bash tests/harness/polyfin-private-pilot-contract-test.sh" in run, "validator does not run the admission test against rendered output"
PY

# Exercise the validator with a synthetic rendered HTTPRoute. This prevents a
# scope-only PR from silently weakening the route invariant while bypassing the
# expired application admission itself.
tmp_rendered="$(mktemp /tmp/polyfin-scope-route.XXXXXX)"
trap 'rm -f "$tmp_rendered"' EXIT
cat > "$tmp_rendered" <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: synthetic-public-route
YAML
if output="$(POLYFIN_RENDERED_MANIFEST="$tmp_rendered" bash "$repo_root/tests/harness/polyfin-private-pilot-contract-test.sh" 2>&1)"; then
  fail 'contract accepted a rendered HTTPRoute while admission says disabled'
fi
grep -Fq 'admission says route disabled but rendered HTTPRoute exists: synthetic-public-route' <<< "$output" || fail 'contract did not fail specifically on a rendered HTTPRoute'

echo "POLYFIN_SCOPE_TEST=PASS positive=$positive negative=$negative fail_closed=2 events=4"
