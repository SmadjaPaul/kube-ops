#!/usr/bin/env bash
# scripts/check-kube-schemas.sh : passe sans reseau, refuse un manifeste invalide et un type natif sans schema.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Hors ligne : tout appel HTTP part vers un port ferme.
export HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 NO_PROXY='' no_proxy=''

script="$root/scripts/check-kube-schemas.sh"
fail() { echo "FAIL: $*" >&2; cat "$tmp/out" >&2; exit 1; }
# cas <0|1> <texte attendu> <nom> : manifeste sur l'entree standard.
cas() {
  local rc=0
  bash "$script" >"$tmp/out" 2>&1 || rc=$?
  [[ "$rc" == "$1" ]] || fail "$3 : code $rc, attendu $1"
  grep -qF -- "$2" "$tmp/out" || fail "$3 : « $2 » absent"
  echo "ok   $3"
}

deployment() { # $1 = apiVersion, $2 = champ ajoute au spec
  cat <<Y
apiVersion: $1
kind: Deployment
metadata: {name: a, annotations: null}
spec:
  $2
  selector: {matchLabels: {app: a}}
  template:
    metadata: {labels: {app: a}}
    spec: {containers: [{name: a, image: "a:1"}]}
Y
}
crd='
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: a}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: a}
spec: {podSelector: {}}
---
apiVersion: v1
kind: Namespace
metadata: {name: a}'

{ deployment apps/v1 'replicas: 1'; echo "$crd"; } | cas 0 'Valid: 3, Invalid: 0, Errors: 0, Skipped: 1' 'hors ligne : natifs valides, CRD sautee'
deployment apps/v1 'replicas: deux' | cas 1 'Invalid: 1' 'mauvais type refuse'
deployment apps/v1 'replicaz: 1' | cas 1 "'replicaz' not allowed" 'champ inconnu refuse'
printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: a}\nspec: {podSelecteur: {}}\n' | cas 1 'Invalid: 1' 'groupe natif a point : champ inconnu refuse'
printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: a}\nspec: {selector: null, template: {}}\n' | cas 1 "'selector'" 'champ obligatoire a null refuse'
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: a}\ndata: {a: b}\ndata: {a: c}\n' | cas 1 'already set' 'cle en double refusee'
printf 'metadata: {name: a}\n' | cas 1 "missing 'kind' key" 'manifeste sans type refuse'
deployment apps/v1beta9 'replicas: 1' | cas 1 'could not find schema for Deployment' 'version native inconnue refusee'
printf 'apiVersion: networking.k8s.io/v1beta9\nkind: Ingress\nmetadata: {name: a}\n' | cas 1 'could not find schema for Ingress' 'version native inconnue (groupe a point) refusee'
deployment apps.k8s.io/v1 'replicas: 1' | cas 1 'could not find schema for Deployment' 'groupe natif mal ecrit refuse (apps.k8s.io)'
printf 'apiVersion: networking.k8s.oi/v1\nkind: NetworkPolicy\nmetadata: {name: a}\n' | cas 1 'could not find schema for NetworkPolicy' 'groupe natif mal ecrit refuse (networking.k8s.oi)'
printf 'apiVersion: rbac.authorization.k8s/v1\nkind: Role\nmetadata: {name: a}\n' | cas 1 'could not find schema for Role' 'groupe natif mal ecrit refuse (rbac.authorization.k8s)'

# Copie du controle avec un schema natif retire du fichier.
mkdir -p "$tmp/depot/scripts" "$tmp/depot/policy"
fichier="$(basename "$root"/policy/kube-schemas-v*.json)"
jq -c 'del(.definitions["io.k8s.api.core.v1.Namespace"])' "$root/policy/$fichier" >"$tmp/depot/policy/$fichier"
cp "$script" "$tmp/depot/scripts/"
script="$tmp/depot/scripts/check-kube-schemas.sh"
ns=$'apiVersion: v1\nkind: Namespace\nmetadata: {name: a}\n'
cas 1 'does not match schemas_sha256' 'fichier de schemas modifie refuse' <<<"$ns"
empreinte="$({ sha256sum "$tmp/depot/policy/$fichier" 2>/dev/null || shasum -a 256 "$tmp/depot/policy/$fichier"; } | cut -d' ' -f1)"
sed "s/^schemas_sha256=.*/schemas_sha256=$empreinte/" "$root/scripts/check-kube-schemas.sh" >"$script"
cas 1 'could not find schema for Namespace' 'schema natif absent refuse' <<<"$ns"

if grep -nE '\| *kubeconform|ignore-missing-schemas' "$root/scripts/check-v1-active-contract.sh" "$root/scripts/affected-tests.sh" \
    "$root/tests/oke-baseline/run.sh" "$root/.github/workflows/v1-contract.yaml"; then
  echo 'FAIL: un controle requis appelle kubeconform sans check-kube-schemas.sh' >&2; exit 1
fi
echo 'CHECK_KUBE_SCHEMAS_TEST=PASS'
