#!/usr/bin/env bash
# PLT-1088 : sauvegarde et restauration du volume de l'atelier video, et cablage du hook.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/scripts/lib/render-cache.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PYTHONDONTWRITEBYTECODE=1 python3 "$ROOT/tests/harness/atelier-video-sauvegarde-test.py"

app="$(render_root "$ROOT/k8s/applications/catalog/atelier-video")"
yq -o=json 'select(.kind == "Deployment")' "$app" >"$work/deploy.json"
# Le hook vise un conteneur qui monte le script et les donnees ; le modifier de l'essai suit l'ordre
# des init containers et des volumes du pod.
jq -e '.spec.template as $t
  | $t.metadata.annotations["pre.hook.backup.velero.io/command"] as $c
  | ($c | fromjson) == ["python3", "-I", "/init/sauvegarde.py", "copier", "/donnees"]
  and $t.metadata.annotations["pre.hook.backup.velero.io/on-error"] == "Fail"
  and ([$t.spec.containers[] | select(.name == $t.metadata.annotations["pre.hook.backup.velero.io/container"])
        | .volumeMounts[].mountPath] | contains(["/init", "/donnees"]))
  and ([$t.spec.initContainers[].name] == ["modele", "acces"])
  and ([$t.spec.volumes[].name] == ["donnees", "modeles", "init", "modele", "config", "tmp", "jetons", "secrets"])' \
  "$work/deploy.json" >/dev/null || { echo "FAIL hook ou ordre du pod atelier-video" >&2; exit 1; }
yq -e 'select(.kind == "ConfigMap" and (.metadata.name | test("^atelier-video-init"))) | .data | has("sauvegarde.py")' \
  "$app" >/dev/null
drill="$ROOT/k8s/infrastructure/controllers/velero/drills/atelier-video-restauration.yaml"
yq -e 'select(.kind == "Restore") | .spec.namespaceMapping["atelier-video"] == "restore-atelier-video"' "$drill" >/dev/null
[ "$(yq -N '.metadata.namespace' "$drill" | sort -u)" = velero ] || { echo "FAIL objet hors velero" >&2; exit 1; }
# Rejoue le modifier de l'essai sur le pod rendu, avec restore-wait ajoute comme le fait Velero.
yq -o=json 'select(.kind == "ConfigMap" and .metadata.name == "atelier-video-verification") | .data["resource-modifier.yaml"] | from_yaml' \
  "$drill" >"$work/modifier.json"
jq -e --slurpfile m "$work/modifier.json" '
  def chemin: ltrimstr("/") | split("/") | map(if test("^[0-9]+$") then tonumber else . end);
  def valeur: if type == "string" then (fromjson? // .) else . end;
  {metadata: .spec.template.metadata,
   spec: (.spec.template.spec | .initContainers = [{name: "restore-wait"}] + .initContainers)}
  | reduce ($m[0].resourceModifierRules[] | select(.conditions.groupResource == "pods") | .patches[]) as $o (.;
      ($o.path | chemin) as $p
      | if $o.operation == "test" then (if getpath($p) == $o.value then . else error("test " + $o.path) end)
        elif $o.operation == "remove" then delpaths([$p])
        else setpath($p; $o.value | valeur) end)
  | [.spec.initContainers[].name] == ["restore-wait"]
    and [.spec.containers[].name] == ["verification"]
    and [.spec.volumes[].name] == ["donnees", "init"]
    and .spec.imagePullSecrets == []
    and .metadata.labels == {"app.kubernetes.io/name": "atelier-video-verification"}' \
  "$work/deploy.json" >/dev/null || { echo "FAIL modifier de l'essai" >&2; exit 1; }
echo "PASS atelier-video-sauvegarde"
