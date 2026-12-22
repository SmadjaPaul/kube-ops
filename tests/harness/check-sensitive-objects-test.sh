#!/usr/bin/env bash
# PLT-1064 : registre des objets sensibles. Copie du depot reduite a une racine, sans chart ni reseau.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "SENSITIVE_OBJECTS_TEST=FAIL $*" >&2; exit 1; }
for tool in kyverno kustomize yq git; do command -v "$tool" >/dev/null 2>&1 || { echo "SENSITIVE_OBJECTS_TEST=BLOCKED missing_tool=$tool" >&2; exit 2; }; done
tmp="$(mktemp -d "${TMPDIR:-/tmp}/sensitive-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY
export SENSITIVE_BASE=HEAD RENDER_CACHE_DIR="$tmp/cache" RENDER_CACHE_REPO="$tmp/repo" RENDER_RETRY_ATTEMPTS=1
mkdir -p "$tmp/repo/scripts/lib" "$tmp/repo/scripts/plan" "$tmp/repo/policy/static" "$tmp/repo/k8s/applications/web" "$tmp/repo/k8s/clusters/oracle-a1/media"
cp "$repo_root/scripts/check-sensitive-objects.sh" "$tmp/repo/scripts/"
cp "$repo_root/scripts/lib/render-cache.sh" "$tmp/repo/scripts/lib/"
cp "$repo_root/policy/static/sensitive.yaml" "$tmp/repo/policy/static/"
cd "$tmp/repo"
printf 'roots=(\n  k8s/applications/web\n)\n' >scripts/check-v1-active-contract.sh
printf '%s\n' k8s/applications/web k8s/clusters/oracle-a1/media >scripts/plan/roots.txt
app=k8s/applications/web oke=k8s/clusters/oracle-a1/media
for root in "$app" "$oke"; do printf 'resources: [objects.yaml]\n' >"$root/kustomization.yaml"; done
config() { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: demo, namespace: demo}\ndata: {mode: "%s"}\n' "$1"; }
route() { printf -- '---\napiVersion: gateway.networking.k8s.io/v1\nkind: HTTPRoute\nmetadata: {name: %s, namespace: demo}\nspec: {hostnames: ["%s"], parentRefs: [{name: %s, namespace: gateway}]}\n' "$1" "$2" "$3"; }
{ config a; route demo a.example external; } >"$app/objects.yaml"
config a >"$oke/objects.yaml"
for root in k8s/bootstrap/argocd-root k8s/bootstrap/infra-root k8s/clusters/oracle-a1/argocd-root k8s/optional k8s/optional/lasuite k8s/previews/guardrails; do
  mkdir -p "$root"; printf 'resources: [objects.yaml]\n' >"$root/kustomization.yaml"; config a >"$root/objects.yaml"
done
git init -q .
commit() { git add -A; git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm x; }
commit

check() { # <cas> <code attendu> <texte attendu> [racine...]
  local name=$1 want=$2 text=$3 rc=0 out
  shift 3
  out="$(bash scripts/check-sensitive-objects.sh "$@" 2>&1)" || rc=$?
  [[ $rc == "$want" ]] || fail "case=$name want=$want got=$rc out=$out"
  grep -Fq -- "$text" <<<"$out" || fail "case=$name missing=$text out=$out"
}
check missing-register 1 register_missing
printf '# vide\n' >policy/sensitive.tsv
check empty-register 1 "sensitive-public-route -> demo/HTTPRoute/demo"
commit # base : registre sans objet
bash scripts/check-sensitive-objects.sh --update >/dev/null 2>&1
check registered 0 "PASS objects=1"
check named-by-base 0 "homelab sensitive-public-route -> demo/HTTPRoute/demo"
# En CI : base = HEAD^1, annotation et resume du job. Une base illisible echoue.
commit
SENSITIVE_BASE="" GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="$tmp/summary" check named-in-ci 0 "::warning title=Objets sensibles inscrits (1)::homelab sensitive-public-route -> demo/HTTPRoute/demo"
grep -Fq "sensitive-public-route -> demo/HTTPRoute/demo" "$tmp/summary" || fail "case=summary"
SENSITIVE_BASE=absent check base-unreadable 1 "base_unreadable"
grep -Fq SENSITIVE_REGISTERED <<<"$(bash scripts/check-sensitive-objects.sh 2>&1)" && fail "case=nothing-registered"
{ config b; route demo a.example external; route other b.example internal; } >"$app/objects.yaml"
check ordinary-change 0 "PASS objects=1"
{ config a; route demo b.example external; } >"$app/objects.yaml"
check changed-object 1 "sensitive-public-route -> demo/HTTPRoute/demo"
{ config a; route demo a.example external; route other a.example external; } >"$app/objects.yaml"
check new-object 1 "sensitive-public-route -> demo/HTTPRoute/other"
config a >"$app/objects.yaml"
check removed-object 0 "gone=1"
# Racine hors V1 : jugee meme quand la CI ne demande que l'autre racine ; le meme objet y est distinct.
{ config a; route demo a.example external; } >"$oke/objects.yaml"
check other-cluster 1 "oracle-a1 sensitive-public-route -> demo/HTTPRoute/demo" "$app"
printf 'a: [\n' >"$oke/objects.yaml"
check unreadable 1 "SENSITIVE_OBJECTS=FAIL"
config a >"$oke/objects.yaml"
printf 'a: [\n' >policy/static/sensitive.yaml
check broken-policy 1 "SENSITIVE_OBJECTS=FAIL"
echo "SENSITIVE_OBJECTS_TEST=PASS"
