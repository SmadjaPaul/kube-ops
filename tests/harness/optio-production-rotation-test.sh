#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
kustomize build "$repo_root/k8s/optional/optio-production-rotation" |
  yq -r 'select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' > "$tmp/wrapper.js"
node --check "$tmp/wrapper.js"
node "$repo_root/tests/harness/optio-production-rotation-test.js" "$tmp/wrapper.js"
