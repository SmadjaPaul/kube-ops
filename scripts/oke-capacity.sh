#!/usr/bin/env bash
# PLT-760 : le socle declare dans k8s/clusters/oracle-a1/capacity.yaml correspond au rendu, et table du budget.
# Usage : bash scripts/oke-capacity.sh [racine-du-depot] [capacity.yaml]. Lecture seule, aucun acces cluster.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "${1:-$here/..}" && pwd)"
base="$repo/k8s/clusters/oracle-a1"
cap="${2:-$base/capacity.yaml}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

render() { # <racine> : rendu du cache partage (scripts/lib/render-cache.sh)
  # shellcheck source=scripts/lib/render-cache.sh
  (cd "$repo" && source "$here/lib/render-cache.sh" && f="$(render_root "$1")" && cat "$f")
}

dirs="$(yq eval '.spec.generators[].git.directories[] | .path' "$base/argocd-root/infrastructure-applicationset.yaml")"
[[ -n $dirs ]] || { echo "FAIL: no directory in the OKE infrastructure ApplicationSet" >&2; exit 1; }
: >"$tmp/socle.yaml"
while IFS= read -r d; do
  echo '---' >>"$tmp/socle.yaml"
  render "$d" >>"$tmp/socle.yaml" 2>"$tmp/err" || { cat "$tmp/err" >&2; exit 1; }
done <<<"k8s/clusters/oracle-a1/bootstrap
$dirs"
yq eval-all -o=json '[.]' "$tmp/socle.yaml" | jq -f "$here/lib/rendered-resources.jq" >"$tmp/socle.json"

errors=0
fail() { echo "FAIL: $*" >&2; errors=$((errors + 1)); }
c() { yq eval ".$1" "$cap"; }
r() { jq -r "$1" "$tmp/socle.json"; }
[[ $(r '.missing | length') == 0 ]] || fail "socle workloads without requests: $(r '.missing | join(", ")')"
[[ $(r '.unsupported | length') == 0 ]] || fail "socle kinds the capacity check cannot count: $(r '.unsupported | join(", ")')"
cpu="$(r '.cpu')"
mem="$(r '.mem')"
pods="$(r '.run + .runner + .listeners + (if .cron > 0 then 1 else 0 end)')"
[[ $cpu == "$(c socle.rendered.cpu)" ]] || fail "socle.rendered.cpu is $(c socle.rendered.cpu), the render requests $cpu"
[[ $mem == "$(c socle.rendered.memory)" ]] || fail "socle.rendered.memory is $(c socle.rendered.memory), the render requests $mem"
[[ $pods == "$(c socle.rendered.pods)" ]] || fail "socle.rendered.pods is $(c socle.rendered.pods), the render gives $pods"
(($(c reserve.surge.cpu) >= $(r .surgeCpu))) || fail "reserve.surge.cpu is below the largest socle Deployment ($(r .surgeCpu)m)"
(($(c reserve.surge.memory) >= $(r .surgeMem))) || fail "reserve.surge.memory is below the largest socle Deployment ($(r .surgeMem)Mi)"
((errors == 0)) || exit 1

printf '%-8s %12s %8s %9s %11s\n' resource allocatable socle reserve available
for k in cpu memory pods; do
  a="$(c "allocatable.$k")"
  s=$(($(c "socle.rendered.$k") + $(c "socle.okeManaged.$k")))
  v=$(($(c "reserve.overrun.$k // 0") + $(c "reserve.surge.$k")))
  printf '%-8s %12s %8s %9s %11s\n' "$k" "$a" "$s" "$v" "$((a - s - v))"
done
echo "OK: OKE capacity matches the render"
