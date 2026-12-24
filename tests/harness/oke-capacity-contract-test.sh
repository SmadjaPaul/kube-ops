#!/usr/bin/env bash
# Contrat de scripts/oke-capacity.sh (PLT-760) : le socle declare suit le rendu reel.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
check="$repo_root/scripts/oke-capacity.sh"

bash "$check" "$repo_root" >"$tmp/out" 2>&1 || { cat "$tmp/out" >&2; echo "FAIL: capacity.yaml differs from the render" >&2; exit 1; }
cat "$tmp/out"
for field in cpu memory pods; do
  yq eval ".socle.rendered.$field -= 1" "$repo_root/k8s/clusters/oracle-a1/capacity.yaml" >"$tmp/cap.yaml"
  if bash "$check" "$repo_root" "$tmp/cap.yaml" >"$tmp/out" 2>&1; then echo "FAIL: stale socle.$field accepted" >&2; exit 1; fi
  grep -qF "socle.rendered.$field is" "$tmp/out" || { cat "$tmp/out" >&2; exit 1; }
done
# calcul : sidecar barman compte, ObjectStore absent signale, Pod nu et ScaledJob refuses
count() { jq -c -f "$repo_root/scripts/lib/rendered-resources.jq"; }
cluster='{"apiVersion":"postgresql.cnpg.io/v1","kind":"Cluster","metadata":{"name":"pg","namespace":"d"},"spec":{"instances":2,"resources":{"requests":{"cpu":"100m","memory":"512Mi"}},"plugins":[{"name":"barman-cloud.cloudnative-pg.io","parameters":{"barmanObjectName":"s"}}]}}'
store='{"kind":"ObjectStore","metadata":{"name":"s","namespace":"d"},"spec":{"instanceSidecarConfiguration":{"resources":{"requests":{"cpu":"20m","memory":"96Mi"}}}}}'
echo "[$cluster,$store]" | count | jq -e '.cpu == 240 and .mem == 1216 and .missing == []' >/dev/null || { echo "FAIL: barman sidecar not counted" >&2; exit 1; }
echo "[$cluster]" | count | jq -e '.missing == ["Cluster/pg"]' >/dev/null || { echo "FAIL: missing ObjectStore accepted" >&2; exit 1; }
echo '[{"kind":"Pod","metadata":{"name":"p"}},{"kind":"ScaledJob","metadata":{"name":"j"}}]' | count \
  | jq -e '.unsupported == ["Pod/p","ScaledJob/j"]' >/dev/null || { echo "FAIL: bare Pod or ScaledJob not refused" >&2; exit 1; }
# barman-cloud (Talos et OKE) : jamais d'élection de chef, donc une réplique et Recreate.
for root in k8s/infrastructure/database/cloudnative-pg k8s/clusters/oracle-a1/cnpg-barman-plugin; do
  rendered="$(cd "$repo_root" && cat "$(bash scripts/lib/render-cache.sh render "$root")")"
  got="$(yq eval-all 'select(.kind == "Deployment" and .metadata.name == "barman-cloud") | [.spec.replicas, .spec.strategy.type, ([.spec.template.spec.containers[0].args[] | select(test("^--leader-elect"))] | length)] | join("/")' - <<<"$rendered")"
  [ "$got" = "1/Recreate/0" ] || { echo "FAIL: $root barman-cloud replicas/strategy/leader-elect = '$got', expected 1/Recreate/0" >&2; exit 1; }
done
echo "OK: OKE capacity contract"
