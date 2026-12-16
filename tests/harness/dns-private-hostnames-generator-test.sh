#!/usr/bin/env bash
# PLT-149: offline contract of the private hostname comparison, on fixtures only.
# No cluster, DNS or network access.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="$repo_root/scripts/dns/exact-resolver-hostnames.py"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/repo/k8s/infrastructure/network/dns-exact-resolver"
cat >"$work/repo/k8s/infrastructure/network/dns-exact-resolver/configmap.yaml" <<'YAML'
data:
  Corefile: |
    template IN A smadja.dev {
        match "^(private[.]smadja[.]dev|gone[.]smadja[.]dev)[.]$"
    }
YAML

cat >"$work/routes.json" <<'JSON'
{"items": [
  {"metadata": {"namespace": "demo"}, "spec": {
    "parentRefs": [{"name": "internal", "namespace": "gateway"}],
    "hostnames": ["private.smadja.dev", "from-a-chart.smadja.dev", "other.example.org"]}},
  {"metadata": {"namespace": "gateway"}, "spec": {
    "parentRefs": [{"name": "internal"}], "hostnames": ["same-namespace.smadja.dev"]}},
  {"metadata": {"namespace": "media"}, "spec": {
    "parentRefs": [{"name": "internal", "namespace": "gateway"}],
    "hostnames": ["tv.smadja.dev", "smadja.dev"]}},
  {"metadata": {"namespace": "demo"}, "spec": {
    "parentRefs": [{"name": "external", "namespace": "gateway"}],
    "hostnames": ["public.smadja.dev"]}},
  {"metadata": {"namespace": "demo"}, "spec": {
    "parentRefs": [{"name": "internal"}], "hostnames": ["not-the-gateway.smadja.dev"]}}
]}
JSON

run() { python3 -I "$tool" "$@" --root "$work/repo"; }

# The "current" list is the synthetic fixture above, not the deployed Corefile: DRIFT
# is expected here. tv.smadja.dev is derived because it is no longer an exception.
# not-the-gateway.smadja.dev stays out: without a namespace, its parentRef means
# demo/internal (Gateway API default), not gateway/internal.
expected='DNS_PRIVATE_HOSTNAMES_CHECK=DRIFT derived=4 current=2
missing_from_current=from-a-chart.smadja.dev,same-namespace.smadja.dev,tv.smadja.dev
stale_in_current=gone.smadja.dev'
[[ "$(run "$work/routes.json")" == "$expected" ]]
[[ "$(run - <"$work/routes.json")" == "$expected" ]]
if run "$work/routes.json" --strict >/dev/null; then
  echo 'drift did not fail --strict' >&2
  exit 1
fi
run "$work/routes.json" --fragment |
  grep -Fq 'match "^(from-a-chart[.]smadja[.]dev|private[.]smadja[.]dev|same-namespace[.]smadja[.]dev|tv[.]smadja[.]dev)[.]$"'

# An empty, unreadable or wildcard input must never look like "nothing to delegate".
for bad in '{"items": []}' '{}' 'not json' '{"items": ["not-a-route"]}' \
  '{"items":[{"spec":{"parentRefs":["internal"]}}]}' \
  '{"items":[{"spec":{"parentRefs":[{"name":"internal","namespace":"gateway"}],"hostnames":[7]}}]}' \
  '{"items":[{"spec":{"parentRefs":[{"name":"internal","namespace":"gateway"}],"hostnames":["*.smadja.dev"]}}]}'; do
  rc=0
  run - <<<"$bad" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then
    echo "invalid input accepted (rc=$rc): $bad" >&2
    exit 1
  fi
done

echo 'DNS_PRIVATE_HOSTNAMES_GENERATOR_TEST=PASS'
