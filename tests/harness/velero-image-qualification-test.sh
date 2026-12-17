#!/usr/bin/env bash
# PLT-883: qualification des images Velero (core v1.18.5, plugin AWS v1.14.5).
#
# Le core et le plugin AWS se qualifient ensemble : la ligne plugin 1.14.x est
# la ligne compatible avec Velero 1.18.x (le plugin 1.15.x exige Velero 1.19.x,
# cf. kube-ops#2339). Ce contrat fige les versions, les digests, le rendu du
# chart (core et plugin), et l'absence de doublon des variables AWS_*_CHECKSUM
# entre le serveur et le node-agent.
#
# Le core reste en forme tag (pas de digest) : la barriere d'admission du drill
# Home Assistant (ha-restore-test-pod-guard) n'admet que
# docker.io/velero/velero:vX.Y.Z pour l'init container restore-wait que Velero
# cree depuis l'image du serveur.
#
# Statique : aucun cluster, aucun secret, aucune ecriture dans le depot
# (mktemp seulement ; le cache de rendu est hors depot).
set -euo pipefail

for cmd in yq jq kustomize helm; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: $cmd required" >&2; exit 2; }
done

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

velero_root="k8s/infrastructure/controllers/velero"
values="$velero_root/values.yaml"
kust="$velero_root/kustomization.yaml"

fail() { echo "VELERO_IMAGE_QUALIFICATION=FAIL $*" >&2; exit 1; }

# --- 1. versions declarees dans le desired state ----------------------------
core_repo="$(yq -r '.image.repository // ""' "$values")"
core_tag="$(yq -r '.image.tag // ""' "$values")"
core_digest="$(yq -r '.image.digest // ""' "$values")"
[ "$core_repo" = "docker.io/velero/velero" ] || fail "core.repository=$core_repo"
[ "$core_tag" = "v1.18.5" ] || fail "core.tag=$core_tag"
[ -z "$core_digest" ] || fail "core.digest=$core_digest (la barriere du drill HA exige la forme tag)"

plugin_image="$(yq -r '.initContainers[] | select(.name == "velero-plugin-for-aws") | .image' "$values")"
[[ "$plugin_image" =~ ^velero/velero-plugin-for-aws:v1\.14\.[0-9]+@sha256:[a-f0-9]{64}$ ]] ||
  fail "plugin image=$plugin_image"
plugin_version="${plugin_image#velero/velero-plugin-for-aws:}"
plugin_version="${plugin_version%@*}"
[ "$plugin_version" = "v1.14.5" ] || fail "plugin version=$plugin_version"

# Matrice de compatibilite : plugin 1.14.x <-> core 1.18.x.
core_minor="${core_tag#v}"; core_minor="${core_minor%.*}"
plugin_minor="${plugin_version#v}"; plugin_minor="${plugin_minor%.*}"
[ "$plugin_minor" = "1.14" ] || fail "plugin minor=$plugin_minor (1.15.x exige Velero 1.19.x)"
[ "$core_minor" = "1.18" ] || fail "core minor=$core_minor (le plugin 1.14.x exige Velero 1.18.x)"

# --- 2. le chart ne bouge pas dans ce ticket --------------------------------
chart_version="$(yq -r '.helmCharts[] | select(.name == "velero") | .version' "$kust")"
[ "$chart_version" = "12.2.5" ] || fail "chart version=$chart_version (ce ticket ne monte pas le chart)"

# --- 3. variables checksum : conservees, jamais dupliquees ------------------
for var in AWS_REQUEST_CHECKSUM_CALCULATION AWS_RESPONSE_CHECKSUM_VALIDATION; do
  value="$(yq -r ".configuration.extraEnvVars[] | select(.name == \"$var\") | .value" "$values")"
  [ "$value" = "when_required" ] || fail "$var=$value (absente ou differente de when_required)"
  # Le chart 12.x injecte deja configuration.extraEnvVars dans le node-agent :
  # redeclarer ces variables dans nodeAgent.extraEnvVars produit des cles env
  # en double et fait echouer le diff server-side apply d'Argo pour toute
  # l'application infra-controllers.
  if yq -e ".nodeAgent.extraEnvVars // [] | any(.name == \"$var\")" "$values" >/dev/null 2>&1; then
    fail "$var est redeclaree dans nodeAgent.extraEnvVars (cle env en double)"
  fi
done

# --- 4. rendu du chart ------------------------------------------------------
rendered="$(bash scripts/lib/render-cache.sh render "$velero_root")"
[ -s "$rendered" ] || fail "rendu vide"

docs="$(yq eval-all -o=json -I=0 '.' "$rendered" | jq -s 'map(select(type == "object"))')"

core_image="$(jq -r '[.[] | select(.kind == "Deployment" and .metadata.name == "velero") | .spec.template.spec.containers[] | select(.name == "velero") | .image] | first // ""' <<<"$docs")"
agent_image="$(jq -r '[.[] | select(.kind == "DaemonSet" and .metadata.name == "node-agent") | .spec.template.spec.containers[] | select(.name == "node-agent") | .image] | first // ""' <<<"$docs")"
init_image="$(jq -r '[.[] | select(.kind == "Deployment" and .metadata.name == "velero") | .spec.template.spec.initContainers[] | select(.name == "velero-plugin-for-aws") | .image] | first // ""' <<<"$docs")"

[ "$core_image" = "docker.io/velero/velero:$core_tag" ] || fail "core rendu=$core_image"
[ "$agent_image" = "docker.io/velero/velero:$core_tag" ] || fail "node-agent rendu=$agent_image"
[ "$init_image" = "$plugin_image" ] || fail "plugin rendu=$init_image"
# Forme exacte attendue par la barriere d'admission du drill Home Assistant.
[[ "$core_image" =~ ^docker\.io/velero/velero:v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  fail "core rendu hors de la forme tag: $core_image"

# Chaque variable checksum apparait une fois et une seule, cote serveur et
# cote node-agent.
for workload in 'Deployment,velero' 'DaemonSet,node-agent'; do
  kind="${workload%%,*}"; name="${workload##*,}"
  for var in AWS_REQUEST_CHECKSUM_CALCULATION AWS_RESPONSE_CHECKSUM_VALIDATION; do
    count="$(jq -r --arg k "$kind" --arg n "$name" --arg v "$var" '
      [.[] | select(.kind == $k and .metadata.name == $n) | .spec.template.spec.containers[].env[]? | select(.name == $v)] | length' <<<"$docs")"
    [ "$count" = "1" ] || fail "$kind/$name : $var apparait $count fois (attendu 1)"
  done
done

echo "VELERO_IMAGE_QUALIFICATION=PASS core=$core_tag plugin=$plugin_version chart=$chart_version"
