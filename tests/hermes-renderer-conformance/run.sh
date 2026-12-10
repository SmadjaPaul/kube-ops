#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(cd -- "$test_dir/../.." && pwd)"
tmp="$(mktemp -d)"
chart="$tmp/hermes-agent-1.31.0.tgz"
eso_renderer="$tmp/eso-engine-v2"
chart_sha256="e361aca38168ae98860dcfee9b8777a9ff48d0bf7d8de5dd6e8443b27fb25bc8"

curl --fail --location --retry 2 \
  https://jyje.github.io/hermes-agent-helm/hermes-agent-1.31.0.tgz \
  --output "$chart"
actual_chart_sha256="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$chart")"
test "$actual_chart_sha256" = "$chart_sha256"

mise x helm@4.3.2 -- helm version --short >/dev/null
helm_bin="$(mise x helm@4.3.2 -- which helm)"
(
  cd "$test_dir/eso"
  mise x go@1.27.5 -- go build -mod=mod -o "$eso_renderer" .
)
(
  cd "$test_dir/argo"
  KUBE_OPS_ROOT="$repo_root" HERMES_CHART="$chart" HELM_BIN="$helm_bin" ESO_RENDERER="$eso_renderer" \
    mise x go@1.27.5 -- go test -mod=mod -count=1 -v ./...
)
