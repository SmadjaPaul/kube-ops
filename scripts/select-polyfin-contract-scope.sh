#!/usr/bin/env bash
set -euo pipefail

# The Polyfin risk-admission check is application-specific. Keep it mandatory
# for Polyfin changes and scheduled/main validation without making an expired
# application admission block unrelated platform PRs.
package_manifest_impact_changed() {
  local path="$1" before="$2" after="$3" result
  [[ -n "$before" && -n "$after" ]] || return 0
  if ! result="$(node - "$path" "$before" "$after" 2>/dev/null <<'NODE'
const { execFileSync } = require('node:child_process');
const [path, before, after] = process.argv.slice(2);
const editorialKeys = new Set([
  'description', 'keywords', 'author', 'license', 'homepage', 'repository', 'bugs', 'funding',
]);
try {
  const oldPackage = JSON.parse(execFileSync('git', ['show', `${before}:${path}`], { encoding: 'utf8' }));
  const newPackage = JSON.parse(execFileSync('git', ['show', `${after}:${path}`], { encoding: 'utf8' }));
  const keys = new Set([...Object.keys(oldPackage), ...Object.keys(newPackage)]);
  const changed = [...keys].some((key) => !editorialKeys.has(key)
    && JSON.stringify(oldPackage[key] ?? null) !== JSON.stringify(newPackage[key] ?? null));
  process.stdout.write(changed ? 'changed' : 'unchanged');
} catch {
  process.exit(2);
}
NODE
)"; then
    # A missing/crashed Node runtime or unreadable manifest must run the app
    # admission check rather than silently classifying the manifest as safe.
    return 0
  fi
  [[ "$result" == "unchanged" ]] || return 0
  return 1
}

if [[ -n "${POLYFIN_CHANGED_FILES+x}" ]]; then
  changed_files="$POLYFIN_CHANGED_FILES"
elif [[ ( "${GITHUB_EVENT_NAME:-}" == pull_request || "${GITHUB_EVENT_NAME:-}" == merge_group || "${GITHUB_EVENT_NAME:-}" == push ) && -n "${GITHUB_BASE_SHA:-}" && -n "${GITHUB_HEAD_SHA:-}" ]]; then
  if ! changed_files="$(git diff --no-renames --name-only "$GITHUB_BASE_SHA" "$GITHUB_HEAD_SHA" 2>/dev/null)"; then
    echo true
    exit 0
  fi
  if [[ -z "$changed_files" ]]; then
    echo true
    exit 0
  fi
else
  # Schedules, workflow_dispatch, and local invocations retain the complete
  # application-specific check. Pushes are scoped to before..sha when both
  # event SHAs are available; missing SHAs fail closed above.
  echo true
  exit 0
fi

# Explicit test inputs and real PR diffs share the same fail-closed rule. An
# empty diff cannot establish that the change is independent of Polyfin.
if [[ -z "$changed_files" ]]; then
  echo true
  exit 0
fi

while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    k8s/applications/media/polyfin/*|\
    .github/polyfin/*|\
    tests/harness/polyfin-private-pilot-admission-test.sh|\
    scripts/polyfin-admission-check.sh|\
    .github/workflows/polyfin-image-audit.yaml)
      echo true
      exit 0
      ;;
    package.json|*/package.json)
      if package_manifest_impact_changed "$path" "${GITHUB_BASE_SHA:-}" "${GITHUB_HEAD_SHA:-}"; then
        echo true
        exit 0
      fi
      ;;
    # These paths define or test the gate itself, rather than changing the
    # admitted workload. Their registered tests still run in general CI.
    .github/workflows/documentation-integrity.yaml|\
    scripts/check-bash-tests-ci.list|scripts/check-bash-tests.list|\
    scripts/check-node-toolchain.mjs|\
    scripts/select-polyfin-contract-scope.sh|\
    tests/harness/polyfin-private-pilot-scope-test.sh|\
    tests/harness/polyfin-private-pilot-contract-test.sh|\
    .github/workflows/v1-contract.yaml)
      ;;
    # Changes in the cluster composition can transform application manifests
    # (including HTTPRoutes and Cilium policies) without touching the app dir.
    k8s/clusters/*|k8s/policies/*|\
    k8s/infrastructure/*cilium*|k8s/infrastructure/*gateway*|k8s/infrastructure/*ingress*|\
    k8s/infrastructure/*network*|k8s/infrastructure/*policy*|k8s/infrastructure/*external-secret*|\
    k8s/infrastructure/*image*|k8s/infrastructure/*security*|\
    k8s/applications/media/*/*|*networkpolicy*|*network-policy*|*httproute*|\
    *ciliumnetworkpolicy*|*external-secret*|\
    charts/*|helm/*|images/*|Dockerfile|**/Dockerfile|\
    .github/workflows/*|.github/actions/*|\
    pnpm-lock.yaml|package-lock.json|yarn.lock|\
    scripts/*|plugins/*)
      echo true
      exit 0
      ;;
    # Paths known to be documentation or isolated checks do not change the
    # admitted workload or how it is rendered. The explicit Polyfin cases
    # above take precedence over this safe set.
    docs/*|README.md|CHANGELOG.md|LICENSE|\
    tests/*|.github/ISSUE_TEMPLATE/*|.github/PULL_REQUEST_TEMPLATE/*|\
    k8s/applications/*/*/*)
      ;;
    # Other application paths are independent only when they are a direct
    # namespaced workload manifest. Nested/shared composition remains closed.
    k8s/applications/*/*)
      ;;
    *)
      # An unclassified path may affect rendering, exposure, policy, image or
      # privilege. Fail closed until its impact is explicitly classified.
      echo true
      exit 0
      ;;
  esac
done <<< "$changed_files"

echo false
