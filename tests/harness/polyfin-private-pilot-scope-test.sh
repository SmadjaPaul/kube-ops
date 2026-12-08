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
expect_scope true $'k8s/applications/media/aiostreams/deployment.yaml\nk8s/infrastructure/cilium/policy.yaml\nimages/worker/Dockerfile'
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
expect_scope true ''

# An unreadable or empty pull-request diff fails closed to the application gate.
[[ "$(GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA=missing-base GITHUB_HEAD_SHA=missing-head bash "$selector")" == true ]] || fail 'unreadable diff did not fail closed'
[[ "$(GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA=HEAD GITHUB_HEAD_SHA=HEAD bash "$selector")" == true ]] || fail 'empty PR diff did not fail closed'

tmp_node_missing="$(mktemp -d /tmp/polyfin-scope-no-node.XXXXXX)"
tmp_node_failing="$(mktemp -d /tmp/polyfin-scope-failed-node.XXXXXX)"
tmp_package_git="$(mktemp -d /tmp/polyfin-scope-package.XXXXXX)"
trap 'rm -rf "$tmp_node_missing" "$tmp_node_failing" "$tmp_package_git"' EXIT
cat > "$tmp_node_failing/node" <<'SH'
#!/usr/bin/env sh
exit 42
SH
chmod +x "$tmp_node_failing/node"
for node_path in "$tmp_node_missing" "$tmp_node_failing"; do
  node_failure_scope="$(PATH="$node_path" POLYFIN_CHANGED_FILES=package.json GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA=base GITHUB_HEAD_SHA=head /bin/bash "$selector")"
  [[ "$node_failure_scope" == true ]] || fail "Node unavailable/failed but package manifest did not fail closed: $node_failure_scope"
  positive=$((positive + 1))
done

# Manifest comparison may skip only unrelated metadata-only edits. Package
# resolution, toolchain, pnpm and build/lifecycle changes all gate Polyfin.
git -C "$tmp_package_git" init -q
git -C "$tmp_package_git" config user.name 'Polyfin scope test'
git -C "$tmp_package_git" config user.email 'polyfin-scope-test@example.invalid'
cat > "$tmp_package_git/package.json" <<'JSON'
{"name":"scope-fixture","description":"before","dependencies":{"fixture":"1.0.0"},"scripts":{"build":"build:old"}}
JSON
git -C "$tmp_package_git" add package.json
git -C "$tmp_package_git" commit -qm base
package_base="$(git -C "$tmp_package_git" rev-parse HEAD)"

assert_package_scope() {
  local expected="$1" package_head actual
  package_head="$(git -C "$tmp_package_git" rev-parse HEAD)"
  actual="$(cd "$tmp_package_git" && unset POLYFIN_CHANGED_FILES && GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA="$package_base" GITHUB_HEAD_SHA="$package_head" /bin/bash "$selector")"
  [[ "$actual" == "$expected" ]] || fail "package manifest expected=$expected actual=$actual"
  if [[ "$expected" == true ]]; then positive=$((positive + 1)); else negative=$((negative + 1)); fi
}

set_package_field() {
  local field="$1" json_value="$2"
  python3 - "$tmp_package_git/package.json" "$field" "$json_value" <<'PY'
import json, sys

path, field, raw_value = sys.argv[1:]
manifest = json.load(open(path, encoding="utf-8"))
manifest[field] = json.loads(raw_value)
with open(path, "w", encoding="utf-8") as output:
    json.dump(manifest, output, separators=(",", ":"))
    output.write("\n")
PY
  git -C "$tmp_package_git" add package.json
  git -C "$tmp_package_git" commit -qm "change package $field"
}

set_package_field description '"after"'
assert_package_scope false
set_package_field name '"renamed-workspace-package"'
assert_package_scope true
set_package_field workspaces '["packages/*"]'
assert_package_scope true
set_package_field config '{"buildMode":"polyfin-sensitive"}'
assert_package_scope true
set_package_field overrides '{"fixture":"2.0.0"}'
assert_package_scope true
set_package_field resolutions '{"fixture":"3.0.0"}'
assert_package_scope true
set_package_field pnpm '{"overrides":{"fixture":"4.0.0"}}'
assert_package_scope true
set_package_field packageManager '"pnpm@10.17.1"'
assert_package_scope true
set_package_field engines '{"node":">=24"}'
assert_package_scope true
set_package_field scripts '{"build":"build:new","postinstall":"node install.js"}'
assert_package_scope true

# Main pushes are scoped by the event's before..sha diff. Missing/empty
# push diffs, schedules, manual and local invocations fail closed.
[[ "$(GITHUB_EVENT_NAME=push bash "$selector")" == true ]] || fail 'push without SHAs did not fail closed'
for event in schedule workflow_dispatch ''; do
  [[ "$(GITHUB_EVENT_NAME="$event" bash "$selector")" == true ]] || fail "event=$event did not run app gate"
done

# The old contract named a removed route file. Inspect the rendered resources
# so the private-route invariant fails closed when any HTTPRoute is included.
# A rename out of the protected Polyfin subtree must preserve the deleted
# source path in the selector input and continue to run the application gate.
tmp_git="$(mktemp -d /tmp/polyfin-scope-rename.XXXXXX)"
trap 'rm -rf "$tmp_node_missing" "$tmp_node_failing" "$tmp_package_git" "$tmp_git"' EXIT
git -C "$tmp_git" init -q
git -C "$tmp_git" config user.name 'Polyfin scope test'
git -C "$tmp_git" config user.email 'polyfin-scope-test@example.invalid'
mkdir -p "$tmp_git/k8s/applications/media/polyfin"
printf 'synthetic\n' > "$tmp_git/k8s/applications/media/polyfin/deployment.yaml"
git -C "$tmp_git" add .
git -C "$tmp_git" commit -qm base
rename_base="$(git -C "$tmp_git" rev-parse HEAD)"
mkdir -p "$tmp_git/docs"
mv "$tmp_git/k8s/applications/media/polyfin/deployment.yaml" "$tmp_git/docs/deployment.md"
git -C "$tmp_git" add -A
git -C "$tmp_git" commit -qm rename-out-of-polyfin
rename_head="$(git -C "$tmp_git" rev-parse HEAD)"
rename_scope="$(cd "$tmp_git" && GITHUB_EVENT_NAME=pull_request GITHUB_BASE_SHA="$rename_base" GITHUB_HEAD_SHA="$rename_head" bash "$selector")"
[[ "$rename_scope" == true ]] || fail "rename out of Polyfin was not gated: $rename_scope"
positive=$((positive + 1))
# The same selector must scope actual main push diffs, including mixed changes,
# and must fail closed when the push diff cannot be read or is empty.
push_scope() {
  local expected="$1" before="$2" after="$3" actual
  actual="$(cd "$tmp_git" && GITHUB_EVENT_NAME=push GITHUB_BASE_SHA="$before" GITHUB_HEAD_SHA="$after" bash "$selector")"
  [[ "$actual" == "$expected" ]] || fail "push expected=$expected actual=$actual before=$before after=$after"
  if [[ "$expected" == true ]]; then positive=$((positive + 1)); else negative=$((negative + 1)); fi
}
push_base="$rename_head"
printf 'unrelated\n' > "$tmp_git/docs/unrelated.md"
git -C "$tmp_git" add . && git -C "$tmp_git" commit -qm unrelated-push
push_unrelated="$(git -C "$tmp_git" rev-parse HEAD)"
push_scope false "$push_base" "$push_unrelated"
printf 'polyfin\n' > "$tmp_git/k8s/applications/media/polyfin/deployment.yaml"
git -C "$tmp_git" add . && git -C "$tmp_git" commit -qm polyfin-push
push_polyfin="$(git -C "$tmp_git" rev-parse HEAD)"
push_scope true "$push_unrelated" "$push_polyfin"
printf 'mixed\n' > "$tmp_git/docs/unrelated.md"
printf 'mixed\n' > "$tmp_git/k8s/applications/media/polyfin/deployment.yaml"
git -C "$tmp_git" add . && git -C "$tmp_git" commit -qm mixed-push
push_mixed="$(git -C "$tmp_git" rev-parse HEAD)"
push_scope true "$push_polyfin" "$push_mixed"
push_scope true missing-base "$push_mixed"
push_scope true "$push_mixed" "$push_mixed"

workflow="$repo_root/.github/workflows/v1-contract.yaml"
steps_json="$(yq -o=json '.jobs.validate.steps' "$workflow")" || fail 'cannot parse v1-contract steps'
python3 - "$steps_json" <<'PY' || fail 'workflow does not execute the conditional Polyfin contract'
import json, sys

steps = json.loads(sys.argv[1])
selector = [step for step in steps if step.get("id") == "polyfin-scope"]
validator = [step for step in steps if step.get("name") == "Validate dormant Polyfin private pilot"]
assert len(selector) == 1, "missing unique selector step"
selector_run = selector[0].get("run", "")
assert "scripts/select-polyfin-contract-scope.sh" in selector_run, "selector step does not run scope script"
selector_env = selector[0].get("env", {})
assert "github.event.before" in selector_env.get("GITHUB_BASE_SHA", ""), "push base SHA is not wired"
assert "github.sha" in selector_env.get("GITHUB_HEAD_SHA", ""), "push head SHA is not wired"
assert "set -euo pipefail" in selector_run, "scope step must fail closed on shell/selector errors"
assert 'scope="$(bash scripts/select-polyfin-contract-scope.sh)"' in selector_run, "scope output is not captured before writing GITHUB_OUTPUT"
assert 'echo "run=$scope" >> "$GITHUB_OUTPUT"' in selector_run, "scope output is not written after capture"
assert 'echo "run=$(bash scripts/select-polyfin-contract-scope.sh)"' not in selector_run, "inline command substitution can mask selector failure"
assert len(validator) == 1, "missing unique Polyfin validator step"
step = validator[0]
assert step.get("if") == "steps.polyfin-scope.outputs.run == 'true'", "validator step is not conditional on scope output"
run = step.get("run", "")
assert "kustomize build k8s/applications/media/polyfin" in run, "validator does not render Polyfin"
assert "kubeconform" in run, "validator does not validate rendered resources"
assert "POLYFIN_RENDERED_MANIFEST=/tmp/polyfin-rendered.yaml bash tests/harness/polyfin-private-pilot-contract-test.sh" in run, "validator does not run the admission test against rendered output"
PY

# The workflow's two-step capture must propagate a failing selector status
# rather than writing an empty scope output that skips the validator.
if bash -c 'set -euo pipefail; scope="$(bash -c "exit 17")"; echo "run=$scope"' >/dev/null 2>&1; then
  fail 'a failing selector was masked by the scope capture'
fi

# Keep the app-specific expiry signal explicit; this PR must not renew it.
expiry_workflow="$repo_root/.github/workflows/polyfin-private-pilot-expiry.yaml"
grep -Fq "cron: '0 8 * * *'" "$expiry_workflow" || fail 'expiry schedule was removed'
grep -Fq 'workflow_dispatch:' "$expiry_workflow" || fail 'manual expiry check was removed'
grep -Fq "jq -er '.approval.expiresAt'" "$expiry_workflow" || fail 'expiry source was removed'
# shellcheck disable=SC2016 # literal $mode in the workflow text
grep -Fq 'Polyfin pilot CVE acceptance (perimeter $mode) is expired' "$expiry_workflow" || fail 'expired admission alert was removed'
grep -Fq 'exit 1' "$expiry_workflow" || fail 'expired admission no longer fails the workflow'

# Exercise the validator with synthetic renders. This prevents a scope-only PR
# from silently weakening the route allowlist (internal tv.smadja.dev and
# media.smadja.dev, nothing else) or adding another exposure.
tmp_rendered="$(mktemp /tmp/polyfin-scope-route.XXXXXX)"
trap 'rm -rf "$tmp_node_missing" "$tmp_node_failing" "$tmp_package_git" "$tmp_git"; rm -f "$tmp_rendered"' EXIT
routes_yaml() {
  # $1 public-route hostnames, $2 public-route backends, $3 polyfin-media
  # parentRefs, $4 public-route parentRefs, $5 public-route rule filters.
  local default_tv_parents='{name: internal, namespace: gateway}'
  local tv_parents="${4:-$default_tv_parents}" tv_filters="${5:-}"
  printf '%s\n' \
    'apiVersion: gateway.networking.k8s.io/v1' 'kind: HTTPRoute' 'metadata: {name: aiostreams-family}' 'spec:' \
    "  parentRefs: [$tv_parents]" \
    "  hostnames: [$1]" "  rules: [{${tv_filters}backendRefs: [$2]}]" '---' \
    'apiVersion: gateway.networking.k8s.io/v1' 'kind: HTTPRoute' 'metadata: {name: polyfin-media}' 'spec:' \
    "  parentRefs: [$3]" '  hostnames: [media.smadja.dev]' '  rules: [{backendRefs: [{name: polyfin, port: 80}]}]'
}
good_routes="$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}' '{name: internal, namespace: gateway}')"
route_cases=0
expect_route_reject() {
  local label="$1" want="$2" body="$3" output
  printf '%s\n' "$body" > "$tmp_rendered"
  if output="$(POLYFIN_RENDERED_MANIFEST="$tmp_rendered" bash "$repo_root/tests/harness/polyfin-private-pilot-contract-test.sh" 2>&1)"; then
    fail "contract accepted $label"
  fi
  grep -Fq "$want" <<< "$output" || fail "contract did not fail specifically on $label: $output"
  route_cases=$((route_cases + 1))
}
# Positive control: the exact allowlist passes the route stage.
printf '%s\n' "$good_routes" > "$tmp_rendered"
POLYFIN_RENDERED_MANIFEST="$tmp_rendered" bash "$repo_root/tests/harness/polyfin-private-pilot-contract-test.sh" >/dev/null \
  || fail 'contract rejected the exact allowed routes'
expect_route_reject 'an unknown HTTPRoute' 'unexpected rendered HTTPRoutes' "$good_routes
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: synthetic-public-route}
spec: {parentRefs: [{name: external}], hostnames: [x.smadja.dev]}"
expect_route_reject 'an external parentRef on polyfin-media' 'polyfin-media|media.smadja.dev|/external,/internal|polyfin:80' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}' '{name: internal}, {name: external}')"
expect_route_reject 'an external parentRef on tv.smadja.dev' 'aiostreams-family|tv.smadja.dev|gateway/external,gateway/internal|polyfin:80' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}' '{name: internal, namespace: gateway}' '{name: external, namespace: gateway}, {name: internal, namespace: gateway}')"
expect_route_reject 'an extra hostname on the public route' 'aiostreams-family|tv.smadja.dev,admin.smadja.dev|' "$(routes_yaml 'tv.smadja.dev, admin.smadja.dev' '{name: polyfin, port: 80}' '{name: internal, namespace: gateway}')"
expect_route_reject 'another backend on the public route' 'aiostreams-family|tv.smadja.dev|gateway/internal|aiostreams:80,polyfin:80' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}, {name: aiostreams, port: 80}' '{name: internal, namespace: gateway}')"
expect_route_reject 'a parentRef in another namespace' 'aiostreams-family|tv.smadja.dev|evil/external,gateway/internal|polyfin:80' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}' '{name: internal, namespace: gateway}' '{name: external, namespace: evil}, {name: internal, namespace: gateway}')"
expect_route_reject 'a parentRef sectionName' 'aiostreams-family|tv.smadja.dev|gateway/external#https-other,gateway/internal|polyfin:80' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}' '{name: internal, namespace: gateway}' '{name: external, namespace: gateway, sectionName: https-other}, {name: internal, namespace: gateway}')"
expect_route_reject 'a cross-namespace backend' 'aiostreams-family|tv.smadja.dev|gateway/internal|other/polyfin:80' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, namespace: other, port: 80}' '{name: internal, namespace: gateway}')"
expect_route_reject 'a RequestMirror rule filter' 'RequestMirror filter on rendered HTTPRoute: aiostreams-family' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80}' '{name: internal, namespace: gateway}' '' 'filters: [{type: RequestMirror, requestMirror: {backendRef: {name: sink, port: 80}}}], ')"
expect_route_reject 'a RequestMirror backend filter' 'RequestMirror filter on rendered HTTPRoute: aiostreams-family' "$(routes_yaml 'tv.smadja.dev' '{name: polyfin, port: 80, filters: [{type: RequestMirror, requestMirror: {backendRef: {name: sink, port: 80}}}]}' '{name: internal, namespace: gateway}')"
expect_route_reject 'a missing public route' 'unexpected rendered HTTPRoutes' "${good_routes#*---}"
for kind in GRPCRoute TCPRoute TLSRoute UDPRoute; do
  expect_route_reject "a $kind" "forbidden exposure rendered: $kind/synthetic" "$good_routes
---
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: $kind
metadata: {name: synthetic}"
done
expect_route_reject 'an Ingress' 'forbidden exposure rendered: Ingress/synthetic' "$good_routes
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: synthetic}"
for type in LoadBalancer NodePort; do
  expect_route_reject "a $type Service" 'forbidden exposure rendered: Service/polyfin' "$good_routes
---
apiVersion: v1
kind: Service
metadata: {name: polyfin}
spec: {type: $type}"
done
expect_route_reject 'a Service with externalIPs' 'forbidden exposure rendered: Service/polyfin' "$good_routes
---
apiVersion: v1
kind: Service
metadata: {name: polyfin}
spec: {externalIPs: [192.0.2.10]}"

echo "POLYFIN_SCOPE_TEST=PASS positive=$positive negative=$negative fail_closed=5 events=4 route_rejects=$route_cases"
