#!/usr/bin/env bash
# Depuis Paperless 3.5.0, PAPERLESS_URL sans PAPERLESS_ALLOWED_HOSTS limite l'en-tete Host au
# nom public et a la boucle locale (src/paperless/settings/__init__.py, _get_allowed_hosts) :
# un appelant du Service recoit 400. La variable doit garder le nom public, les noms du Service
# (open-connector garde son URL hors Git) et l'hote que paperless-mcp appelle.
# Lecture seule : aucun cluster, aucun reseau, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$repo_root/k8s/applications/catalog/paperless/app.yaml"
mcp="$repo_root/k8s/applications/catalog/paperless/mcp.yaml"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/paperless-hosts.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

command -v yq >/dev/null || { echo "ERROR: yq is required" >&2; exit 1; }

# env_value <manifest> <deployment> <name> : la valeur litterale, ou la chaine vide.
env_value() {
  yq -r -N "select(.kind == \"Deployment\" and .metadata.name == \"$2\") | .spec.template.spec.containers[0].env[] | select(.name == \"$3\") | .value" "$1"
}

host_of() {
  local h="${1#*://}"
  h="${h%%/*}"
  printf '%s\n' "${h%%:*}"
}

# conform <app.yaml> : rend 0 si chaque hote attendu est un element de la liste.
conform() {
  local list host public mcp_url
  list="$(env_value "$1" paperless PAPERLESS_ALLOWED_HOSTS)"
  public="$(env_value "$1" paperless PAPERLESS_URL)"
  mcp_url="$(env_value "$mcp" paperless-mcp PAPERLESS_URL)"
  [ -n "$public" ] && [ -n "$mcp_url" ] || return 1
  for host in "$(host_of "$public")" "$(host_of "$mcp_url")" \
    paperless.smadja.dev \
    paperless.paperless.svc.cluster.local paperless.paperless.svc paperless.paperless; do
    case ",$list," in
      *",$host,"*) ;;
      *) echo "missing host: $host" >&2; return 1 ;;
    esac
  done
}

conform "$app" || { echo "ASSERTION_FAILED PAPERLESS_ALLOWED_HOSTS" >&2; exit 1; }

# Temoins negatifs : sans la variable, puis sans le nom complet du Service.
yq 'del(select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "PAPERLESS_ALLOWED_HOSTS"))' \
  "$app" >"$tmp/absent.yaml"
sed 's/,paperless\.paperless\.svc\.cluster\.local//' "$app" >"$tmp/partial.yaml"
for broken in absent partial; do
  if conform "$tmp/$broken.yaml" 2>/dev/null; then
    echo "ASSERTION_FAILED negative control accepted: $broken" >&2
    exit 1
  fi
done
echo "PASS paperless-allowed-hosts"
