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
echo "OK: OKE capacity contract"
