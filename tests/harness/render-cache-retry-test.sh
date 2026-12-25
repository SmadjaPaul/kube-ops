#!/usr/bin/env bash
# Contrat du cache de rendu (scripts/lib/render-cache.sh) : un rendu qui echoue sur un
# incident reseau temporaire est rejoue, un rendu qui echoue sur une erreur de
# configuration ne l'est pas.
#
# Pourquoi : le 2026-11-30, `helm pull` du chart loki a repondu « 500 Internal Server
# Error » depuis github.com ; le rendu de k8s/infrastructure/monitoring a echoue et
# trois controles de la CI (check:v1-contract, check:policy,
# check:argo-project-namespaces) sont devenus rouges alors que le diff de la PR n'y
# touchait rien. Le chart est retelecharge a chaque tentative : rejouer le rendu suffit.
# Le meme jour, le CDN de github.com a repondu « 618 jwt:expired » (jeton de signature
# expire) sur plusieurs charts et manifestes : cette signature n'etait pas dans la liste
# des incidents transitoires, donc check:v1-contract est reste rouge sur la PR 2245 et sur
# les trois derniers commits de main. Elle est desormais traitee comme un asset de
# release non servi (PLT-607) : rejouee avec un budget long, puis echouee avec son message.
#
# Le rendu est simule par un faux `kustomize` dans le PATH : aucun reseau, aucune
# ecriture dans le depot, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
render_cache="$repo_root/scripts/lib/render-cache.sh"

test_tmp="$(mktemp -d "${TMPDIR:-/tmp}/kube-ops-render-cache-test.XXXXXX")"
trap 'rm -rf "$test_tmp"' EXIT

fail() {
  echo "RENDER_CACHE_RETRY_TEST=FAIL $*" >&2
  exit 1
}

# --- bac a sable : un depot git minimal avec une racine kustomize ---------------------
sandbox="$test_tmp/repo"
mkdir -p "$sandbox/k8s/app"
cat >"$sandbox/k8s/app/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
YAML
git -C "$sandbox" init -q

# --- faux kustomize : compte les appels, echoue tant que le compteur le demande ------
mkdir -p "$test_tmp/bin"
cat >"$test_tmp/bin/kustomize" <<'FAKE'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  version)
    echo "v5.8.1"
    exit 0
    ;;
  build) ;;
  *)
    exit 0
    ;;
esac
count_file="${FAKE_KUSTOMIZE_COUNT:?}"
count=0
[[ -f $count_file ]] && count="$(cat "$count_file")"
count=$((count + 1))
printf '%s' "$count" >"$count_file"
if ((count <= ${FAKE_KUSTOMIZE_FAIL_TIMES:-0})); then
  cat "${FAKE_KUSTOMIZE_ERROR_FILE:?}" >&2
  exit 1
fi
printf 'apiVersion: v1\nkind: List\nitems: []\n'
FAKE
chmod +x "$test_tmp/bin/kustomize"

# Le message reel de la CI (helm 500 sur le chart loki).
cat >"$test_tmp/transient.err" <<'ERR'
Error: accumulating resources: accumulation err='accumulating resources from 'loki': '/home/runner/work/kube-ops/kube-ops/k8s/infrastructure/monitoring/loki' must resolve to a file': recursed accumulation of path '/home/runner/work/kube-ops/kube-ops/k8s/infrastructure/monitoring/loki': Error: failed to fetch https://github.com/grafana-community/helm-charts/releases/download/loki-21.4.2/loki-21.4.2.tgz : 500 Internal Server Error
: unable to run: 'helm pull --untar --untardir /home/runner/work/kube-ops/kube-ops/k8s/infrastructure/monitoring/loki/charts/loki-21.4.2 --repo https://grafana-community.github.io/helm-charts loki --version 21.4.2' with env=[HELM_CONFIG_HOME=/tmp/kustomize-helm-3645213473/helm HELM_CACHE_HOME=/tmp/kustomize-helm-3645213473/helm/.cache HELM_DATA_HOME=/tmp/kustomize-helm-3645213473/helm/.data] (is 'helm' installed?): exit status 1
ERR

# Une erreur de configuration : la rejouer ne sert a rien.
cat >"$test_tmp/permanent.err" <<'ERR'
Error: no matches found for kind "ApplicationSet" in version "argoproj.io/v1alpha1"
ERR

# Le message reel de la CI du 2026-11-30 (CDN github.com : jeton de signature expire).
cat >"$test_tmp/github-cdn.err" <<'ERR'
Error: accumulating resources: accumulation err='accumulating resources from 'cloudnative-pg': '/home/runner/work/kube-ops/kube-ops/k8s/infrastructure/database/cloudnative-pg' must resolve to a file': recursed accumulation of path '/home/runner/work/kube-ops/kube-ops/k8s/infrastructure/database/cloudnative-pg': Error: failed to fetch https://github.com/cloudnative-pg/charts/releases/download/cloudnative-pg-v0.28.2/cloudnative-pg-0.28.2.tgz : 618 jwt:expired
: unable to run: 'helm pull --untar --untardir /home/runner/work/kube-ops/kube-ops/k8s/infrastructure/database/cloudnative-pg/charts/cloudnative-pg-0.28.2 --repo https://cloudnative-pg.github.io/charts cloudnative-pg --version 0.28.2' with env=[HELM_CONFIG_HOME=/tmp/kustomize-helm-460466022/helm HELM_CACHE_HOME=/tmp/kustomize-helm-460466022/helm/.cache HELM_DATA_HOME=/tmp/kustomize-helm-460466022/helm/.data] (is 'helm' installed?): exit status 1
ERR

count_file="$test_tmp/kustomize.count"

render() { # <racine> <nb echecs simules> <fichier d'erreur> ; stdout = chemin du rendu
  (
    cd "$sandbox"
    export PATH="$test_tmp/bin:$PATH"
    export RENDER_CACHE_REPO="$sandbox"
    export RENDER_CACHE_DIR="$test_tmp/cache"
    export RENDER_RETRY_DELAY_SECONDS=0
    export RENDER_ASSET_RETRY_DELAY_SECONDS=0
    export FAKE_KUSTOMIZE_COUNT="$count_file"
    export FAKE_KUSTOMIZE_FAIL_TIMES="$2"
    export FAKE_KUSTOMIZE_ERROR_FILE="$3"
    # shellcheck source=../../scripts/lib/render-cache.sh
    source "$render_cache"
    render_root "$1"
  )
}

calls() { cat "$count_file" 2>/dev/null || echo 0; }

# --- 1. incident reseau temporaire : le rendu est rejoue et reussit ------------------
rm -rf "$test_tmp/cache"
: >"$count_file"
out="$(render k8s/app 1 "$test_tmp/transient.err" 2>"$test_tmp/err1")" ||
  fail "reason=transient_not_retried stderr=$(cat "$test_tmp/err1")"
[[ -s $out ]] || fail "reason=no_rendered_file"
grep -qx 'kind: List' "$out" || fail "reason=unexpected_rendered_content file=$out"
[[ "$(calls)" == "2" ]] || fail "reason=unexpected_calls want=2 got=$(calls)"

# --- 2. erreur de configuration : aucun rejeu, le message reste lisible ---------------
rm -rf "$test_tmp/cache"
: >"$count_file"
if render k8s/app 99 "$test_tmp/permanent.err" >/dev/null 2>"$test_tmp/err2"; then
  fail "reason=permanent_error_must_fail"
fi
[[ "$(calls)" == "1" ]] || fail "reason=permanent_error_retried calls=$(calls)"
grep -q 'no matches found' "$test_tmp/err2" || fail "reason=lost_error_message stderr=$(cat "$test_tmp/err2")"
grep -q 'kustomize build --enable-helm k8s/app a echoue' "$test_tmp/err2" ||
  fail "reason=lost_failure_banner stderr=$(cat "$test_tmp/err2")"

# --- 3. incident reseau qui ne se leve pas : le rejeu est borne ----------------------
rm -rf "$test_tmp/cache"
: >"$count_file"
if render k8s/app 99 "$test_tmp/transient.err" >/dev/null 2>"$test_tmp/err3"; then
  fail "reason=transient_never_clears_must_fail"
fi
[[ "$(calls)" == "3" ]] || fail "reason=unbounded_retry calls=$(calls) want=3"

# --- 4. asset de release non servi (PLT-607) : budget long, puis succes ou echec visible ---
# Messages reels de la CI : chart en « 618 jwt:expired », ressource distante dont kustomize
# masque le code HTTP.
cat >"$test_tmp/jwt.err" <<'ERR'
Error: accumulating resources: Error: failed to fetch https://github.com/argoproj/argo-helm/releases/download/argo-cd-10.18.2/argo-cd-10.18.2.tgz : 618 jwt:expired
ERR
cat >"$test_tmp/asset.err" <<'ERR'
Error: accumulating resources: accumulation err='accumulating resources from 'https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml': URL is a git repository': evalsymlink failure on '/tmp/kustomize-1/releases/download/v1.6.1/standard-install.yaml' : no such file or directory
ERR

for kind in jwt asset; do
  rm -rf "$test_tmp/cache"
  : >"$count_file"
  render k8s/app 5 "$test_tmp/$kind.err" >/dev/null 2>"$test_tmp/err4" ||
    fail "reason=${kind}_not_retried stderr=$(cat "$test_tmp/err4")"
  [[ "$(calls)" == "6" ]] || fail "reason=${kind}_unexpected_calls want=6 got=$(calls)"

  rm -rf "$test_tmp/cache"
  : >"$count_file"
  if render k8s/app 99 "$test_tmp/$kind.err" >/dev/null 2>"$test_tmp/err5"; then
    fail "reason=${kind}_never_clears_must_fail"
  fi
  [[ "$(calls)" == "6" ]] || fail "reason=${kind}_unbounded_retry calls=$(calls) want=6"
  grep -qF "$(cut -c1-80 "$test_tmp/$kind.err")" "$test_tmp/err5" ||
    fail "reason=${kind}_lost_error_message stderr=$(cat "$test_tmp/err5")"
done

# --- 5. message reel de la CI du 2026-11-30 : le rendu est rejoue, puis borne ------
# Le message complet (helm pull du chart cloudnative-pg, signature « 618 jwt:expired »
# puis code de sortie) doit tomber dans le rejeu de l'asset de release.
rm -rf "$test_tmp/cache"
: >"$count_file"
out="$(render k8s/app 1 "$test_tmp/github-cdn.err" 2>"$test_tmp/err6")" ||
  fail "reason=github_cdn_error_not_retried stderr=$(cat "$test_tmp/err6")"
[[ -s $out ]] || fail "reason=no_rendered_file"
[[ "$(calls)" == "2" ]] || fail "reason=unexpected_calls want=2 got=$(calls)"

rm -rf "$test_tmp/cache"
: >"$count_file"
if render k8s/app 99 "$test_tmp/github-cdn.err" >/dev/null 2>"$test_tmp/err7"; then
  fail "reason=github_cdn_never_clears_must_fail"
fi
[[ "$(calls)" == "6" ]] || fail "reason=github_cdn_unbounded_retry calls=$(calls) want=6"
grep -qF "$(cut -c1-80 "$test_tmp/github-cdn.err")" "$test_tmp/err7" ||
  fail "reason=github_cdn_lost_error_message stderr=$(cat "$test_tmp/err7")"

# --- 6. registre OCI (CI du 2026-12-25) et delai depasse : rejoues ; un 404 ne l'est pas ---
oci='Error: failed to perform "Fetch" on source: GET "https://registry-1.docker.io/v2/bitnamicharts/redis/blobs/sha256:8551c752": response status code'
printf '%s 502: Bad Gateway\n' "$oci" >"$test_tmp/oci502.err"
printf '%s 429: toomanyrequests: You have reached your pull rate limit\n' "$oci" >"$test_tmp/oci429.err"
printf 'Error: Get "https://charts.bitnami.com/bitnami/index.yaml": context deadline exceeded\n' >"$test_tmp/deadline.err"
printf '%s 404: Not Found\n' "$oci" >"$test_tmp/oci404.err"
for case in oci502:2 oci429:2 deadline:2 oci404:1; do
  rm -rf "$test_tmp/cache"
  : >"$count_file"
  render k8s/app 1 "$test_tmp/${case%:*}.err" >/dev/null 2>"$test_tmp/err8" || [[ ${case#*:} == 1 ]] ||
    fail "reason=${case%:*}_not_retried stderr=$(cat "$test_tmp/err8")"
  [[ "$(calls)" == "${case#*:}" ]] || fail "reason=${case%:*}_unexpected_calls want=${case#*:} got=$(calls)"
done
grep -qF '404: Not Found' "$test_tmp/err8" || fail "reason=oci404_lost_error_message"

printf '%s\n' 'RENDER_CACHE_RETRY_TEST=PASS'
