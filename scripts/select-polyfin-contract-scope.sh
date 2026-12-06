#!/usr/bin/env bash
set -euo pipefail

# The Polyfin risk-admission check is application-specific. Keep it mandatory
# for Polyfin changes and scheduled/main validation without making an expired
# application admission block unrelated platform PRs.
dependency_manifest_changed() {
  local path="$1" before="$2" after="$3"
  [[ -n "$before" && -n "$after" ]] || return 0
  node - "$path" "$before" "$after" <<'NODE'
const { execFileSync } = require('node:child_process');
const [path, before, after] = process.argv.slice(2);
const keys = ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'];
try {
  const oldPackage = JSON.parse(execFileSync('git', ['show', `${before}:${path}`], { encoding: 'utf8' }));
  const newPackage = JSON.parse(execFileSync('git', ['show', `${after}:${path}`], { encoding: 'utf8' }));
  process.exit(keys.some((key) => JSON.stringify(oldPackage[key] ?? {}) !== JSON.stringify(newPackage[key] ?? {})) ? 0 : 1);
} catch {
  process.exit(0);
}
NODE
}

if [[ -n "${POLYFIN_CHANGED_FILES+x}" ]]; then
  changed_files="$POLYFIN_CHANGED_FILES"
elif [[ ( "${GITHUB_EVENT_NAME:-}" == pull_request || "${GITHUB_EVENT_NAME:-}" == merge_group ) && -n "${GITHUB_BASE_SHA:-}" && -n "${GITHUB_HEAD_SHA:-}" ]]; then
  if ! changed_files="$(git diff --name-only "$GITHUB_BASE_SHA" "$GITHUB_HEAD_SHA" 2>/dev/null)"; then
    echo true
    exit 0
  fi
  if [[ -z "$changed_files" ]]; then
    echo true
    exit 0
  fi
else
  # Main pushes, schedules, workflow_dispatch, and local invocations retain
  # the complete application-specific check.
  echo true
  exit 0
fi

while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    k8s/applications/media/polyfin/*|\
    .github/polyfin/*|\
    tests/harness/polyfin-private-pilot-contract-test.sh|\
    tests/harness/polyfin-private-pilot-admission-test.sh|\
    scripts/polyfin-admission-check.sh|\
    .github/workflows/polyfin-image-audit.yaml)
      echo true
      exit 0
      ;;
    package.json|*/package.json)
      if dependency_manifest_changed "$path" "${GITHUB_BASE_SHA:-}" "${GITHUB_HEAD_SHA:-}"; then
        echo true
        exit 0
      fi
      ;;
    # These are known independent workflow and test-registration changes. A
    # v1-contract edit that mentions Polyfin remains in the admission scope.
    .github/workflows/documentation-integrity.yaml|\
    scripts/check-bash-tests-ci.list|scripts/check-bash-tests.list|\
    scripts/check-node-toolchain.mjs)
      ;;
    .github/workflows/v1-contract.yaml)
      if [[ -z "${GITHUB_BASE_SHA:-}" || -z "${GITHUB_HEAD_SHA:-}" ]] || \
        git diff "${GITHUB_BASE_SHA}" "${GITHUB_HEAD_SHA}" -- "$path" | grep -Eiq 'polyfin|private-pilot-admission'; then
        echo true
        exit 0
      fi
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
