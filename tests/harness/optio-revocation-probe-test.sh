#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
kustomize build "$repo_root/k8s/optional/optio-revocation-probe" |
  yq -r 'select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' > "$tmp/probe.js"
node --check "$tmp/probe.js"
node "$repo_root/tests/harness/optio-revocation-probe-test.js" "$tmp/probe.js"
