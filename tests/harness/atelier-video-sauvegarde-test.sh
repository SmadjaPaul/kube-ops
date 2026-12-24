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
cat >"$work/pod.jq" <<'JQ'
.spec.template as $t
| $t.metadata.annotations["pre.hook.backup.velero.io/command"] as $c
| ($c | fromjson) == ["python3", "-I", "/init/sauvegarde.py", "copier", "/donnees"]
and $t.metadata.annotations["pre.hook.backup.velero.io/on-error"] == "Continue"
and ([$t.spec.containers[] | select(.name == $t.metadata.annotations["pre.hook.backup.velero.io/container"])
      | .volumeMounts[].mountPath] | contains(["/init", "/donnees"]))
and ([$t.spec.volumes[].name] == ["donnees", "modeles", "init", "modele", "config", "tmp", "jetons", "secrets"])
and ([$t.spec.initContainers[].name] as $n
     # Le seul ajout admis : l'init container d'urgence du cas 1, avec sa commande exacte.
     | $n == ["modele", "acces"]
       or ($n == ["modele", "restauration", "acces"]
           and $t.spec.initContainers[1].command == ["python3", "-I", "/init/sauvegarde.py", "installer", "/donnees"]
           and $t.spec.initContainers[1].image == $t.spec.initContainers[0].image
           and ($t.spec.initContainers[1] | has("args") or has("env") | not)))
JQ
pod_admis() { jq -e -f "$work/pod.jq" "$1" >/dev/null; }
pod_admis "$work/deploy.json" || { echo "FAIL hook ou ordre du pod atelier-video" >&2; exit 1; }

# Cas 1 de la procedure : son bloc YAML, insere avant `acces`, doit rendre un pod admis.
doc="$ROOT/docs/operations/atelier-video-restauration.md"
awk '/^## Cas 1/{cas=1} cas && /^```yaml$/{bloc=1; next} bloc && /^```$/{exit} bloc' "$doc" >"$work/bloc.yaml"
[ -s "$work/bloc.yaml" ] || { echo "FAIL bloc du cas 1 introuvable" >&2; exit 1; }
cp -R "$ROOT/k8s/applications/catalog/atelier-video" "$work/cas1"
if ! grep -q 'name: restauration' "$work/cas1/deployment.yaml"; then
  awk -v bloc="$work/bloc.yaml" '/^        - name: acces$/{while ((getline l < bloc) > 0) print l} {print}' \
    "$ROOT/k8s/applications/catalog/atelier-video/deployment.yaml" >"$work/cas1/deployment.yaml"
fi
rendu="$(render_root "$work/cas1")"
yq -o=json 'select(.kind == "Deployment")' "$rendu" >"$work/cas1.json"
jq -e '[.spec.template.spec.initContainers[].name] == ["modele", "restauration", "acces"]' "$work/cas1.json" >/dev/null &&
  pod_admis "$work/cas1.json" || { echo "FAIL rendu du cas 1 refuse" >&2; exit 1; }
# Temoin : une autre commande sous le meme nom est refusee.
jq '.spec.template.spec.initContainers[1].command[3] = "copier"' "$work/cas1.json" >"$work/temoin.json"
if pod_admis "$work/temoin.json"; then echo "FAIL temoin du cas 1 admis" >&2; exit 1; fi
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
   spec: (.spec.template.spec | .initContainers = [{name: "restore-wait"}]
         + (.initContainers | map(select(.name != "restauration"))))}
  | reduce ($m[0].resourceModifierRules[] | select(.conditions.groupResource == "pods") | .patches[]) as $o (.;
      ($o.path | chemin) as $p
      | if $o.operation == "test" then (if getpath($p) == $o.value then . else error("test " + $o.path) end)
        elif $o.operation == "remove" then delpaths([$p])
        else setpath($p; $o.value | valeur) end)
  | [.spec.initContainers[].name] == ["restore-wait"]
    and (.spec.containers | length) == 1
    and [.spec.volumes[].name] == ["donnees", "init"]
    and .spec.imagePullSecrets == []
    and .metadata.labels == {"app.kubernetes.io/name": "atelier-video-verification"}
    # Pod Security restricted, que le namespace de l essai impose.
    and .spec.securityContext.runAsNonRoot == true
    and (.spec.securityContext.runAsUser // 0) > 0
    and .spec.securityContext.seccompProfile.type == "RuntimeDefault"
    and ([.spec.hostNetwork, .spec.hostPID, .spec.hostIPC] | all(. != true))
    and ([.spec.volumes[] | keys[] | select(. != "name")] - ["persistentVolumeClaim", "configMap"] == [])
    and ([(.spec.initContainers + .spec.containers)[] | .securityContext
          | .allowPrivilegeEscalation == false and .capabilities == {drop: ["ALL"]}
            and .privileged != true and .runAsNonRoot != false and .runAsUser != 0] | all)' \
  "$work/deploy.json" >/dev/null || { echo "FAIL modifier de l'essai" >&2; exit 1; }
# Le verificateur attend le nom du Restore : un ancien verdict ne porte pas le nom du nouvel essai.
essai="$(yq -r 'select(.kind == "Restore") | .metadata.name' "$drill")"
grep -qF "verifier /donnees 26 $essai\"" "$drill" || { echo "FAIL nom d essai non attendu par le verificateur" >&2; exit 1; }
# Le conteneur porte le nom de l'essai : le verdict lu dans les metriques dit de quel essai il vient.
grep -qF "[{\"name\":\"$essai\",\"image\"" "$drill" || { echo "FAIL conteneur sans le nom de l essai" >&2; exit 1; }
yq -o=json 'select(.kind == "Namespace")' "$ROOT/k8s/infrastructure/controllers/atelier-video-restore-island/namespace.yaml" |
  jq -e '.metadata.labels["pod-security.kubernetes.io/enforce"] == "restricted"' >/dev/null ||
  { echo "FAIL ilot non restricted" >&2; exit 1; }
# L'ilot ne concerne que le homelab : OKE ne rend ni la racine controllers ni l'ilot.
oke="$(grep -rhE --include='*.yaml' 'atelier-video-restore-island|infrastructure/controllers' "$ROOT/k8s/clusters/oracle-a1" |
  grep -vE '^[[:space:]]*#|infrastructure/controllers/external-secrets$' || true)"
[ -z "$oke" ] || { echo "FAIL l ilot atteint OKE : $oke" >&2; exit 1; }
# L'ilot de l'essai existe avant tout pod restaure, ferme dans les deux sens.
ilot="$(render_root "$ROOT/k8s/infrastructure/controllers/atelier-video-restore-island")"
yq -o=json 'select(.kind == "CiliumNetworkPolicy")' "$ilot" | jq -e '
  .metadata.namespace == "restore-atelier-video" and .spec.endpointSelector == {}
  and .spec.enableDefaultDeny == {ingress: true, egress: true}
  and .spec.ingressDeny == [{fromEntities: ["all"]}] and .spec.egressDeny == [{toEntities: ["all"]}]' >/dev/null ||
  { echo "FAIL refus reseau de l'ilot" >&2; exit 1; }
# Un revert ne doit retirer ni le namespace ni sa regle.
[ "$(yq -N '.metadata.annotations["argocd.argoproj.io/sync-options"]' "$ilot" | grep -cxF 'Prune=false,Delete=false')" = 2 ] ||
  { echo "FAIL ilot retirable par un revert" >&2; exit 1; }
grep -qxF -- '- atelier-video-restore-island' "$ROOT/k8s/infrastructure/controllers/kustomization.yaml" ||
  { echo "FAIL ilot non deploye" >&2; exit 1; }
echo "PASS atelier-video-sauvegarde"
