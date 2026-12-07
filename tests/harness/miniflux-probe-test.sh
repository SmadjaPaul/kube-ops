#!/usr/bin/env bash
# PRD-152 : contrat des sondes de l'application Miniflux.
#
# Miniflux 2.3.6 expose des points de sonde natifs (internal/http/server/routes.go et
# internal/http/server/healthcheck.go, tag 2.3.6) :
#   - /healthz et /liveness repondent 200 sans jamais toucher PostgreSQL ;
#   - /readyz et /readiness repondent 503 des que store.Ping() echoue.
# Sonder la racine / ne prouve rien : elle sert la page de login (redirection) et ne
# touche jamais la base, donc une base injoignable laisserait le pod Ready.
#
# Le contrat exige donc readiness sur la sonde qui interroge la base, et liveness et
# startup sur celle qui ne l'interroge pas : un restart loop sur incident de base serait
# un contresens, la base ne se repare pas en redemarrant le pod.
#
# Lecture seule : aucun acces cluster, aucun appel reseau, aucune ecriture dans le depot.
# Le test s'auto-controle : une variante rompue doit etre refusee pour son propre code.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
manifest="$repo_root/k8s/applications/catalog/miniflux/deployment.yaml"

command -v yq >/dev/null || { echo "ERROR: yq is required" >&2; exit 1; }

# probe_path <manifest> <probe> : le chemin HTTP de la sonde, ou la chaine vide.
probe_path() {
  yq -r ".spec.template.spec.containers[0].$2.httpGet.path // \"\"" "$1"
}

# conform <manifest> : rend 0 si les trois sondes visent les points natifs attendus.
conform() {
  local m="$1" p
  for p in startupProbe livenessProbe; do
    [ "$(probe_path "$m" "$p")" = "/healthz" ] || return 1
  done
  [ "$(probe_path "$m" readinessProbe)" = "/readyz" ] || return 1
  return 0
}

# --- le depot reel -------------------------------------------------------------------
if [ ! -f "$manifest" ]; then
  echo "MINIFLUX_PROBE_CONTRACT=FAIL reason=manifest_absent path=$manifest" >&2
  exit 1
fi

if ! conform "$manifest"; then
  for p in startupProbe readinessProbe livenessProbe; do
    printf 'ASSERTION_FAILED probe=%s path=%s\n' "$p" "$(probe_path "$manifest" "$p")" >&2
  done
  echo "MINIFLUX_PROBE_CONTRACT=FAIL reason=sondes_non_natives" >&2
  exit 1
fi

# --- auto-controle : la variante rompue doit etre refusee ------------------------------
tmp="$(mktemp -d "${TMPDIR:-/tmp}/miniflux-probe.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/root-probe.yaml" <<'YAMLEOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: miniflux, namespace: miniflux}
spec:
  template:
    spec:
      containers:
        - name: miniflux
          startupProbe: {httpGet: {path: /, port: http}}
          readinessProbe: {httpGet: {path: /, port: http}}
          livenessProbe: {httpGet: {path: /, port: http}}
YAMLEOF

# La sonde sur la racine (le defaut d'origine) n'est pas conforme.
if conform "$tmp/root-probe.yaml"; then
  echo "SELF-TEST FAIL: la variante sonde sur / a ete acceptee" >&2
  exit 1
fi

# Une sonde de liveness sur le point de readiness est refusee aussi : elle ferait
# redemarrer le pod quand PostgreSQL tombe.
cat >"$tmp/liveness-on-ready.yaml" <<'YAMLEOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: miniflux, namespace: miniflux}
spec:
  template:
    spec:
      containers:
        - name: miniflux
          startupProbe: {httpGet: {path: /healthz, port: http}}
          readinessProbe: {httpGet: {path: /readyz, port: http}}
          livenessProbe: {httpGet: {path: /readyz, port: http}}
YAMLEOF

if conform "$tmp/liveness-on-ready.yaml"; then
  echo "SELF-TEST FAIL: la variante liveness sur /readyz a ete acceptee" >&2
  exit 1
fi

echo "MINIFLUX_PROBE_CONTRACT=PASS (self-test ok, readiness=/readyz liveness=startup=/healthz)"
