#!/usr/bin/env bash
# PLT-149: offline tests for deriving exact private resolver names from
# Gateway/internal HTTPRoutes. Uses a temporary miniature repository only.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
generator="$repo_root/scripts/dns/exact-resolver-hostnames.py"
work="$(mktemp -d "${TMPDIR:-/tmp}/dns-private-hostnames-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fixture="$work/repo"
mkdir -p "$fixture/k8s/applications/demo" "$fixture/k8s/infrastructure/network/dns-exact-resolver" \
  "$fixture/k8s/optional/hermes-engineering"

cat > "$fixture/k8s/applications/demo/routes.yaml" <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: private
  namespace: demo
spec:
  parentRefs:
    - {name: internal, namespace: gateway}
  hostnames: [private.smadja.dev]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: tv
  namespace: media
spec:
  parentRefs:
    - {name: internal, namespace: gateway}
    - {name: external, namespace: gateway}
  hostnames: [tv.smadja.dev]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: apex
  namespace: demo
spec:
  parentRefs:
    - {name: internal, namespace: gateway}
    - {name: external, namespace: gateway}
  hostnames: [smadja.dev]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: public-only
  namespace: demo
spec:
  parentRefs:
    - {name: external, namespace: gateway}
  hostnames: [public.smadja.dev]
YAML

cat > "$fixture/k8s/optional/hermes-engineering/values.json" <<'JSON'
{
  "extraResources": [
    {
      "kind": "HTTPRoute",
      "metadata": {"name": "hermes"},
      "spec": {
        "parentRefs": [{"name": "internal", "namespace": "gateway"}],
        "hostnames": ["hermes-engineering.smadja.dev"]
      }
    }
  ]
}
JSON

cat > "$fixture/k8s/infrastructure/network/dns-exact-resolver/configmap.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: dns-exact-resolver
  namespace: dns-exact-resolver
data:
  Corefile: |
    .:1053 {
        template IN A smadja.dev {
            match "^(hermes-engineering[.]smadja[.]dev|private[.]smadja[.]dev)[.]$"
            answer "{{ .Name }} 300 IN A 10.0.20.192"
        }
    }
YAML

python3 -I "$generator" --root "$fixture" --write-candidate > "$work/write.out"
grep -q '^DNS_PRIVATE_HOSTNAMES_CANDIDATE=WRITTEN ' "$work/write.out"
python3 -I "$generator" --root "$fixture" --check --show-sets > "$work/baseline.out"
grep -q '^DNS_PRIVATE_HOSTNAMES_CHECK=PASS eligible=4 exceptions=2 derived=2 current=2 candidate=PASS$' "$work/baseline.out"
grep -q '^derived=hermes-engineering.smadja.dev,private.smadja.dev$' "$work/baseline.out"
grep -q '^public_exceptions=smadja.dev,tv.smadja.dev$' "$work/baseline.out"
grep -q '^  additions: \[\]$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^  removals: \[\]$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^  changed: \[\]$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^rollback:$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^resolverConfigFragment: |-$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -Fq 'template IN A smadja.dev {' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -Fq 'answer "{{ .Name }} 300 IN A 10.0.20.192"' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^  - hermes-engineering.smadja.dev$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -Fq 'status: A-only candidate; full record-type parity and cutover are NOT_QUALIFIED' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^activation:$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
grep -q '^  status: NOT_ACTIVE$' "$fixture/k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"
if grep -q 'generated-candidate.yaml' "$repo_root/k8s/infrastructure/network/dns-exact-resolver/kustomization.yaml"; then
  echo 'generated candidate must remain outside the live Kustomization' >&2
  exit 1
fi
grep -q 'public-only' "$fixture/k8s/applications/demo/routes.yaml"

first="$(python3 -I "$generator" --root "$fixture")"
second="$(python3 -I "$generator" --root "$fixture")"
[[ "$first" == "$second" ]]

cat >> "$fixture/k8s/applications/demo/routes.yaml" <<'YAML'
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: newly-added
  namespace: demo
spec:
  parentRefs:
    - {name: internal, namespace: gateway}
  hostnames: [newly-added.smadja.dev]
YAML
if python3 -I "$generator" --root "$fixture" --check --strict > "$work/add.out"; then
  echo 'expected --check to fail for a new unlisted private HTTPRoute' >&2
  exit 1
fi
grep -q '^missing_from_current=newly-added.smadja.dev$' "$work/add.out"
grep -q 'candidate=STALE' "$work/add.out"

cat > "$fixture/k8s/applications/demo/routes.yaml" <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: tv, namespace: media}
spec:
  parentRefs: [{name: internal, namespace: gateway}, {name: external, namespace: gateway}]
  hostnames: [tv.smadja.dev]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: apex, namespace: demo}
spec:
  parentRefs: [{name: internal, namespace: gateway}, {name: external, namespace: gateway}]
  hostnames: [smadja.dev]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: public-only, namespace: demo}
spec:
  parentRefs: [{name: external, namespace: gateway}]
  hostnames: [public.smadja.dev]
YAML
if python3 -I "$generator" --root "$fixture" --check --strict > "$work/remove.out"; then
  echo 'expected --check to fail for a stale allowlist hostname' >&2
  exit 1
fi
grep -q '^stale_in_current=private.smadja.dev$' "$work/remove.out"

cat > "$fixture/k8s/applications/demo/routes.yaml" <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: apex, namespace: demo}
spec:
  parentRefs: [{name: internal, namespace: gateway}, {name: external, namespace: gateway}]
  hostnames: [smadja.dev]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: public-only, namespace: demo}
spec:
  parentRefs: [{name: external, namespace: gateway}]
  hostnames: [public.smadja.dev]
YAML
if python3 -I "$generator" --root "$fixture" --check --strict > "$work/exception.out" 2>&1; then
  echo 'expected --check to fail when an explicit exception route disappears' >&2
  exit 1
fi
grep -q 'explicit public exceptions have no Gateway/internal route: tv.smadja.dev' "$work/exception.out"

echo 'DNS_PRIVATE_HOSTNAMES_GENERATOR_TEST=PASS'
